import AppKit
import Foundation
import Markdown
import zlib

enum OfficeOpenXMLDocument {
  enum Error: Swift.Error {
    case invalidArchive
    case invalidDocument
    case partTooLarge
    case unsupportedCompression(UInt16)
  }

  static func write(_ attributed: NSAttributedString) throws -> Data {
    let blocks = WordAttributedBuilder(attributed: attributed).buildBlocks()
    let writer = WordDocumentWriter(blocks: blocks)
    return ZipArchive.write(entries: writer.entries())
  }

  static func write(markdown: String) throws -> Data {
    let blocks = WordMarkdownBuilder.buildBlocks(from: markdown)
    let writer = WordDocumentWriter(blocks: blocks)
    return ZipArchive.write(entries: writer.entries())
  }

  static func write(html: String, baseURL: URL? = nil) throws -> Data {
    let blocks = WordHTMLParser.parseBlocks(from: html, baseURL: baseURL)
    let writer = WordDocumentWriter(blocks: blocks)
    return ZipArchive.write(entries: writer.entries())
  }

  static func partData(named name: String, from data: Data) throws -> Data? {
    let archive = try ZipArchive(data: data)
    return try archive.data(for: name)
  }

  static func readMarkdown(_ data: Data) throws -> String {
    let archive = try ZipArchive(data: data)
    guard let documentXML = try archive.data(for: "word/document.xml") else {
      throw Error.invalidDocument
    }

    let relationships =
      try archive.data(for: "word/_rels/document.xml.rels")
      .map(RelationshipsParser.parse) ?? [:]
    let numbering =
      try archive.data(for: "word/numbering.xml")
      .map(NumberingParser.parse) ?? [:]
    return try readMarkdown(
      documentXML: documentXML,
      relationships: relationships,
      numberingFormats: numbering
    )
  }

  static func readMarkdown(
    documentXML: Data,
    relationships: [String: String] = [:],
    numberingFormats: [String: String] = [:]
  ) throws -> String {
    try WordDocumentParser.parse(
      documentXML,
      relationships: relationships,
      numberingFormats: numberingFormats
    )
  }
}

// MARK: - WordprocessingML Intermediate Model

private enum WordAlignment: String {
  case left
  case center
  case right
}

private enum WordVerticalMerge {
  case restart
  case continuation
}

private struct WordRun {
  var text: String
  var isBold: Bool = false
  var isItalic: Bool = false
  var isStrikethrough: Bool = false
  var isCode: Bool = false
  var isLineBreak: Bool = false
  var pointSize: CGFloat = 0
  var hyperlink: String? = nil
}

private struct WordParagraph {
  enum Kind {
    case body
    case heading(Int)
    case bullet(level: Int)
    case ordered(level: Int)
    case blockquote
    case codeBlock
    case thematicBreak
  }

  var kind: Kind
  var runs: [WordRun]
  var alignment: WordAlignment? = nil
  var quoteDepth: Int = 0
}

private struct WordTableCell {
  var paragraphs: [WordParagraph]
  var isHeader: Bool = false
  var alignment: WordAlignment? = nil
  var gridSpan: Int = 1
  var verticalMerge: WordVerticalMerge? = nil
}

private struct WordTableRow {
  var cells: [WordTableCell]
  var isHeader: Bool = false
}

private struct WordTable {
  var columnCount: Int
  var rows: [WordTableRow]
  var indentLevel: Int = 0
}

private enum WordBlock {
  case paragraph(WordParagraph)
  case table(WordTable)
}

private struct RawTableCell {
  var paragraphs: [WordParagraph]
  var isHeader: Bool = false
  var alignment: WordAlignment? = nil
  var colspan: Int = 1
  var rowspan: Int = 1
}

private struct RawTableRow {
  var cells: [RawTableCell]
  var isHeader: Bool = false
}

private func normalizeTableGrid(rows rawRows: [RawTableRow], indentLevel: Int) -> WordTable? {
  guard !rawRows.isEmpty else { return nil }

  struct ActiveSpan {
    var remainingRows: Int
    var gridSpan: Int
    var isHeader: Bool
    var isOrigin: Bool
  }

  let maxGridCells = 200_000
  var activeSpans: [ActiveSpan?] = []
  var builtRows: [WordTableRow] = []
  var maxColumns = 0

  for (rowIndex, rawRow) in rawRows.enumerated() {
    let remainingRowsIncludingCurrent = rawRows.count - rowIndex
    var rowCells: [WordTableCell] = []
    var col = 0

    func consumeActiveSpanIfPresent() -> Bool {
      guard col < activeSpans.count, let span = activeSpans[col], span.remainingRows > 0 else {
        return false
      }
      if span.isOrigin {
        let spanWidth = max(1, span.gridSpan)
        rowCells.append(
          WordTableCell(
            paragraphs: [],
            isHeader: span.isHeader,
            alignment: nil,
            gridSpan: spanWidth,
            verticalMerge: .continuation
          )
        )
        for offset in 0..<spanWidth {
          let index = col + offset
          if index < activeSpans.count, var entry = activeSpans[index] {
            entry.remainingRows -= 1
            activeSpans[index] = entry.remainingRows > 0 ? entry : nil
          }
        }
        col += spanWidth
        return true
      }
      // Defensive fallback if malformed input landed on a secondary slot.
      if var entry = activeSpans[col] {
        entry.remainingRows -= 1
        activeSpans[col] = entry.remainingRows > 0 ? entry : nil
      }
      col += 1
      return true
    }

    for rawCell in rawRow.cells {
      while consumeActiveSpanIfPresent() {}

      let requestedColspan = max(1, min(256, rawCell.colspan))
      var effectiveColspan = 1
      while effectiveColspan < requestedColspan {
        let probe = col + effectiveColspan
        if probe < activeSpans.count, activeSpans[probe] != nil {
          break
        }
        effectiveColspan += 1
      }

      let requestedRowspan = max(1, min(remainingRowsIncludingCurrent, rawCell.rowspan))
      let cellIsHeader = rawCell.isHeader || rawRow.isHeader
      let vMerge: WordVerticalMerge? = requestedRowspan > 1 ? .restart : nil

      rowCells.append(
        WordTableCell(
          paragraphs: rawCell.paragraphs,
          isHeader: cellIsHeader,
          alignment: rawCell.alignment,
          gridSpan: effectiveColspan,
          verticalMerge: vMerge
        )
      )

      if requestedRowspan > 1 {
        let needed = col + effectiveColspan
        if needed > maxGridCells { return nil }
        if activeSpans.count < needed {
          activeSpans.append(contentsOf: repeatElement(nil, count: needed - activeSpans.count))
        }
        activeSpans[col] = ActiveSpan(
          remainingRows: requestedRowspan - 1,
          gridSpan: effectiveColspan,
          isHeader: cellIsHeader,
          isOrigin: true
        )
        for offset in 1..<effectiveColspan {
          activeSpans[col + offset] = ActiveSpan(
            remainingRows: requestedRowspan - 1,
            gridSpan: 0,
            isHeader: cellIsHeader,
            isOrigin: false
          )
        }
      }

      col += effectiveColspan
      let (projectedCells, overflow) = rawRows.count.multipliedReportingOverflow(by: col)
      if overflow || projectedCells > maxGridCells { return nil }
    }

    // Flush any remaining active vertical spans to the right of this row's explicit cells.
    if let lastActiveCol = activeSpans.lastIndex(where: { $0 != nil }) {
      while col <= lastActiveCol {
        if consumeActiveSpanIfPresent() {
          continue
        }
        rowCells.append(
          WordTableCell(
            paragraphs: [],
            isHeader: rawRow.isHeader,
            alignment: nil,
            gridSpan: 1,
            verticalMerge: nil
          )
        )
        col += 1
        let (projectedCells, overflow) = rawRows.count.multipliedReportingOverflow(by: col)
        if overflow || projectedCells > maxGridCells { return nil }
      }
    }

    while let last = activeSpans.last, last == nil {
      activeSpans.removeLast()
    }

    maxColumns = max(maxColumns, col)
    if !rowCells.isEmpty {
      builtRows.append(WordTableRow(cells: rowCells, isHeader: rawRow.isHeader))
    }
  }

  guard maxColumns > 0, !builtRows.isEmpty else { return nil }
  let (totalGridCells, totalOverflow) = builtRows.count.multipliedReportingOverflow(by: maxColumns)
  guard !totalOverflow, totalGridCells <= maxGridCells else { return nil }

  // Pad ragged rows so every <w:tr> covers the exact <w:tblGrid> width.
  for index in builtRows.indices {
    let width = builtRows[index].cells.reduce(0) { $0 + max(1, $1.gridSpan) }
    if width < maxColumns {
      for _ in width..<maxColumns {
        builtRows[index].cells.append(
          WordTableCell(
            paragraphs: [],
            isHeader: builtRows[index].isHeader,
            alignment: nil,
            gridSpan: 1,
            verticalMerge: nil
          )
        )
      }
    }
  }

  return WordTable(columnCount: maxColumns, rows: builtRows, indentLevel: indentLevel)
}

// MARK: - Markdown AST -> WordBlock Builder

private struct WordMarkdownBuilder {
  private struct InlineContext {
    var isBold: Bool = false
    var isItalic: Bool = false
    var isStrikethrough: Bool = false
    var isCode: Bool = false
    var hyperlink: String? = nil
    var boldTagDepth: Int = 0
    var italicTagDepth: Int = 0
    var strikeTagDepth: Int = 0
    var codeTagDepth: Int = 0
    var linkStack: [String] = []

    var effectiveBold: Bool { isBold || boldTagDepth > 0 }
    var effectiveItalic: Bool { isItalic || italicTagDepth > 0 }
    var effectiveStrikethrough: Bool { isStrikethrough || strikeTagDepth > 0 }
    var effectiveCode: Bool { isCode || codeTagDepth > 0 }
    var effectiveHyperlink: String? { hyperlink ?? linkStack.last }
  }

  static func buildBlocks(from markdown: String) -> [WordBlock] {
    let stripped = MarkdownRenderer.strippingLeadingFrontmatter(markdown)
    let preview = MarkdownRenderer.parseForPreview(stripped)
    var builder = WordMarkdownBuilder()
    var blocks: [WordBlock] = []
    builder.appendChildren(
      Array(preview.document.children),
      to: &blocks,
      quoteDepth: 0,
      listDepth: 0
    )
    return blocks
  }

  private mutating func appendChildren(
    _ children: [any Markup],
    to blocks: inout [WordBlock],
    quoteDepth: Int,
    listDepth: Int
  ) {
    var index = 0
    while index < children.count {
      let node = children[index]
      if let htmlBlock = node as? HTMLBlock {
        // Coalesce adjacent HTMLBlocks when a blank line splits a raw HTML <table>.
        var combined = htmlBlock.rawHTML
        var depth = tableTagDelta(in: combined)
        var nextIndex = index + 1
        while depth > 0, nextIndex < children.count,
          let nextHTML = children[nextIndex] as? HTMLBlock
        {
          combined += "\n" + nextHTML.rawHTML
          depth += tableTagDelta(in: nextHTML.rawHTML)
          nextIndex += 1
        }
        let parsed = WordHTMLParser.parseBlocks(
          from: combined,
          baseURL: nil,
          quoteDepth: quoteDepth,
          listDepth: listDepth
        )
        blocks.append(contentsOf: parsed)
        index = nextIndex
        continue
      }

      appendBlock(node, to: &blocks, quoteDepth: quoteDepth, listDepth: listDepth)
      index += 1
    }
  }

  private mutating func appendBlock(
    _ markup: any Markup,
    to blocks: inout [WordBlock],
    quoteDepth: Int,
    listDepth: Int
  ) {
    switch markup {
    case let heading as Heading:
      let level = min(max(heading.level, 1), 6)
      let runs = collectInlines(Array(heading.children))
      blocks.append(
        .paragraph(
          WordParagraph(
            kind: .heading(level),
            runs: runs,
            alignment: nil,
            quoteDepth: quoteDepth
          )
        )
      )

    case let paragraph as Paragraph:
      let runs = collectInlines(Array(paragraph.children))
      let kind: WordParagraph.Kind = quoteDepth > 0 ? .blockquote : .body
      blocks.append(
        .paragraph(
          WordParagraph(
            kind: kind,
            runs: runs,
            alignment: nil,
            quoteDepth: quoteDepth
          )
        )
      )

    case let blockQuote as BlockQuote:
      appendChildren(
        Array(blockQuote.children),
        to: &blocks,
        quoteDepth: quoteDepth + 1,
        listDepth: listDepth
      )

    case let codeBlock as CodeBlock:
      blocks.append(
        .paragraph(
          makeCodeBlockParagraph(code: codeBlock.code, quoteDepth: quoteDepth)
        )
      )

    case is ThematicBreak:
      blocks.append(.paragraph(WordParagraph(kind: .thematicBreak, runs: [])))

    case let list as UnorderedList:
      appendListItems(
        Array(list.children),
        ordered: false,
        to: &blocks,
        quoteDepth: quoteDepth,
        listDepth: listDepth
      )

    case let list as OrderedList:
      appendListItems(
        Array(list.children),
        ordered: true,
        to: &blocks,
        quoteDepth: quoteDepth,
        listDepth: listDepth
      )

    case let table as Markdown.Table:
      if let wordTable = buildTable(table, indentLevel: quoteDepth + listDepth) {
        blocks.append(.table(wordTable))
      }

    case let htmlBlock as HTMLBlock:
      let parsed = WordHTMLParser.parseBlocks(
        from: htmlBlock.rawHTML,
        baseURL: nil,
        quoteDepth: quoteDepth,
        listDepth: listDepth
      )
      blocks.append(contentsOf: parsed)

    default:
      appendChildren(
        Array(markup.children),
        to: &blocks,
        quoteDepth: quoteDepth,
        listDepth: listDepth
      )
    }
  }

  private mutating func appendListItems(
    _ items: [any Markup],
    ordered: Bool,
    to blocks: inout [WordBlock],
    quoteDepth: Int,
    listDepth: Int
  ) {
    for item in items {
      guard let listItem = item as? ListItem else { continue }
      let children = Array(listItem.children)
      var checkboxPrefix: String?
      if let checkbox = listItem.checkbox {
        checkboxPrefix = checkbox == .checked ? "☑ " : "☐ "
      }

      var emittedFirstItemParagraph = false
      for child in children {
        if !emittedFirstItemParagraph, let paragraph = child as? Paragraph {
          var runs = collectInlines(Array(paragraph.children))
          if let prefix = checkboxPrefix {
            runs.insert(WordRun(text: prefix), at: 0)
            checkboxPrefix = nil
          }
          let kind: WordParagraph.Kind =
            ordered ? .ordered(level: listDepth) : .bullet(level: listDepth)
          blocks.append(
            .paragraph(
              WordParagraph(kind: kind, runs: runs, alignment: nil, quoteDepth: quoteDepth)
            )
          )
          emittedFirstItemParagraph = true
          continue
        }

        if !emittedFirstItemParagraph, let prefix = checkboxPrefix {
          let kind: WordParagraph.Kind =
            ordered ? .ordered(level: listDepth) : .bullet(level: listDepth)
          blocks.append(
            .paragraph(
              WordParagraph(
                kind: kind,
                runs: [WordRun(text: prefix.trimmingCharacters(in: .whitespaces))],
                alignment: nil,
                quoteDepth: quoteDepth
              )
            )
          )
          checkboxPrefix = nil
          emittedFirstItemParagraph = true
        }

        appendBlock(child, to: &blocks, quoteDepth: quoteDepth, listDepth: listDepth + 1)
      }

      if !emittedFirstItemParagraph, let prefix = checkboxPrefix {
        let kind: WordParagraph.Kind =
          ordered ? .ordered(level: listDepth) : .bullet(level: listDepth)
        blocks.append(
          .paragraph(
            WordParagraph(
              kind: kind,
              runs: [WordRun(text: prefix.trimmingCharacters(in: .whitespaces))],
              alignment: nil,
              quoteDepth: quoteDepth
            )
          )
        )
      }
    }
  }

  private func buildTable(_ table: Markdown.Table, indentLevel: Int) -> WordTable? {
    let alignments: [WordAlignment?] = table.columnAlignments.map { alignment in
      switch alignment {
      case .left: return .left
      case .center: return .center
      case .right: return .right
      case nil: return nil
      }
    }

    var rawRows: [RawTableRow] = []

    let headCells = Array(table.head.children).enumerated().compactMap {
      index, cellNode -> RawTableCell? in
      let tableCell = cellNode as? Markdown.Table.Cell
      let colspan = Int(tableCell?.colspan ?? 1)
      let rowspan = Int(tableCell?.rowspan ?? 1)
      guard colspan > 0, rowspan > 0 else { return nil }
      let alignment = alignments.indices.contains(index) ? alignments[index] : nil
      let runs = collectInlines(Array(cellNode.children), initialBold: true)
      let paragraphs =
        runs.isEmpty ? [] : [WordParagraph(kind: .body, runs: runs, alignment: alignment)]
      return RawTableCell(
        paragraphs: paragraphs,
        isHeader: true,
        alignment: alignment,
        colspan: colspan,
        rowspan: rowspan
      )
    }
    if !headCells.isEmpty {
      rawRows.append(RawTableRow(cells: headCells, isHeader: true))
    }

    for rowNode in table.body.children {
      let rowCells = Array(rowNode.children).enumerated().compactMap {
        index, cellNode -> RawTableCell? in
        let tableCell = cellNode as? Markdown.Table.Cell
        let colspan = Int(tableCell?.colspan ?? 1)
        let rowspan = Int(tableCell?.rowspan ?? 1)
        guard colspan > 0, rowspan > 0 else { return nil }
        let alignment = alignments.indices.contains(index) ? alignments[index] : nil
        let runs = collectInlines(Array(cellNode.children), initialBold: false)
        let paragraphs =
          runs.isEmpty ? [] : [WordParagraph(kind: .body, runs: runs, alignment: alignment)]
        return RawTableCell(
          paragraphs: paragraphs,
          isHeader: false,
          alignment: alignment,
          colspan: colspan,
          rowspan: rowspan
        )
      }
      // Retain empty logical rows so earlier rowspans emit their vMerge
      // continuations on the right row instead of shifting subsequent data.
      rawRows.append(RawTableRow(cells: rowCells, isHeader: false))
    }

    return normalizeTableGrid(rows: rawRows, indentLevel: indentLevel)
  }

  private func collectInlines(_ nodes: [any Markup], initialBold: Bool = false) -> [WordRun] {
    var context = InlineContext(isBold: initialBold)
    var runs: [WordRun] = []
    appendInlines(nodes, context: &context, runs: &runs)
    return runs
  }

  private func appendInlines(
    _ nodes: [any Markup],
    context: inout InlineContext,
    runs: inout [WordRun]
  ) {
    for node in nodes {
      switch node {
      case let text as Markdown.Text:
        guard !text.string.isEmpty else { continue }
        runs.append(
          WordRun(
            text: text.string,
            isBold: context.effectiveBold,
            isItalic: context.effectiveItalic,
            isStrikethrough: context.effectiveStrikethrough,
            isCode: context.effectiveCode,
            hyperlink: context.effectiveHyperlink
          )
        )

      case is SoftBreak:
        runs.append(
          WordRun(
            text: " ",
            isBold: context.effectiveBold,
            isItalic: context.effectiveItalic,
            isStrikethrough: context.effectiveStrikethrough,
            isCode: context.effectiveCode,
            hyperlink: context.effectiveHyperlink
          )
        )

      case is LineBreak:
        runs.append(WordRun(text: "", isLineBreak: true))

      case let strong as Strong:
        let previous = context.isBold
        context.isBold = true
        appendInlines(Array(strong.children), context: &context, runs: &runs)
        context.isBold = previous

      case let emphasis as Emphasis:
        let previous = context.isItalic
        context.isItalic = true
        appendInlines(Array(emphasis.children), context: &context, runs: &runs)
        context.isItalic = previous

      case let strike as Strikethrough:
        let previous = context.isStrikethrough
        context.isStrikethrough = true
        appendInlines(Array(strike.children), context: &context, runs: &runs)
        context.isStrikethrough = previous

      case let code as InlineCode:
        guard !code.code.isEmpty else { continue }
        runs.append(
          WordRun(
            text: code.code,
            isBold: context.effectiveBold,
            isItalic: context.effectiveItalic,
            isStrikethrough: context.effectiveStrikethrough,
            isCode: true,
            hyperlink: context.effectiveHyperlink
          )
        )

      case let link as Markdown.Link:
        let previous = context.hyperlink
        context.hyperlink = link.destination
        appendInlines(Array(link.children), context: &context, runs: &runs)
        context.hyperlink = previous

      case let image as Markdown.Image:
        let label = image.plainText.isEmpty ? (image.source ?? "") : image.plainText
        guard !label.isEmpty else { continue }
        runs.append(
          WordRun(
            text: label,
            isBold: context.effectiveBold,
            isItalic: context.effectiveItalic,
            isStrikethrough: context.effectiveStrikethrough,
            isCode: context.effectiveCode,
            hyperlink: context.effectiveHyperlink
          )
        )

      case let inlineHTML as InlineHTML:
        applyInlineHTML(inlineHTML.rawHTML, context: &context, runs: &runs)

      default:
        appendInlines(Array(node.children), context: &context, runs: &runs)
      }
    }
  }

  private func applyInlineHTML(
    _ raw: String,
    context: inout InlineContext,
    runs: inout [WordRun]
  ) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("<"), trimmed.hasSuffix(">") else {
      if !raw.isEmpty {
        runs.append(
          WordRun(
            text: WordHTMLParser.decodeEntities(raw),
            isBold: context.effectiveBold,
            isItalic: context.effectiveItalic,
            isStrikethrough: context.effectiveStrikethrough,
            isCode: context.effectiveCode,
            hyperlink: context.effectiveHyperlink
          )
        )
      }
      return
    }

    let inner = trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
    let isClosing = inner.hasPrefix("/")
    let body = isClosing ? inner.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines) : inner
    let tagName =
      body.prefix(while: { $0.isLetter || $0.isNumber || $0 == "-" }).lowercased()

    switch tagName {
    case "br":
      if !isClosing {
        runs.append(WordRun(text: "", isLineBreak: true))
      }
    case "b", "strong":
      context.boldTagDepth = max(0, context.boldTagDepth + (isClosing ? -1 : 1))
    case "i", "em":
      context.italicTagDepth = max(0, context.italicTagDepth + (isClosing ? -1 : 1))
    case "s", "del", "strike":
      context.strikeTagDepth = max(0, context.strikeTagDepth + (isClosing ? -1 : 1))
    case "code", "kbd", "tt":
      context.codeTagDepth = max(0, context.codeTagDepth + (isClosing ? -1 : 1))
    case "a":
      if isClosing {
        if !context.linkStack.isEmpty { context.linkStack.removeLast() }
      } else if let href = WordHTMLParser.extractAttribute("href", fromTag: trimmed) {
        context.linkStack.append(href)
      }
    default:
      break
    }
  }

  private func tableTagDelta(in html: String) -> Int {
    let lower = html.lowercased()
    var delta = 0
    var cursor = lower.startIndex
    while cursor < lower.endIndex {
      guard let open = lower[cursor...].firstIndex(of: "<") else { break }
      let after = lower.index(after: open)
      guard after < lower.endIndex else { break }
      if lower[after...].hasPrefix("table") {
        let end = lower.index(after, offsetBy: 5, limitedBy: lower.endIndex) ?? lower.endIndex
        if end == lower.endIndex || (!lower[end].isLetter && !lower[end].isNumber) {
          delta += 1
        }
      } else if lower[after...].hasPrefix("/table") {
        let end = lower.index(after, offsetBy: 6, limitedBy: lower.endIndex) ?? lower.endIndex
        if end == lower.endIndex || (!lower[end].isLetter && !lower[end].isNumber) {
          delta -= 1
        }
      }
      cursor = after
    }
    return delta
  }
}

private func makeCodeBlockParagraph(code: String, quoteDepth: Int) -> WordParagraph {
  var normalized =
    code
    .replacingOccurrences(of: "\r\n", with: "\n")
    .replacingOccurrences(of: "\r", with: "\n")
  if normalized.hasSuffix("\n") {
    normalized.removeLast()
  }
  let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
  var runs: [WordRun] = []
  for (index, line) in lines.enumerated() {
    if index > 0 {
      runs.append(WordRun(text: "", isLineBreak: true))
    }
    let text = String(line)
    if !text.isEmpty {
      runs.append(WordRun(text: text, isCode: true, pointSize: 9.5))
    }
  }
  return WordParagraph(kind: .codeBlock, runs: runs, alignment: nil, quoteDepth: quoteDepth)
}

// MARK: - Lightweight HTML -> WordBlock Parser (for HTML export + raw HTML <table> blocks)

private enum WordHTMLParser {
  private enum Token {
    case startTag(name: String, attributes: [String: String], selfClosing: Bool)
    case endTag(name: String)
    case text(String)
  }

  private enum Node {
    case element(tag: String, attributes: [String: String], children: [Node])
    case text(String)
  }

  private struct InlineState {
    var isBold: Bool = false
    var isItalic: Bool = false
    var isStrikethrough: Bool = false
    var isCode: Bool = false
    var hyperlink: String? = nil
    var lastEndedWithSpace: Bool = true
  }

  private static let voidTags: Set<String> = [
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
  ]

  private static let skippedTags: Set<String> = [
    "head", "style", "script", "noscript", "template", "title",
  ]

  private static let blockTags: Set<String> = [
    "address", "article", "aside", "blockquote", "body", "caption", "dd", "details",
    "dialog", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
    "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html", "li", "main", "nav",
    "ol", "p", "pre", "section", "summary", "table", "tbody", "td", "tfoot", "th",
    "thead", "tr", "ul",
  ]

  static func parseBlocks(
    from html: String,
    baseURL: URL?,
    quoteDepth: Int = 0,
    listDepth: Int = 0
  ) -> [WordBlock] {
    let tokens = tokenize(html)
    let nodes = buildTree(from: tokens)
    var blocks: [WordBlock] = []
    emitBlockNodes(
      nodes,
      to: &blocks,
      baseURL: baseURL,
      quoteDepth: quoteDepth,
      listDepth: listDepth
    )
    return blocks
  }

  static func extractAttribute(_ name: String, fromTag tag: String) -> String? {
    let tokens = tokenize(tag)
    for token in tokens {
      if case .startTag(_, let attributes, _) = token {
        return attributes[name.lowercased()]
      }
    }
    return nil
  }

  // MARK: Tokenizer

  private static func tokenize(_ html: String) -> [Token] {
    var tokens: [Token] = []
    let chars = Array(html)
    let count = chars.count
    var index = 0

    while index < count {
      if chars[index] != "<" {
        let start = index
        while index < count && chars[index] != "<" {
          index += 1
        }
        let rawText = String(chars[start..<index])
        tokens.append(.text(decodeEntities(rawText)))
        continue
      }

      // HTML comment: <!-- ... -->
      if index + 3 < count,
        chars[index + 1] == "!",
        chars[index + 2] == "-",
        chars[index + 3] == "-"
      {
        index += 4
        var closed = false
        while index + 2 < count {
          if chars[index] == "-", chars[index + 1] == "-", chars[index + 2] == ">" {
            index += 3
            closed = true
            break
          }
          index += 1
        }
        if !closed {
          index = count
        }
        continue
      }

      // Declaration / DOCTYPE / processing instruction: <! ... > or <? ... >
      if index + 1 < count, chars[index + 1] == "!" || chars[index + 1] == "?" {
        index += 2
        while index < count && chars[index] != ">" {
          index += 1
        }
        if index < count { index += 1 }
        continue
      }

      // Closing tag: </name>
      if index + 1 < count, chars[index + 1] == "/" {
        index += 2
        while index < count && chars[index].isWhitespace { index += 1 }
        let nameStart = index
        while index < count && isTagNameChar(chars[index]) { index += 1 }
        let name = String(chars[nameStart..<index]).lowercased()
        while index < count && chars[index] != ">" { index += 1 }
        if index < count { index += 1 }
        if !name.isEmpty {
          tokens.append(.endTag(name: name))
        }
        continue
      }

      // Opening tag: <name attr="val" ...>
      guard index + 1 < count, isTagStartChar(chars[index + 1]) else {
        // Lone '<' in prose
        tokens.append(.text("<"))
        index += 1
        continue
      }

      index += 1
      let nameStart = index
      while index < count && isTagNameChar(chars[index]) { index += 1 }
      let name = String(chars[nameStart..<index]).lowercased()

      var attributes: [String: String] = [:]
      var selfClosing = false

      while index < count {
        while index < count && chars[index].isWhitespace { index += 1 }
        guard index < count else { break }
        if chars[index] == ">" {
          index += 1
          break
        }
        if chars[index] == "/" {
          selfClosing = true
          index += 1
          if index < count && chars[index] == ">" {
            index += 1
            break
          }
          continue
        }

        let attrStart = index
        while index < count,
          !chars[index].isWhitespace,
          chars[index] != "=",
          chars[index] != ">",
          chars[index] != "/"
        {
          index += 1
        }
        let attrName = String(chars[attrStart..<index]).lowercased()
        guard !attrName.isEmpty else {
          index += 1
          continue
        }

        while index < count && chars[index].isWhitespace { index += 1 }
        var attrValue = ""
        if index < count && chars[index] == "=" {
          index += 1
          while index < count && chars[index].isWhitespace { index += 1 }
          if index < count, chars[index] == "\"" || chars[index] == "'" {
            let quote = chars[index]
            index += 1
            let valStart = index
            while index < count && chars[index] != quote { index += 1 }
            attrValue = decodeEntities(String(chars[valStart..<index]))
            if index < count { index += 1 }
          } else {
            let valStart = index
            while index < count, !chars[index].isWhitespace, chars[index] != ">" {
              index += 1
            }
            attrValue = decodeEntities(String(chars[valStart..<index]))
          }
        }
        attributes[attrName] = attrValue
      }

      let isVoid = voidTags.contains(name)
      tokens.append(
        .startTag(name: name, attributes: attributes, selfClosing: selfClosing || isVoid))

      // Skip raw-text element contents (<style>, <script>, <title>) cleanly until closing tag.
      if !selfClosing, name == "style" || name == "script" || name == "title" {
        let closingNeedle = Array("</\(name)")
        while index < count {
          if chars[index] == "<", matchesCaseInsensitive(chars, at: index, needle: closingNeedle) {
            let afterName = index + closingNeedle.count
            if afterName < count, chars[afterName] == ">" || chars[afterName].isWhitespace {
              break
            }
          }
          index += 1
        }
      }
    }

    return tokens
  }

  private static func isTagStartChar(_ char: Character) -> Bool {
    char.isASCII && char.isLetter
  }

  private static func isTagNameChar(_ char: Character) -> Bool {
    char.isASCII && (char.isLetter || char.isNumber || char == "-" || char == ":" || char == "_")
  }

  private static func matchesCaseInsensitive(
    _ chars: [Character],
    at offset: Int,
    needle: [Character]
  ) -> Bool {
    guard offset + needle.count <= chars.count else { return false }
    for i in 0..<needle.count {
      if chars[offset + i].lowercased() != String(needle[i]) {
        return false
      }
    }
    return true
  }

  // MARK: Tree Builder

  private static func buildTree(from tokens: [Token]) -> [Node] {
    struct Frame {
      let tag: String
      let attributes: [String: String]
      var children: [Node]
    }

    var rootChildren: [Node] = []
    var stack: [Frame] = []

    func appendNode(_ node: Node) {
      if stack.isEmpty {
        rootChildren.append(node)
      } else {
        stack[stack.count - 1].children.append(node)
      }
    }

    func popFrame() {
      guard let frame = stack.popLast() else { return }
      appendNode(.element(tag: frame.tag, attributes: frame.attributes, children: frame.children))
    }

    func closeIfOpen(_ tags: Set<String>, stopAt boundary: Set<String> = []) {
      while let top = stack.last {
        if boundary.contains(top.tag) { break }
        if tags.contains(top.tag) {
          popFrame()
        } else {
          break
        }
      }
    }

    for token in tokens {
      switch token {
      case .text(let text):
        appendNode(.text(text))

      case .startTag(let name, let attributes, let selfClosing):
        // Implicit HTML5 closing for common omitted end tags.
        if name == "td" || name == "th" {
          closeIfOpen(["p", "td", "th"], stopAt: ["tr", "table"])
        } else if name == "tr" {
          closeIfOpen(["p", "td", "th", "tr"], stopAt: ["thead", "tbody", "tfoot", "table"])
        } else if name == "thead" || name == "tbody" || name == "tfoot" {
          closeIfOpen(["p", "td", "th", "tr", "thead", "tbody", "tfoot"], stopAt: ["table"])
        } else if name == "li" {
          closeIfOpen(["p", "li"], stopAt: ["ul", "ol"])
        } else if blockTags.contains(name) {
          closeIfOpen(["p"], stopAt: ["td", "th", "li", "blockquote", "div", "section"])
        }

        if selfClosing {
          appendNode(.element(tag: name, attributes: attributes, children: []))
        } else {
          stack.append(Frame(tag: name, attributes: attributes, children: []))
        }

      case .endTag(let name):
        guard let matchIndex = stack.lastIndex(where: { $0.tag == name }) else { continue }
        while stack.count > matchIndex {
          popFrame()
        }
      }
    }

    while !stack.isEmpty {
      popFrame()
    }
    return rootChildren
  }

  // MARK: DOM -> WordBlock

  private static func emitBlockNodes(
    _ nodes: [Node],
    to blocks: inout [WordBlock],
    baseURL: URL?,
    quoteDepth: Int,
    listDepth: Int
  ) {
    var pendingInlines: [Node] = []

    func flushPendingInlines() {
      guard !pendingInlines.isEmpty else { return }
      let runs = collectInlineRuns(from: pendingInlines, baseURL: baseURL, initialBold: false)
      pendingInlines.removeAll()
      guard !runs.isEmpty else { return }
      let kind: WordParagraph.Kind = quoteDepth > 0 ? .blockquote : .body
      blocks.append(
        .paragraph(WordParagraph(kind: kind, runs: runs, alignment: nil, quoteDepth: quoteDepth))
      )
    }

    for node in nodes {
      switch node {
      case .text:
        pendingInlines.append(node)

      case .element(let tag, let attrs, let children):
        if skippedTags.contains(tag) {
          continue
        }
        if !blockTags.contains(tag) {
          pendingInlines.append(node)
          continue
        }

        flushPendingInlines()

        switch tag {
        case "h1", "h2", "h3", "h4", "h5", "h6":
          let level = Int(tag.dropFirst()) ?? 1
          let runs = collectInlineRuns(from: children, baseURL: baseURL, initialBold: false)
          if !runs.isEmpty {
            blocks.append(
              .paragraph(
                WordParagraph(
                  kind: .heading(level),
                  runs: runs,
                  alignment: parseAlignment(attrs),
                  quoteDepth: quoteDepth
                )
              )
            )
          }

        case "p":
          let runs = collectInlineRuns(from: children, baseURL: baseURL, initialBold: false)
          if !runs.isEmpty {
            let kind: WordParagraph.Kind = quoteDepth > 0 ? .blockquote : .body
            blocks.append(
              .paragraph(
                WordParagraph(
                  kind: kind,
                  runs: runs,
                  alignment: parseAlignment(attrs),
                  quoteDepth: quoteDepth
                )
              )
            )
          }

        case "hr":
          blocks.append(.paragraph(WordParagraph(kind: .thematicBreak, runs: [])))

        case "blockquote":
          emitBlockNodes(
            children,
            to: &blocks,
            baseURL: baseURL,
            quoteDepth: quoteDepth + 1,
            listDepth: listDepth
          )

        case "pre":
          let rawCode = collectPreformattedText(from: children)
          blocks.append(
            .paragraph(makeCodeBlockParagraph(code: rawCode, quoteDepth: quoteDepth))
          )

        case "ul", "ol":
          emitList(
            children,
            ordered: tag == "ol",
            to: &blocks,
            baseURL: baseURL,
            quoteDepth: quoteDepth,
            listDepth: listDepth
          )

        case "table":
          emitTable(
            children,
            to: &blocks,
            baseURL: baseURL,
            quoteDepth: quoteDepth,
            indentLevel: quoteDepth + listDepth
          )

        default:
          emitBlockNodes(
            children,
            to: &blocks,
            baseURL: baseURL,
            quoteDepth: quoteDepth,
            listDepth: listDepth
          )
        }
      }
    }

    flushPendingInlines()
  }

  private static func emitList(
    _ children: [Node],
    ordered: Bool,
    to blocks: inout [WordBlock],
    baseURL: URL?,
    quoteDepth: Int,
    listDepth: Int
  ) {
    for child in children {
      guard case .element(let tag, _, let itemChildren) = child, tag == "li" else { continue }
      var checkboxPrefix: String?
      var filteredChildren: [Node] = []
      for itemChild in itemChildren {
        if case .element("input", let inputAttrs, _) = itemChild,
          inputAttrs["type"]?.lowercased() == "checkbox"
        {
          if inputAttrs["checked"] != nil {
            checkboxPrefix = "☑ "
          } else if inputAttrs["data-vc-task-state"] == "in-progress" {
            checkboxPrefix = "◐ "
          } else {
            checkboxPrefix = "☐ "
          }
          continue
        }
        filteredChildren.append(itemChild)
      }

      var emittedFirst = false
      var pendingInlines: [Node] = []

      func flushItemInlines() {
        guard !pendingInlines.isEmpty else { return }
        var runs = collectInlineRuns(from: pendingInlines, baseURL: baseURL, initialBold: false)
        pendingInlines.removeAll()
        guard !runs.isEmpty else { return }
        if !emittedFirst {
          if let prefix = checkboxPrefix {
            runs.insert(WordRun(text: prefix), at: 0)
            checkboxPrefix = nil
          }
          let kind: WordParagraph.Kind =
            ordered ? .ordered(level: listDepth) : .bullet(level: listDepth)
          blocks.append(
            .paragraph(
              WordParagraph(kind: kind, runs: runs, alignment: nil, quoteDepth: quoteDepth))
          )
          emittedFirst = true
        } else {
          blocks.append(
            .paragraph(
              WordParagraph(kind: .body, runs: runs, alignment: nil, quoteDepth: quoteDepth)
            )
          )
        }
      }

      for node in filteredChildren {
        if case .element(let childTag, let childAttrs, let grandChildren) = node,
          blockTags.contains(childTag)
        {
          flushItemInlines()
          if !emittedFirst, childTag == "p" {
            var runs = collectInlineRuns(from: grandChildren, baseURL: baseURL, initialBold: false)
            if let prefix = checkboxPrefix {
              runs.insert(WordRun(text: prefix), at: 0)
              checkboxPrefix = nil
            }
            let kind: WordParagraph.Kind =
              ordered ? .ordered(level: listDepth) : .bullet(level: listDepth)
            blocks.append(
              .paragraph(
                WordParagraph(
                  kind: kind,
                  runs: runs,
                  alignment: parseAlignment(childAttrs),
                  quoteDepth: quoteDepth
                )
              )
            )
            emittedFirst = true
          } else {
            emitBlockNodes(
              [node],
              to: &blocks,
              baseURL: baseURL,
              quoteDepth: quoteDepth,
              listDepth: listDepth + 1
            )
          }
        } else {
          pendingInlines.append(node)
        }
      }
      flushItemInlines()

      if !emittedFirst, let prefix = checkboxPrefix {
        let kind: WordParagraph.Kind =
          ordered ? .ordered(level: listDepth) : .bullet(level: listDepth)
        blocks.append(
          .paragraph(
            WordParagraph(
              kind: kind,
              runs: [WordRun(text: prefix.trimmingCharacters(in: .whitespaces))],
              alignment: nil,
              quoteDepth: quoteDepth
            )
          )
        )
      }
    }
  }

  private static func emitTable(
    _ children: [Node],
    to blocks: inout [WordBlock],
    baseURL: URL?,
    quoteDepth: Int,
    indentLevel: Int
  ) {
    var theadGroups: [[RawTableRow]] = []
    var tbodyGroups: [[RawTableRow]] = []
    var tfootGroups: [[RawTableRow]] = []
    var implicitBodyGroup: [RawTableRow] = []
    var captionParagraphs: [WordParagraph] = []

    func flushImplicitBodyGroup() {
      guard !implicitBodyGroup.isEmpty else { return }
      tbodyGroups.append(implicitBodyGroup)
      implicitBodyGroup.removeAll(keepingCapacity: true)
    }

    func collectGroupRows(from nodes: [Node], inThead: Bool) -> [RawTableRow] {
      var rows: [RawTableRow] = []
      for node in nodes {
        guard case .element(let tag, _, let subChildren) = node, tag == "tr" else { continue }
        rows.append(parseTableRow(subChildren, inThead: inThead, baseURL: baseURL))
      }
      return rows
    }

    for node in children {
      guard case .element(let tag, _, let subChildren) = node else { continue }
      switch tag {
      case "tr":
        implicitBodyGroup.append(parseTableRow(subChildren, inThead: false, baseURL: baseURL))
      case "thead":
        flushImplicitBodyGroup()
        let rows = collectGroupRows(from: subChildren, inThead: true)
        if !rows.isEmpty { theadGroups.append(rows) }
      case "tbody":
        flushImplicitBodyGroup()
        let rows = collectGroupRows(from: subChildren, inThead: false)
        if !rows.isEmpty { tbodyGroups.append(rows) }
      case "tfoot":
        flushImplicitBodyGroup()
        let rows = collectGroupRows(from: subChildren, inThead: false)
        if !rows.isEmpty { tfootGroups.append(rows) }
      case "caption":
        let runs = collectInlineRuns(from: subChildren, baseURL: baseURL, initialBold: false)
        if !runs.isEmpty {
          captionParagraphs.append(
            WordParagraph(kind: .body, runs: runs, alignment: nil, quoteDepth: quoteDepth)
          )
        }
      default:
        break
      }
    }
    flushImplicitBodyGroup()

    for caption in captionParagraphs {
      blocks.append(.paragraph(caption))
    }

    // Resolve `rowspan="0"` and cap positive rowspans within each row group
    // (`thead`, each distinct `tbody`, and `tfoot`) before concatenating groups.
    let resolvedThead = theadGroups.flatMap(resolveRowspans(in:))
    let resolvedTbody = tbodyGroups.flatMap(resolveRowspans(in:))
    let resolvedTfoot = tfootGroups.flatMap(resolveRowspans(in:))

    var allRows = resolvedThead + resolvedTbody + resolvedTfoot
    // If there was no <thead>, mark a leading all-<th> row as a repeating header row.
    if resolvedThead.isEmpty,
      let first = allRows.first,
      !first.cells.isEmpty,
      first.cells.allSatisfy(\.isHeader)
    {
      allRows[0].isHeader = true
    }

    if let table = normalizeTableGrid(rows: allRows, indentLevel: indentLevel) {
      blocks.append(.table(table))
    }
  }

  private static func resolveRowspans(in group: [RawTableRow]) -> [RawTableRow] {
    group.enumerated().map { rowIndex, row in
      let remainingInGroup = max(1, group.count - rowIndex)
      let resolvedCells = row.cells.map { cell -> RawTableCell in
        var copy = cell
        if copy.rowspan == 0 {
          copy.rowspan = remainingInGroup
        } else {
          copy.rowspan = min(max(1, copy.rowspan), remainingInGroup)
        }
        return copy
      }
      return RawTableRow(cells: resolvedCells, isHeader: row.isHeader)
    }
  }

  private static func parseTableRow(
    _ children: [Node],
    inThead: Bool,
    baseURL: URL?
  ) -> RawTableRow {
    var cells: [RawTableCell] = []
    for child in children {
      guard case .element(let tag, let attrs, let cellChildren) = child,
        tag == "th" || tag == "td"
      else { continue }
      let isHeader = inThead || tag == "th"
      let alignment = parseAlignment(attrs)
      let colspan = max(
        1, min(256, Int(attrs["colspan"]?.trimmingCharacters(in: .whitespaces) ?? "") ?? 1))
      let rawRowspan = Int(attrs["rowspan"]?.trimmingCharacters(in: .whitespaces) ?? "")
      let rowspan: Int
      if let rawRowspan {
        rowspan = rawRowspan == 0 ? 0 : max(1, min(1000, rawRowspan))
      } else {
        rowspan = 1
      }
      let paragraphs = parseCellParagraphs(
        from: cellChildren,
        isHeader: isHeader,
        alignment: alignment,
        baseURL: baseURL
      )
      cells.append(
        RawTableCell(
          paragraphs: paragraphs,
          isHeader: isHeader,
          alignment: alignment,
          colspan: colspan,
          rowspan: rowspan
        )
      )
    }
    return RawTableRow(cells: cells, isHeader: inThead)
  }

  private static func parseCellParagraphs(
    from children: [Node],
    isHeader: Bool,
    alignment: WordAlignment?,
    baseURL: URL?
  ) -> [WordParagraph] {
    let containsBlockChild = children.contains { node in
      if case .element(let tag, _, _) = node {
        return blockTags.contains(tag)
      }
      return false
    }

    if !containsBlockChild {
      let runs = collectInlineRuns(from: children, baseURL: baseURL, initialBold: isHeader)
      guard !runs.isEmpty else { return [] }
      return [WordParagraph(kind: .body, runs: runs, alignment: alignment)]
    }

    var nestedBlocks: [WordBlock] = []
    emitBlockNodes(children, to: &nestedBlocks, baseURL: baseURL, quoteDepth: 0, listDepth: 0)
    var paragraphs: [WordParagraph] = []
    for block in nestedBlocks {
      switch block {
      case .paragraph(var paragraph):
        if paragraph.alignment == nil { paragraph.alignment = alignment }
        if isHeader {
          paragraph.runs = paragraph.runs.map { run in
            var copy = run
            if !copy.isLineBreak { copy.isBold = true }
            return copy
          }
        }
        paragraphs.append(paragraph)
      case .table(let innerTable):
        // Flatten nested HTML table rows inside a <td> into clean cell paragraphs
        // so inner text (e.g. RAWCELLEND) is never dropped and OOXML stays valid.
        for innerRow in innerTable.rows {
          var rowRuns: [WordRun] = []
          for (cellIndex, innerCell) in innerRow.cells.enumerated() {
            if cellIndex > 0, !rowRuns.isEmpty {
              rowRuns.append(WordRun(text: " | ", isBold: isHeader))
            }
            for innerParagraph in innerCell.paragraphs {
              rowRuns.append(contentsOf: innerParagraph.runs)
            }
          }
          if !rowRuns.isEmpty {
            paragraphs.append(WordParagraph(kind: .body, runs: rowRuns, alignment: alignment))
          }
        }
      }
    }
    return paragraphs
  }

  private static func collectInlineRuns(
    from nodes: [Node],
    baseURL: URL?,
    initialBold: Bool
  ) -> [WordRun] {
    var state = InlineState(isBold: initialBold)
    var runs: [WordRun] = []
    appendInlineNodes(nodes, state: &state, runs: &runs, baseURL: baseURL)
    trimTrailingWhitespace(from: &runs)
    return runs
  }

  private static func appendInlineNodes(
    _ nodes: [Node],
    state: inout InlineState,
    runs: inout [WordRun],
    baseURL: URL?
  ) {
    for node in nodes {
      switch node {
      case .text(let text):
        let content: String
        if state.isCode {
          content = text
          guard !content.isEmpty else { continue }
          state.lastEndedWithSpace = false
        } else {
          content = collapseHTMLWhitespace(text, dropLeadingSpace: state.lastEndedWithSpace)
          guard !content.isEmpty else { continue }
          state.lastEndedWithSpace = content.hasSuffix(" ")
        }
        runs.append(
          WordRun(
            text: content,
            isBold: state.isBold,
            isItalic: state.isItalic,
            isStrikethrough: state.isStrikethrough,
            isCode: state.isCode,
            hyperlink: state.hyperlink
          )
        )

      case .element(let tag, let attrs, let children):
        if skippedTags.contains(tag) { continue }
        switch tag {
        case "br":
          trimTrailingWhitespace(from: &runs)
          runs.append(WordRun(text: "", isLineBreak: true))
          state.lastEndedWithSpace = true

        case "b", "strong":
          let previous = state.isBold
          state.isBold = true
          appendInlineNodes(children, state: &state, runs: &runs, baseURL: baseURL)
          state.isBold = previous

        case "i", "em":
          let previous = state.isItalic
          state.isItalic = true
          appendInlineNodes(children, state: &state, runs: &runs, baseURL: baseURL)
          state.isItalic = previous

        case "s", "del", "strike":
          let previous = state.isStrikethrough
          state.isStrikethrough = true
          appendInlineNodes(children, state: &state, runs: &runs, baseURL: baseURL)
          state.isStrikethrough = previous

        case "code", "kbd", "tt":
          let previous = state.isCode
          state.isCode = true
          appendInlineNodes(children, state: &state, runs: &runs, baseURL: baseURL)
          state.isCode = previous

        case "a":
          let previous = state.hyperlink
          if let href = attrs["href"], !href.isEmpty {
            state.hyperlink = resolvedHref(href, baseURL: baseURL)
          }
          appendInlineNodes(children, state: &state, runs: &runs, baseURL: baseURL)
          state.hyperlink = previous

        case "img":
          if let alt = attrs["alt"], !alt.isEmpty {
            let collapsed = collapseHTMLWhitespace(alt, dropLeadingSpace: state.lastEndedWithSpace)
            if !collapsed.isEmpty {
              state.lastEndedWithSpace = collapsed.hasSuffix(" ")
              runs.append(
                WordRun(
                  text: collapsed,
                  isBold: state.isBold,
                  isItalic: state.isItalic,
                  isStrikethrough: state.isStrikethrough,
                  isCode: state.isCode,
                  hyperlink: state.hyperlink
                )
              )
            }
          }

        default:
          appendInlineNodes(children, state: &state, runs: &runs, baseURL: baseURL)
        }
      }
    }
  }

  private static func collectPreformattedText(from nodes: [Node]) -> String {
    var result = ""
    for node in nodes {
      switch node {
      case .text(let text):
        result += text
      case .element(let tag, _, let children):
        if tag == "br" {
          result += "\n"
        } else if !skippedTags.contains(tag) {
          result += collectPreformattedText(from: children)
        }
      }
    }
    return result
  }

  private static func resolvedHref(_ href: String, baseURL: URL?) -> String {
    guard let baseURL,
      !href.hasPrefix("#"),
      !href.contains("://"),
      !href.hasPrefix("mailto:")
    else {
      return href
    }
    return URL(string: href, relativeTo: baseURL)?.absoluteString ?? href
  }

  private static func parseAlignment(_ attributes: [String: String]) -> WordAlignment? {
    if let align = attributes["align"]?.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased(),
      let parsed = alignmentValue(align)
    {
      return parsed
    }
    if let style = attributes["style"] {
      for declaration in style.split(separator: ";") {
        let parts = declaration.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { continue }
        let property = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if property == "text-align" {
          let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          if let parsed = alignmentValue(value) {
            return parsed
          }
        }
      }
    }
    return nil
  }

  private static func alignmentValue(_ value: String) -> WordAlignment? {
    switch value {
    case "left", "start": return .left
    case "center": return .center
    case "right", "end": return .right
    default: return nil
    }
  }

  private static func collapseHTMLWhitespace(_ text: String, dropLeadingSpace: Bool) -> String {
    var output = ""
    output.reserveCapacity(text.count)
    var inWhitespace = dropLeadingSpace
    for char in text {
      if char == " " || char == "\t" || char == "\n" || char == "\r" {
        if !inWhitespace {
          output.append(" ")
          inWhitespace = true
        }
      } else {
        output.append(char)
        inWhitespace = false
      }
    }
    return output
  }

  private static func trimTrailingWhitespace(from runs: inout [WordRun]) {
    while let last = runs.last, !last.isLineBreak, !last.isCode {
      let trimmed = String(last.text.reversed().drop(while: { $0 == " " }).reversed())
      if trimmed.isEmpty {
        runs.removeLast()
      } else {
        runs[runs.count - 1].text = trimmed
        break
      }
    }
  }

  static func decodeEntities(_ text: String) -> String {
    HTMLNamedEntities.decode(text, convertNBSPToSpace: false)
  }
}

// MARK: - NSAttributedString -> WordBlock Builder (backwards compatibility + NSTextTableBlock)

private struct WordAttributedBuilder {
  let attributed: NSAttributedString

  func buildBlocks() -> [WordBlock] {
    let source = attributed.string as NSString
    guard source.length > 0 else { return [] }

    var blocks: [WordBlock] = []
    var cursor = 0

    var activeTableID: ObjectIdentifier?
    var activeTableCells: [Int: [Int: (cell: RawTableCell, paragraphs: [WordParagraph])]] = [:]

    func flushActiveTable() {
      guard activeTableID != nil else { return }
      defer {
        activeTableID = nil
        activeTableCells = [:]
      }
      let sortedRowKeys = activeTableCells.keys.sorted()
      var rawRows: [RawTableRow] = []
      for (rowOffset, rowKey) in sortedRowKeys.enumerated() {
        guard let cols = activeTableCells[rowKey] else { continue }
        let sortedColKeys = cols.keys.sorted()
        let cells = sortedColKeys.compactMap { colKey -> RawTableCell? in
          guard var entry = cols[colKey] else { return nil }
          entry.cell.paragraphs = entry.paragraphs
          return entry.cell
        }
        if !cells.isEmpty {
          rawRows.append(RawTableRow(cells: cells, isHeader: rowOffset == 0))
        }
      }
      if let table = normalizeTableGrid(rows: rawRows, indentLevel: 0) {
        blocks.append(.table(table))
      }
    }

    while cursor < source.length {
      var start = 0
      var end = 0
      var contentsEnd = 0
      source.getParagraphStart(
        &start,
        end: &end,
        contentsEnd: &contentsEnd,
        for: NSRange(location: cursor, length: 0)
      )
      let range = NSRange(location: start, length: contentsEnd - start)
      let style =
        range.length > 0
        ? (attributed.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
          as? NSParagraphStyle)
        : (cursor < source.length
          ? (attributed.attribute(.paragraphStyle, at: cursor, effectiveRange: nil)
            as? NSParagraphStyle)
          : nil)

      if let tableBlock = style?.textBlocks.compactMap({ $0 as? NSTextTableBlock }).first {
        let tableID = ObjectIdentifier(tableBlock.table)
        if activeTableID != nil && activeTableID != tableID {
          flushActiveTable()
        }
        activeTableID = tableID
        let paragraph = makeParagraph(range: range, style: style)
        let row = tableBlock.startingRow
        let col = tableBlock.startingColumn
        if var existing = activeTableCells[row]?[col] {
          existing.paragraphs.append(paragraph)
          activeTableCells[row]?[col] = existing
        } else {
          let cell = RawTableCell(
            paragraphs: [],
            isHeader: row == 0,
            alignment: paragraph.alignment,
            colspan: max(1, tableBlock.columnSpan),
            rowspan: max(1, tableBlock.rowSpan)
          )
          activeTableCells[row, default: [:]][col] = (cell, [paragraph])
        }
      } else {
        flushActiveTable()
        blocks.append(.paragraph(makeParagraph(range: range, style: style)))
      }

      cursor = max(end, cursor + 1)
    }

    flushActiveTable()
    return blocks
  }

  private func makeParagraph(range: NSRange, style: NSParagraphStyle?) -> WordParagraph {
    let alignment: WordAlignment?
    switch style?.alignment {
    case .center: alignment = .center
    case .right: alignment = .right
    case .left: alignment = .left
    default: alignment = nil
    }
    guard range.length > 0 else {
      return WordParagraph(kind: .body, runs: [], alignment: alignment)
    }

    let isList = style?.textLists.isEmpty == false
    let contentRange = isList ? rangeAfterListMarker(range) : range

    let kind: WordParagraph.Kind
    if isList {
      let format = String(describing: style?.textLists.last?.markerFormat).lowercased()
      let depth = max(0, (style?.textLists.count ?? 1) - 1)
      kind =
        ["decimal", "roman", "alpha", "latin"].contains(where: format.contains)
        ? .ordered(level: depth) : .bullet(level: depth)
    } else {
      kind = headingLevel(range).map(WordParagraph.Kind.heading) ?? .body
    }

    var runs: [WordRun] = []
    attributed.enumerateAttributes(in: contentRange) { attributes, runRange, _ in
      let text = (attributed.string as NSString).substring(with: runRange)
      guard !text.isEmpty else { return }
      let font = attributes[.font] as? NSFont
      let traits = font?.fontDescriptor.symbolicTraits ?? []
      let isStrike = (attributes[.strikethroughStyle] as? Int ?? 0) != 0
      let hyperlink: String?
      if let url = attributes[.link] as? URL {
        hyperlink = url.absoluteString
      } else if let link = attributes[.link] {
        hyperlink = String(describing: link)
      } else {
        hyperlink = nil
      }
      runs.append(
        WordRun(
          text: text.replacingOccurrences(of: "\t", with: " "),
          isBold: traits.contains(.bold),
          isItalic: traits.contains(.italic),
          isStrikethrough: isStrike,
          isCode: traits.contains(.monoSpace),
          pointSize: font?.pointSize ?? 0,
          hyperlink: hyperlink
        )
      )
    }
    return WordParagraph(kind: kind, runs: runs, alignment: alignment)
  }

  private func rangeAfterListMarker(_ range: NSRange) -> NSRange {
    let raw = (attributed.string as NSString).substring(with: range)
    guard
      let regex = try? NSRegularExpression(pattern: #"^\s*(?:[•◦▪‣]\s*|\d+[.)]\s*)"#),
      let match = regex.firstMatch(
        in: raw,
        range: NSRange(location: 0, length: (raw as NSString).length)
      )
    else { return range }
    return NSRange(
      location: range.location + match.range.length,
      length: max(0, range.length - match.range.length)
    )
  }

  private func headingLevel(_ range: NSRange) -> Int? {
    var size: CGFloat = 0
    var bold = false
    attributed.enumerateAttribute(.font, in: range) { value, _, _ in
      guard let font = value as? NSFont else { return }
      size = max(size, font.pointSize)
      bold = bold || font.fontDescriptor.symbolicTraits.contains(.bold)
    }
    if size >= 22 { return 1 }
    if size >= 17 { return 2 }
    if size >= 14, bold { return 3 }
    return nil
  }
}

// MARK: - OpenXML Document Writer

private struct WordDocumentWriter {
  let blocks: [WordBlock]

  func entries() -> [(name: String, data: Data)] {
    var hyperlinks: [String: String] = [:]
    var nextHyperlinkID = 3

    let body = blocks.map { block -> String in
      switch block {
      case .paragraph(let paragraph):
        return renderParagraph(
          paragraph,
          hyperlinks: &hyperlinks,
          nextHyperlinkID: &nextHyperlinkID
        )
      case .table(let table):
        return renderTable(
          table,
          hyperlinks: &hyperlinks,
          nextHyperlinkID: &nextHyperlinkID
        )
      }
    }.joined()

    let document = xmlData(
      """
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <w:body>\(body)<w:sectPr><w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440"/></w:sectPr></w:body>
      </w:document>
      """
    )

    let hyperlinkRelationships =
      hyperlinks
      .sorted { $0.value < $1.value }
      .map { target, relationshipID in
        "<Relationship Id=\"\(relationshipID)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink\" Target=\"\(xmlAttributeEscaped(target))\" TargetMode=\"External\"/>"
      }
      .joined()
    let documentRelationships = xmlData(
      """
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>
        \(hyperlinkRelationships)
      </Relationships>
      """
    )

    return [
      ("[Content_Types].xml", Self.contentTypes),
      ("_rels/.rels", Self.rootRelationships),
      ("word/document.xml", document),
      ("word/_rels/document.xml.rels", documentRelationships),
      ("word/styles.xml", Self.styles),
      ("word/numbering.xml", Self.numbering),
    ]
  }

  private func renderTable(
    _ table: WordTable,
    hyperlinks: inout [String: String],
    nextHyperlinkID: inout Int
  ) -> String {
    guard table.columnCount > 0, !table.rows.isEmpty else { return "" }

    let contentWidth = 9360 - min(table.indentLevel, 6) * 360
    let colWidth = max(360, contentWidth / table.columnCount)
    let gridCols = (0..<table.columnCount).map { _ in "<w:gridCol w:w=\"\(colWidth)\"/>" }.joined()
    let tableIndent =
      table.indentLevel > 0
      ? "<w:tblInd w:w=\"\(min(table.indentLevel, 6) * 360)\" w:type=\"dxa\"/>"
      : ""

    let tblPr =
      "<w:tblPr>"
      + "<w:tblW w:w=\"0\" w:type=\"auto\"/>"
      + tableIndent
      + "<w:tblBorders>"
      + "<w:top w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D7DE\"/>"
      + "<w:left w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D7DE\"/>"
      + "<w:bottom w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D7DE\"/>"
      + "<w:right w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D7DE\"/>"
      + "<w:insideH w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D7DE\"/>"
      + "<w:insideV w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D7DE\"/>"
      + "</w:tblBorders>"
      + "<w:tblCellMar>"
      + "<w:top w:w=\"80\" w:type=\"dxa\"/>"
      + "<w:left w:w=\"120\" w:type=\"dxa\"/>"
      + "<w:bottom w:w=\"80\" w:type=\"dxa\"/>"
      + "<w:right w:w=\"120\" w:type=\"dxa\"/>"
      + "</w:tblCellMar>"
      + "<w:tblLook w:val=\"04A0\" w:firstRow=\"1\" w:lastRow=\"0\" w:firstColumn=\"0\" w:lastColumn=\"0\" w:noHBand=\"0\" w:noVBand=\"1\"/>"
      + "</w:tblPr>"

    let rowsXML = table.rows.map { row -> String in
      let trPr =
        row.isHeader
        ? "<w:trPr><w:cantSplit/><w:tblHeader/></w:trPr>"
        : "<w:trPr><w:cantSplit/></w:trPr>"

      let cellsXML = row.cells.map { cell -> String in
        var tcPrParts: [String] = []
        if cell.gridSpan > 1 {
          tcPrParts.append("<w:gridSpan w:val=\"\(cell.gridSpan)\"/>")
        }
        switch cell.verticalMerge {
        case .restart:
          tcPrParts.append("<w:vMerge w:val=\"restart\"/>")
        case .continuation:
          tcPrParts.append("<w:vMerge/>")
        case nil:
          break
        }
        if cell.isHeader {
          tcPrParts.append("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F2F4F7\"/>")
        }
        tcPrParts.append("<w:vAlign w:val=\"top\"/>")
        let tcPr = "<w:tcPr>\(tcPrParts.joined())</w:tcPr>"

        // OOXML requires every <w:tc> to contain at least one <w:p> element.
        let cellParagraphsXML: String
        if cell.paragraphs.isEmpty {
          if let alignment = cell.alignment {
            cellParagraphsXML = "<w:p><w:pPr><w:jc w:val=\"\(alignment.rawValue)\"/></w:pPr></w:p>"
          } else {
            cellParagraphsXML = "<w:p/>"
          }
        } else {
          cellParagraphsXML = cell.paragraphs.map { rawParagraph in
            var paragraph = rawParagraph
            if paragraph.alignment == nil {
              paragraph.alignment = cell.alignment
            }
            return renderParagraph(
              paragraph,
              hyperlinks: &hyperlinks,
              nextHyperlinkID: &nextHyperlinkID
            )
          }.joined()
        }

        return "<w:tc>\(tcPr)\(cellParagraphsXML)</w:tc>"
      }.joined()

      return "<w:tr>\(trPr)\(cellsXML)</w:tr>"
    }.joined()

    return "<w:tbl>\(tblPr)<w:tblGrid>\(gridCols)</w:tblGrid>\(rowsXML)</w:tbl>"
  }

  private func renderParagraph(
    _ paragraph: WordParagraph,
    hyperlinks: inout [String: String],
    nextHyperlinkID: inout Int
  ) -> String {
    // Emit <w:pPr> children in ECMA-376 CT_PPrBase schema order:
    // pStyle -> numPr -> pBdr -> shd -> spacing -> ind -> jc
    var pPrParts: [String] = []
    let isCodeBlock: Bool

    switch paragraph.kind {
    case .body:
      isCodeBlock = false
      if paragraph.quoteDepth > 0 {
        pPrParts.append(
          "<w:pBdr><w:left w:val=\"single\" w:sz=\"18\" w:space=\"8\" w:color=\"D0D7DE\"/></w:pBdr>"
        )
        pPrParts.append("<w:ind w:left=\"\(min(paragraph.quoteDepth, 6) * 360)\"/>")
      }
    case .heading(let level):
      isCodeBlock = false
      let clamped = min(max(level, 1), 6)
      pPrParts.append("<w:pStyle w:val=\"Heading\(clamped)\"/>")
      if paragraph.quoteDepth > 0 {
        pPrParts.append(
          "<w:pBdr><w:left w:val=\"single\" w:sz=\"18\" w:space=\"8\" w:color=\"D0D7DE\"/></w:pBdr>"
        )
        pPrParts.append("<w:ind w:left=\"\(min(paragraph.quoteDepth, 6) * 360)\"/>")
      }
    case .bullet(let level):
      isCodeBlock = false
      let ilvl = min(max(level, 0), 4)
      pPrParts.append("<w:numPr><w:ilvl w:val=\"\(ilvl)\"/><w:numId w:val=\"1\"/></w:numPr>")
    case .ordered(let level):
      isCodeBlock = false
      let ilvl = min(max(level, 0), 4)
      pPrParts.append("<w:numPr><w:ilvl w:val=\"\(ilvl)\"/><w:numId w:val=\"2\"/></w:numPr>")
    case .blockquote:
      isCodeBlock = false
      pPrParts.append(
        "<w:pBdr><w:left w:val=\"single\" w:sz=\"18\" w:space=\"8\" w:color=\"D0D7DE\"/></w:pBdr>"
      )
      pPrParts.append("<w:spacing w:before=\"60\" w:after=\"60\"/>")
      pPrParts.append("<w:ind w:left=\"\(min(max(paragraph.quoteDepth, 1), 6) * 360)\"/>")
    case .codeBlock:
      isCodeBlock = true
      pPrParts.append(
        "<w:pBdr>"
          + "<w:top w:val=\"single\" w:sz=\"4\" w:space=\"4\" w:color=\"D0D7DE\"/>"
          + "<w:left w:val=\"single\" w:sz=\"4\" w:space=\"6\" w:color=\"D0D7DE\"/>"
          + "<w:bottom w:val=\"single\" w:sz=\"4\" w:space=\"4\" w:color=\"D0D7DE\"/>"
          + "<w:right w:val=\"single\" w:sz=\"4\" w:space=\"6\" w:color=\"D0D7DE\"/>"
          + "</w:pBdr>"
      )
      pPrParts.append("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F6F8FA\"/>")
      pPrParts.append(
        "<w:spacing w:before=\"80\" w:after=\"80\" w:line=\"260\" w:lineRule=\"auto\"/>")
      if paragraph.quoteDepth > 0 {
        pPrParts.append("<w:ind w:left=\"\(min(paragraph.quoteDepth, 6) * 360)\"/>")
      }
    case .thematicBreak:
      isCodeBlock = false
      pPrParts.append(
        "<w:pBdr><w:bottom w:val=\"single\" w:sz=\"6\" w:space=\"1\" w:color=\"D0D7DE\"/></w:pBdr>"
      )
      pPrParts.append("<w:spacing w:before=\"120\" w:after=\"120\"/>")
    }

    if let alignment = paragraph.alignment {
      pPrParts.append("<w:jc w:val=\"\(alignment.rawValue)\"/>")
    }

    let paragraphProperties = pPrParts.isEmpty ? "" : "<w:pPr>\(pPrParts.joined())</w:pPr>"

    let runsXML = paragraph.runs.map { run -> String in
      if run.isLineBreak {
        return "<w:r><w:br/></w:r>"
      }
      // Emit <w:rPr> children in ECMA-376 CT_RPr schema order:
      // rFonts -> b -> i -> strike -> color -> sz -> u -> shd
      var properties: [String] = []
      if run.isCode {
        properties.append("<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/>")
      }
      if run.isBold { properties.append("<w:b/>") }
      if run.isItalic { properties.append("<w:i/>") }
      if run.isStrikethrough { properties.append("<w:strike/>") }
      if run.hyperlink != nil {
        properties.append("<w:color w:val=\"0969DA\"/>")
      }
      if run.pointSize > 0 {
        properties.append("<w:sz w:val=\"\(Int((run.pointSize * 2).rounded()))\"/>")
      } else if run.isCode {
        properties.append("<w:sz w:val=\"20\"/>")
      }
      if run.hyperlink != nil {
        properties.append("<w:u w:val=\"single\"/>")
      }
      if run.isCode && !isCodeBlock {
        properties.append("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F0F2F5\"/>")
      }

      let runProperties = properties.isEmpty ? "" : "<w:rPr>\(properties.joined())</w:rPr>"
      let text =
        "<w:r>\(runProperties)<w:t xml:space=\"preserve\">\(xmlEscaped(run.text))</w:t></w:r>"

      guard let target = run.hyperlink else { return text }
      let relationshipID: String
      if let existing = hyperlinks[target] {
        relationshipID = existing
      } else {
        relationshipID = "rId\(nextHyperlinkID)"
        nextHyperlinkID += 1
        hyperlinks[target] = relationshipID
      }
      return "<w:hyperlink r:id=\"\(relationshipID)\" w:history=\"1\">\(text)</w:hyperlink>"
    }.joined()

    return "<w:p>\(paragraphProperties)\(runsXML)</w:p>"
  }

  private static let contentTypes = xmlData(
    """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
      <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
      <Default Extension="xml" ContentType="application/xml"/>
      <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
      <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
      <Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>
    </Types>
    """
  )

  private static let rootRelationships = xmlData(
    """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
    </Relationships>
    """
  )

  private static let styles = xmlData(
    """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
      <w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>
      <w:style w:type="table" w:default="1" w:styleId="TableNormal"><w:name w:val="Normal Table"/><w:semiHidden/><w:unhideWhenUsed/></w:style>
      <w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="32"/></w:rPr></w:style>
      <w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="1"/></w:pPr><w:rPr><w:b/><w:sz w:val="28"/></w:rPr></w:style>
      <w:style w:type="paragraph" w:styleId="Heading3"><w:name w:val="heading 3"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="2"/></w:pPr><w:rPr><w:b/><w:sz w:val="24"/></w:rPr></w:style>
      <w:style w:type="paragraph" w:styleId="Heading4"><w:name w:val="heading 4"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="3"/></w:pPr><w:rPr><w:b/><w:sz w:val="22"/></w:rPr></w:style>
      <w:style w:type="paragraph" w:styleId="Heading5"><w:name w:val="heading 5"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="4"/></w:pPr><w:rPr><w:b/><w:sz w:val="20"/></w:rPr></w:style>
      <w:style w:type="paragraph" w:styleId="Heading6"><w:name w:val="heading 6"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:outlineLvl w:val="5"/></w:pPr><w:rPr><w:b/><w:i/><w:sz w:val="20"/></w:rPr></w:style>
    </w:styles>
    """
  )

  private static let numbering = xmlData(
    """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
      <w:abstractNum w:abstractNumId="0">
        <w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="1"><w:numFmt w:val="bullet"/><w:lvlText w:val="◦"/><w:pPr><w:ind w:left="1440" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="2"><w:numFmt w:val="bullet"/><w:lvlText w:val="▪"/><w:pPr><w:ind w:left="2160" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="3"><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:pPr><w:ind w:left="2880" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="4"><w:numFmt w:val="bullet"/><w:lvlText w:val="◦"/><w:pPr><w:ind w:left="3600" w:hanging="360"/></w:pPr></w:lvl>
      </w:abstractNum>
      <w:abstractNum w:abstractNumId="1">
        <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%2."/><w:pPr><w:ind w:left="1440" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="2"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%3."/><w:pPr><w:ind w:left="2160" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="3"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%4."/><w:pPr><w:ind w:left="2880" w:hanging="360"/></w:pPr></w:lvl>
        <w:lvl w:ilvl="4"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%5."/><w:pPr><w:ind w:left="3600" w:hanging="360"/></w:pPr></w:lvl>
      </w:abstractNum>
      <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>
      <w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num>
    </w:numbering>
    """
  )
}

// MARK: - OpenXML Document Reader (DOCX -> Markdown)

private final class WordDocumentParser: NSObject, XMLParserDelegate {
  private struct ParsedCell {
    var paragraphs: [WordParagraph] = []
    var gridSpan: Int = 1
    var isVerticalContinuation: Bool = false
  }

  private enum ParsedBlock {
    case paragraph(WordParagraph)
    case table([[ParsedCell]])
  }

  private let relationships: [String: String]
  private let numberingFormats: [String: String]
  private var blocks: [ParsedBlock] = []
  private var paragraph: WordParagraph?
  private var run: WordRun?
  private var hyperlinkID: String?
  private var isReadingText = false

  private var tableDepth = 0
  private var currentTableRows: [[ParsedCell]] = []
  private var currentRowCells: [ParsedCell] = []
  private var currentRowGridBefore = 0
  private var currentRowConsumedGridBefore = false
  private var currentCell: ParsedCell?

  init(relationships: [String: String], numberingFormats: [String: String]) {
    self.relationships = relationships
    self.numberingFormats = numberingFormats
  }

  static func parse(
    _ data: Data,
    relationships: [String: String],
    numberingFormats: [String: String]
  ) throws -> String {
    let delegate = WordDocumentParser(
      relationships: relationships,
      numberingFormats: numberingFormats
    )
    let parser = try safeXMLParser(data)
    parser.delegate = delegate
    guard parser.parse() else { throw OfficeOpenXMLDocument.Error.invalidDocument }
    return delegate.markdown()
  }

  func parser(
    _ parser: XMLParser,
    didStartElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    let name = localName(elementName)
    switch name {
    case "tbl":
      tableDepth += 1
      if tableDepth == 1 {
        currentTableRows = []
      }
    case "tr":
      if tableDepth == 1 {
        currentRowCells = []
        currentRowGridBefore = 0
        currentRowConsumedGridBefore = false
      }
    case "gridBefore":
      if tableDepth == 1,
        currentRowCells.isEmpty,
        let value = namespacedValue("val", in: attributeDict),
        let skipped = Int(value)
      {
        currentRowGridBefore = max(0, min(256, skipped))
      }
    case "tc":
      if tableDepth == 1 {
        if !currentRowConsumedGridBefore {
          currentRowConsumedGridBefore = true
          if currentRowGridBefore > 0 {
            currentRowCells.append(
              contentsOf: repeatElement(ParsedCell(), count: currentRowGridBefore))
          }
        }
        currentCell = ParsedCell()
      }
    case "gridSpan":
      if tableDepth == 1,
        let value = namespacedValue("val", in: attributeDict),
        let span = Int(value)
      {
        currentCell?.gridSpan = max(1, min(256, span))
      }
    case "vMerge":
      if tableDepth == 1 {
        let value = namespacedValue("val", in: attributeDict)
        if value == nil || value == "continue" {
          currentCell?.isVerticalContinuation = true
        }
      }
    case "p":
      paragraph = WordParagraph(kind: .body, runs: [])
    case "pStyle":
      guard let value = namespacedValue("val", in: attributeDict),
        value.lowercased().hasPrefix("heading"),
        let level = Int(value.filter(\.isNumber))
      else { return }
      paragraph?.kind = .heading(min(max(level, 1), 6))
    case "numId":
      guard let value = namespacedValue("val", in: attributeDict) else { return }
      paragraph?.kind = numberingFormats[value] == "bullet" ? .bullet(level: 0) : .ordered(level: 0)
    case "jc":
      if let value = namespacedValue("val", in: attributeDict) {
        switch value {
        case "left": paragraph?.alignment = .left
        case "center": paragraph?.alignment = .center
        case "right": paragraph?.alignment = .right
        default: break
        }
      }
    case "hyperlink":
      hyperlinkID = namespacedValue("id", in: attributeDict)
    case "r":
      run = WordRun(
        text: "",
        isBold: false,
        isItalic: false,
        pointSize: 0,
        hyperlink: hyperlinkID.flatMap { relationships[$0] }
      )
    case "b":
      run?.isBold = namespacedValue("val", in: attributeDict) != "0"
    case "i":
      run?.isItalic = namespacedValue("val", in: attributeDict) != "0"
    case "strike":
      run?.isStrikethrough = namespacedValue("val", in: attributeDict) != "0"
    case "rFonts":
      let fontName =
        (namespacedValue("ascii", in: attributeDict) ?? namespacedValue("hAnsi", in: attributeDict)
        ?? "")
        .lowercased()
      if ["menlo", "courier", "monaco", "consolas", "sf mono"].contains(where: fontName.contains) {
        run?.isCode = true
      }
    case "sz":
      if let value = namespacedValue("val", in: attributeDict), let halfPoints = Double(value) {
        run?.pointSize = CGFloat(halfPoints / 2)
      }
    case "t":
      isReadingText = true
    case "tab":
      run?.text += "\t"
    case "br", "cr":
      run?.text += "\n"
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    if isReadingText { run?.text += string }
  }

  func parser(
    _ parser: XMLParser,
    didEndElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    switch localName(elementName) {
    case "t":
      isReadingText = false
    case "r":
      if let run, !run.text.isEmpty { paragraph?.runs.append(run) }
      run = nil
    case "hyperlink":
      hyperlinkID = nil
    case "p":
      if let paragraph {
        if tableDepth >= 1 {
          currentCell?.paragraphs.append(paragraph)
        } else {
          blocks.append(.paragraph(paragraph))
        }
      }
      paragraph = nil
    case "tc":
      if tableDepth == 1, let cell = currentCell {
        currentRowCells.append(cell)
        if cell.gridSpan > 1 {
          for _ in 1..<cell.gridSpan {
            currentRowCells.append(ParsedCell())
          }
        }
        currentCell = nil
      }
    case "tr":
      if tableDepth == 1 {
        if !currentRowCells.isEmpty {
          currentTableRows.append(currentRowCells)
        }
        currentRowCells = []
      }
    case "tbl":
      if tableDepth == 1 {
        if !currentTableRows.isEmpty {
          blocks.append(.table(currentTableRows))
        }
        currentTableRows = []
      }
      tableDepth = max(0, tableDepth - 1)
    default:
      break
    }
  }

  private func markdown() -> String {
    var lines: [String] = []
    var previousWasList = false

    for block in blocks {
      switch block {
      case .paragraph(let paragraph):
        let isHeading: Bool
        let prefix: String
        let isList: Bool
        switch paragraph.kind {
        case .body, .codeBlock, .thematicBreak:
          prefix = ""
          isHeading = false
          isList = false
        case .blockquote:
          prefix = "> "
          isHeading = false
          isList = false
        case .heading(let level):
          prefix = String(repeating: "#", count: level) + " "
          isHeading = true
          isList = false
        case .bullet:
          prefix = "- "
          isHeading = false
          isList = true
        case .ordered:
          prefix = "1. "
          isHeading = false
          isList = true
        }

        let content = coalesceAdjacentCodeRuns(paragraph.runs).map { run in
          markdown(run: run, suppressEmphasis: isHeading)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)

        guard !content.isEmpty else {
          if lines.last?.isEmpty == false { lines.append("") }
          previousWasList = false
          continue
        }
        if !lines.isEmpty, lines.last?.isEmpty == false, !(previousWasList && isList) {
          lines.append("")
        }
        lines.append(prefix + content)
        previousWasList = isList

      case .table(let rows):
        let tableLines = markdownTable(rows)
        guard !tableLines.isEmpty else { continue }
        if !lines.isEmpty, lines.last?.isEmpty == false {
          lines.append("")
        }
        lines.append(contentsOf: tableLines)
        previousWasList = false
      }
    }

    while lines.first?.isEmpty == true { lines.removeFirst() }
    while lines.last?.isEmpty == true { lines.removeLast() }
    return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
  }

  private func markdownTable(_ rows: [[ParsedCell]]) -> [String] {
    let columnCount = rows.map(\.count).max() ?? 0
    guard columnCount > 0 else { return [] }

    func renderCell(_ cell: ParsedCell, isHeader: Bool) -> String {
      guard !cell.isVerticalContinuation else { return "" }
      let renderedParagraphs = cell.paragraphs.compactMap { paragraph -> String? in
        let text = coalesceAdjacentCodeRuns(paragraph.runs).map { run in
          markdown(run: run, suppressEmphasis: isHeader)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.replacingOccurrences(of: "\n", with: "<br>")
      }
      return renderedParagraphs.joined(separator: "<br>")
        .replacingOccurrences(of: "|", with: "\\|")
    }

    var output: [String] = []
    let headerRow = rows[0]
    let headerCells = (0..<columnCount).map { col -> String in
      col < headerRow.count ? renderCell(headerRow[col], isHeader: true) : ""
    }
    output.append("| " + headerCells.joined(separator: " | ") + " |")

    let alignmentSourceRow = rows.count > 1 ? rows[1] : rows[0]
    let separators = (0..<columnCount).map { col -> String in
      let alignment =
        col < alignmentSourceRow.count
        ? alignmentSourceRow[col].paragraphs.first?.alignment
        : nil
      switch alignment {
      case .left: return ":---"
      case .center: return ":---:"
      case .right: return "---:"
      case nil: return "---"
      }
    }
    output.append("| " + separators.joined(separator: " | ") + " |")

    for row in rows.dropFirst() {
      let cells = (0..<columnCount).map { col -> String in
        col < row.count ? renderCell(row[col], isHeader: false) : ""
      }
      output.append("| " + cells.joined(separator: " | ") + " |")
    }
    return output
  }

  private func coalesceAdjacentCodeRuns(_ runs: [WordRun]) -> [WordRun] {
    var merged: [WordRun] = []
    merged.reserveCapacity(runs.count)
    for run in runs {
      if run.isCode,
        !run.isLineBreak,
        !run.text.contains("\n"),
        let last = merged.last,
        last.isCode,
        !last.isLineBreak,
        !last.text.contains("\n"),
        last.hyperlink == run.hyperlink
      {
        merged[merged.count - 1].text += run.text
      } else {
        merged.append(run)
      }
    }
    return merged
  }

  private func markdown(run: WordRun, suppressEmphasis: Bool) -> String {
    if run.isCode {
      guard !run.text.isEmpty else { return "" }
      var rendered = wrapMarkdownCodeSpan(run.text)
      if let target = run.hyperlink {
        rendered = "[\(rendered)](\(target))"
      }
      return rendered
    }

    let leading = run.text.prefix(while: \.isWhitespace)
    let afterLeading = run.text.dropFirst(leading.count)
    let trailing = afterLeading.reversed().prefix(while: \.isWhitespace).reversed()
    let core = afterLeading.dropLast(trailing.count)
    guard !core.isEmpty else { return run.text }

    var rendered = markdownEscaped(String(core))

    if let target = run.hyperlink {
      rendered = "[\(rendered)](\(target))"
    }
    if !suppressEmphasis {
      if run.isStrikethrough {
        rendered = "~~\(rendered)~~"
      }
      if run.isBold && run.isItalic {
        rendered = "***\(rendered)***"
      } else if run.isBold {
        rendered = "**\(rendered)**"
      } else if run.isItalic {
        rendered = "*\(rendered)*"
      }
    }
    return String(leading) + rendered + String(trailing)
  }
}

private final class RelationshipsParser: NSObject, XMLParserDelegate {
  private(set) var relationships: [String: String] = [:]

  static func parse(_ data: Data) throws -> [String: String] {
    let delegate = RelationshipsParser()
    let parser = try safeXMLParser(data)
    parser.delegate = delegate
    guard parser.parse() else { throw OfficeOpenXMLDocument.Error.invalidDocument }
    return delegate.relationships
  }

  func parser(
    _ parser: XMLParser,
    didStartElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    guard localName(elementName) == "Relationship",
      attributeDict["Type"]?.hasSuffix("/hyperlink") == true,
      let id = attributeDict["Id"],
      let target = attributeDict["Target"]
    else { return }
    relationships[id] = target
  }
}

private final class NumberingParser: NSObject, XMLParserDelegate {
  private var currentAbstractID: String?
  private var currentNumID: String?
  private var formats: [String: String] = [:]
  private var numToAbstract: [String: String] = [:]

  static func parse(_ data: Data) throws -> [String: String] {
    let delegate = NumberingParser()
    let parser = try safeXMLParser(data)
    parser.delegate = delegate
    guard parser.parse() else { throw OfficeOpenXMLDocument.Error.invalidDocument }
    return delegate.numToAbstract.reduce(into: [:]) { result, pair in
      result[pair.key] = delegate.formats[pair.value] ?? "decimal"
    }
  }

  func parser(
    _ parser: XMLParser,
    didStartElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    switch localName(elementName) {
    case "abstractNum":
      currentAbstractID = namespacedValue("abstractNumId", in: attributeDict)
    case "numFmt":
      if let currentAbstractID, formats[currentAbstractID] == nil,
        let value = namespacedValue("val", in: attributeDict)
      {
        formats[currentAbstractID] = value
      }
    case "num":
      currentNumID = namespacedValue("numId", in: attributeDict)
    case "abstractNumId":
      if let currentNumID, let value = namespacedValue("val", in: attributeDict) {
        numToAbstract[currentNumID] = value
      }
    default:
      break
    }
  }

  func parser(
    _ parser: XMLParser,
    didEndElement elementName: String,
    namespaceURI: String?,
    qualifiedName qName: String?
  ) {
    switch localName(elementName) {
    case "abstractNum": currentAbstractID = nil
    case "num": currentNumID = nil
    default: break
    }
  }
}

private struct ZipArchive {
  private static let maximumPartSize = 64 * 1_024 * 1_024
  private static let maximumEntryCount = 10_000

  private struct Entry {
    let flags: UInt16
    let method: UInt16
    let checksum: UInt32
    let compressedSize: Int
    let uncompressedSize: Int
    let localHeaderOffset: Int
  }

  private let data: Data
  private let entries: [String: Entry]

  init(data: Data) throws {
    // ZIP offsets are relative to the first archive byte. A Data slice keeps
    // its parent's nonzero indices, so normalize once at the parser boundary
    // instead of making every range and integer read translate indices.
    let archive = Data(data)
    self.data = archive
    self.entries = try Self.readDirectory(from: archive)
  }

  func data(for name: String) throws -> Data? {
    guard let entry = entries[name] else { return nil }
    guard entry.flags & 0x0001 == 0 else {
      throw OfficeOpenXMLDocument.Error.invalidArchive
    }
    guard entry.compressedSize <= Self.maximumPartSize,
      entry.uncompressedSize <= Self.maximumPartSize
    else { throw OfficeOpenXMLDocument.Error.partTooLarge }
    let offset = entry.localHeaderOffset
    guard data.uint32(at: offset) == 0x0403_4B50,
      let nameLength = data.uint16(at: offset + 26),
      let extraLength = data.uint16(at: offset + 28)
    else { throw OfficeOpenXMLDocument.Error.invalidArchive }

    let start = offset + 30 + Int(nameLength) + Int(extraLength)
    let end = start + entry.compressedSize
    guard start >= 0, end <= data.count else {
      throw OfficeOpenXMLDocument.Error.invalidArchive
    }
    let payload = data.subdata(in: start..<end)
    let decoded: Data
    switch entry.method {
    case 0:
      guard entry.compressedSize == entry.uncompressedSize else {
        throw OfficeOpenXMLDocument.Error.invalidArchive
      }
      decoded = payload
    case 8:
      decoded = try Self.inflate(payload, uncompressedSize: entry.uncompressedSize)
    default:
      throw OfficeOpenXMLDocument.Error.unsupportedCompression(entry.method)
    }
    guard decoded.count == entry.uncompressedSize, Self.crc(decoded) == entry.checksum else {
      throw OfficeOpenXMLDocument.Error.invalidArchive
    }
    return decoded
  }

  static func write(entries: [(name: String, data: Data)]) -> Data {
    struct CentralEntry {
      let name: Data
      let checksum: UInt32
      let size: UInt32
      let offset: UInt32
    }

    var archive = Data()
    var centralEntries: [CentralEntry] = []
    for entry in entries {
      let name = Data(entry.name.utf8)
      let size = UInt32(entry.data.count)
      let checksum = crc(entry.data)
      let offset = UInt32(archive.count)

      archive.appendLE(UInt32(0x0403_4B50))
      archive.appendLE(UInt16(20))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(checksum)
      archive.appendLE(size)
      archive.appendLE(size)
      archive.appendLE(UInt16(name.count))
      archive.appendLE(UInt16(0))
      archive.append(name)
      archive.append(entry.data)
      centralEntries.append(
        CentralEntry(name: name, checksum: checksum, size: size, offset: offset))
    }

    let centralOffset = UInt32(archive.count)
    for entry in centralEntries {
      archive.appendLE(UInt32(0x0201_4B50))
      archive.appendLE(UInt16(20))
      archive.appendLE(UInt16(20))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(entry.checksum)
      archive.appendLE(entry.size)
      archive.appendLE(entry.size)
      archive.appendLE(UInt16(entry.name.count))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt16(0))
      archive.appendLE(UInt32(0))
      archive.appendLE(entry.offset)
      archive.append(entry.name)
    }

    let centralSize = UInt32(archive.count) - centralOffset
    archive.appendLE(UInt32(0x0605_4B50))
    archive.appendLE(UInt16(0))
    archive.appendLE(UInt16(0))
    archive.appendLE(UInt16(centralEntries.count))
    archive.appendLE(UInt16(centralEntries.count))
    archive.appendLE(centralSize)
    archive.appendLE(centralOffset)
    archive.appendLE(UInt16(0))
    return archive
  }

  private static func readDirectory(from data: Data) throws -> [String: Entry] {
    guard data.count >= 22 else { throw OfficeOpenXMLDocument.Error.invalidArchive }
    let lowerBound = max(0, data.count - 65_557)
    guard
      let endOffset = stride(from: data.count - 22, through: lowerBound, by: -1)
        .first(where: { data.uint32(at: $0) == 0x0605_4B50 }),
      let entryCount = data.uint16(at: endOffset + 10),
      let centralOffset = data.uint32(at: endOffset + 16)
    else { throw OfficeOpenXMLDocument.Error.invalidArchive }

    guard entryCount <= maximumEntryCount else {
      throw OfficeOpenXMLDocument.Error.invalidArchive
    }
    var result: [String: Entry] = [:]
    var cursor = Int(centralOffset)
    for _ in 0..<entryCount {
      guard data.uint32(at: cursor) == 0x0201_4B50,
        let flags = data.uint16(at: cursor + 8),
        let method = data.uint16(at: cursor + 10),
        let checksum = data.uint32(at: cursor + 16),
        let compressedSize = data.uint32(at: cursor + 20),
        let uncompressedSize = data.uint32(at: cursor + 24),
        let nameLength = data.uint16(at: cursor + 28),
        let extraLength = data.uint16(at: cursor + 30),
        let commentLength = data.uint16(at: cursor + 32),
        let localOffset = data.uint32(at: cursor + 42)
      else { throw OfficeOpenXMLDocument.Error.invalidArchive }

      let nameStart = cursor + 46
      let nameEnd = nameStart + Int(nameLength)
      guard nameEnd <= data.count,
        let name = String(data: data.subdata(in: nameStart..<nameEnd), encoding: .utf8)
      else { throw OfficeOpenXMLDocument.Error.invalidArchive }
      result[name] = Entry(
        flags: flags,
        method: method,
        checksum: checksum,
        compressedSize: Int(compressedSize),
        uncompressedSize: Int(uncompressedSize),
        localHeaderOffset: Int(localOffset)
      )
      cursor = nameEnd + Int(extraLength) + Int(commentLength)
    }
    return result
  }

  private static func inflate(_ data: Data, uncompressedSize: Int) throws -> Data {
    guard uncompressedSize > 0 else { return Data() }
    var output = Data(count: uncompressedSize)
    let outputCount = output.count
    let result = data.withUnsafeBytes { inputBuffer in
      output.withUnsafeMutableBytes { outputBuffer -> (status: Int32, input: Int, output: Int) in
        guard let input = inputBuffer.bindMemory(to: Bytef.self).baseAddress,
          let destination = outputBuffer.bindMemory(to: Bytef.self).baseAddress
        else { return (Z_DATA_ERROR, 0, 0) }
        var stream = z_stream()
        stream.next_in = UnsafeMutablePointer(mutating: input)
        stream.avail_in = uInt(data.count)
        stream.next_out = destination
        stream.avail_out = uInt(outputCount)
        let initialized = inflateInit2_(
          &stream,
          -MAX_WBITS,
          ZLIB_VERSION,
          Int32(MemoryLayout<z_stream>.size)
        )
        guard initialized == Z_OK else { return (initialized, 0, 0) }
        defer { inflateEnd(&stream) }
        let status = zlib.inflate(&stream, Z_FINISH)
        return (status, Int(stream.total_in), Int(stream.total_out))
      }
    }
    guard result.status == Z_STREAM_END,
      result.input == data.count,
      result.output == uncompressedSize
    else { throw OfficeOpenXMLDocument.Error.invalidArchive }
    return output
  }

  private static func crc(_ data: Data) -> UInt32 {
    data.withUnsafeBytes { buffer in
      guard let baseAddress = buffer.bindMemory(to: Bytef.self).baseAddress else { return 0 }
      return UInt32(zlib.crc32(0, baseAddress, uInt(data.count)))
    }
  }
}

private func localName(_ qualifiedName: String) -> String {
  qualifiedName.split(separator: ":").last.map(String.init) ?? qualifiedName
}

private func namespacedValue(_ name: String, in attributes: [String: String]) -> String? {
  attributes[name] ?? attributes.first { localName($0.key) == name }?.value
}

private func xmlData(_ string: String) -> Data {
  Data(string.utf8)
}

private func xmlEscaped(_ string: String) -> String {
  var result = ""
  result.reserveCapacity(string.count)
  for scalar in string.unicodeScalars {
    let value = scalar.value
    // Strip illegal XML 1.0 control characters while keeping tab, LF, CR.
    if (value < 0x20 && value != 0x09 && value != 0x0A && value != 0x0D)
      || value == 0xFFFE || value == 0xFFFF
    {
      continue
    }
    switch scalar {
    case "&": result += "&amp;"
    case "<": result += "&lt;"
    case ">": result += "&gt;"
    default: result.unicodeScalars.append(scalar)
    }
  }
  return result
}

private func xmlAttributeEscaped(_ string: String) -> String {
  xmlEscaped(string)
    .replacingOccurrences(of: "\"", with: "&quot;")
    .replacingOccurrences(of: "'", with: "&apos;")
}

private func markdownEscaped(_ string: String) -> String {
  var escaped = string.replacingOccurrences(of: "\\", with: "\\\\")
  for character in ["`", "*", "_", "[", "]"] {
    escaped = escaped.replacingOccurrences(of: character, with: "\\\(character)")
  }
  return escaped
}

private func wrapMarkdownCodeSpan(_ content: String) -> String {
  var longestRun = 0
  var currentRun = 0
  for character in content {
    if character == "`" {
      currentRun += 1
      longestRun = max(longestRun, currentRun)
    } else {
      currentRun = 0
    }
  }
  let delimiter = String(repeating: "`", count: longestRun + 1)
  let needsPadding =
    content.hasPrefix("`") || content.hasSuffix("`")
    || (content.hasPrefix(" ") && content.hasSuffix(" ") && !content.allSatisfy { $0 == " " })
  if needsPadding {
    return "\(delimiter) \(content) \(delimiter)"
  }
  return "\(delimiter)\(content)\(delimiter)"
}

private func safeXMLParser(_ data: Data) throws -> XMLParser {
  guard data.count <= 64 * 1_024 * 1_024,
    data.range(of: Data("<!DOCTYPE".utf8)) == nil,
    data.range(of: Data("<!ENTITY".utf8)) == nil
  else { throw OfficeOpenXMLDocument.Error.invalidDocument }

  let parser = XMLParser(data: data)
  parser.shouldResolveExternalEntities = false
  return parser
}

extension Data {
  fileprivate func uint16(at offset: Int) -> UInt16? {
    guard offset >= 0, offset <= count, count - offset >= 2 else { return nil }
    let start = index(startIndex, offsetBy: offset)
    return UInt16(self[start]) | (UInt16(self[index(after: start)]) << 8)
  }

  fileprivate func uint32(at offset: Int) -> UInt32? {
    guard offset >= 0, offset <= count, count - offset >= 4 else { return nil }
    let start = index(startIndex, offsetBy: offset)
    return UInt32(self[start])
      | (UInt32(self[index(start, offsetBy: 1)]) << 8)
      | (UInt32(self[index(start, offsetBy: 2)]) << 16)
      | (UInt32(self[index(start, offsetBy: 3)]) << 24)
  }

  fileprivate mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
    var littleEndian = value.littleEndian
    Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
  }
}
