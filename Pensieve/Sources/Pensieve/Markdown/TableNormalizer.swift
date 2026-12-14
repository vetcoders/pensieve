import Foundation
import Markdown

enum TableNormalizer {
  private static let ansiPattern = "\u{001B}\\[[0-?]*[ -/]*[@-~]"
  private static let ansiRegex = try! NSRegularExpression(pattern: ansiPattern)

  private static let boxScalarValues: Set<UInt32> = [
    0x250C, 0x2510, 0x2514, 0x2518, 0x251C, 0x2524, 0x252C, 0x2534, 0x253C,
    0x2500, 0x2550, 0x2554, 0x2557, 0x255A, 0x255D, 0x2560, 0x2563, 0x2566,
    0x2569, 0x256C, 0x250F, 0x2513, 0x2517, 0x251B, 0x251D, 0x2525, 0x2533,
    0x253B, 0x256D, 0x256E, 0x2570, 0x256F, 0x2502, 0x2503, 0x2551,
  ]

  private static let borderScalarValues: Set<UInt32> = boxScalarValues.union([
    0x007C, 0x002B, 0x002D, 0x003D, 0x003A,
  ])

  private static let unicodeReplacements: [(String, String)] = [
    ("\u{2325}", "Option"),
    ("\u{2318}", "Cmd"),
    ("\u{21E7}", "Shift"),
    ("\u{2303}", "Ctrl"),
    ("\u{232B}", "Backspace"),
    ("\u{238B}", "Esc"),
    ("\u{21E5}", "Tab"),
    ("\u{21A9}", "Enter"),
    ("\u{2192}", "->"),
    ("\u{2190}", "<-"),
    ("\u{2191}", "^"),
    ("\u{2193}", "v"),
    ("\u{2713}", "[x]"),
    ("\u{2717}", "[ ]"),
    ("\u{2022}", "*"),
    ("\u{2026}", "..."),
    ("\u{2014}", "--"),
    ("\u{2013}", "-"),
    ("\u{201C}", "\""),
    ("\u{201D}", "\""),
    ("\u{2018}", "'"),
    ("\u{2019}", "'"),
  ]

  enum Source {
    case command
    case paste
  }

  /// Parse the surrounding document as well: a selected or pasted fragment
  /// does not include the fences or the header that may protect that fragment.
  static func normalize(
    _ text: String, asciiSafe: Bool = false, source: Source = .command,
    prefix: Substring = "", suffix: Substring = ""
  ) -> String {
    var protected = ProtectedTableLines()
    let context = prefix + text + suffix
    protected.visit(Document(parsing: String(context)))
    let firstLine = prefix.reduce(1) { isMarkdownLineEnding($1) ? $0 + 1 : $0 }
    var output = ""
    var buffer: [(body: String, ending: String)] = []

    func flushBuffer() {
      guard let last = buffer.last else { return }
      if let markdown = tableToMarkdown(buffer.map(\.body), source: source) {
        let ending = buffer.first?.ending ?? "\n"
        let converted = asciiSafe ? makeASCIISafe(markdown) : markdown
        output += converted.replacingOccurrences(of: "\n", with: ending) + last.ending
      } else {
        for line in buffer { output += line.body + line.ending }
      }
      buffer.removeAll(keepingCapacity: true)
    }

    var remaining = text[...]
    var line = firstLine
    while !remaining.isEmpty {
      let end = remaining.firstIndex(where: isMarkdownLineEnding) ?? remaining.endIndex
      let body = String(remaining[..<end])
      let ending = end == remaining.endIndex ? "" : String(remaining[end])
      remaining =
        end == remaining.endIndex
        ? remaining[end...] : remaining.suffix(from: remaining.index(after: end))
      let partialFirstLine = line == firstLine && prefix.last.map(isMarkdownLineEnding) == false
      let partialLastLine =
        remaining.isEmpty && ending.isEmpty && suffix.first.map(isMarkdownLineEnding) == false
      if partialFirstLine || partialLastLine {
        flushBuffer()
        output += body + ending
      } else if protected.code.contains(line) || protected.tables.contains(line) {
        flushBuffer()
        let convert = asciiSafe && protected.tables.contains(line) && looksLikeTableRow(body)
        output += (convert ? makeASCIISafe(body) : body) + ending
      } else if looksLikeTableRow(body) {
        buffer.append((body, ending))
      } else {
        flushBuffer()
        output += body + ending
      }
      line += 1
    }
    flushBuffer()
    return output
  }

  private struct ProtectedTableLines: MarkupWalker {
    var tables = IndexSet()
    var code = IndexSet()

    mutating func visitTable(_ table: Table) {
      if let range = table.range {
        tables.insert(integersIn: range.lowerBound.line...range.upperBound.line)
      }
    }

    mutating func visitCodeBlock(_ block: CodeBlock) {
      if let range = block.range {
        code.insert(integersIn: range.lowerBound.line...range.upperBound.line)
      }
    }
  }

  static func containsTableSmell(_ text: String) -> Bool {
    text.split(whereSeparator: isMarkdownLineEnding).contains { looksLikeTableRow(String($0)) }
  }

  static func containsMarkdownTable(_ text: String) -> Bool {
    guard text.contains("|"), text.contains("-") else { return false }
    var probe = ProtectedTableLines()
    probe.visit(Document(parsing: text))
    return !probe.tables.isEmpty
  }

  static func isPartialLinePasteContext(prefix: Substring, suffix: Substring) -> Bool {
    let partialFirstLine = prefix.last.map(isMarkdownLineEnding) == false
    let partialLastLine = suffix.first.map(isMarkdownLineEnding) == false
    return partialFirstLine || partialLastLine
  }

  static func hasHTMLTableCandidate(_ html: String) -> Bool {
    html.range(of: "<table", options: .caseInsensitive) != nil
  }

  static func hasTSVCandidate(_ text: String) -> Bool {
    text.contains("\t") && text.contains(where: isMarkdownLineEnding)
  }

  static func isProtectedPasteContext(prefix: Substring, suffix: Substring) -> Bool {
    let probeText = "pensieve_paste_probe"
    let context = String(prefix) + probeText + String(suffix)
    var protected = ProtectedTableLines()
    protected.visit(Document(parsing: context))
    let probeLine = prefix.reduce(1) { isMarkdownLineEnding($1) ? $0 + 1 : $0 }
    return protected.code.contains(probeLine) || protected.tables.contains(probeLine)
  }

  static func markdownTable(fromHTML html: String, asciiSafe: Bool = false) -> String? {
    guard hasHTMLTableCandidate(html) else { return nil }
    guard let parsed = HTMLTableParser.parse(html) else { return nil }
    guard
      let table = renderMarkdownTable(
        rows: parsed.rows,
        alignments: parsed.alignments,
        asciiSafe: asciiSafe
      )
    else { return nil }
    if let caption = parsed.caption {
      let renderedCaption = asciiSafe ? makeASCIISafe(caption) : caption
      return "\(renderedCaption)\n\n\(table)"
    }
    return table
  }

  static func markdownTable(fromTSV tsv: String, asciiSafe: Bool = false) -> String? {
    guard hasTSVCandidate(tsv) else { return nil }
    guard !containsTableSmell(tsv), !containsMarkdownTable(tsv) else { return nil }
    guard !containsFenceLine(tsv) else { return nil }
    guard let rows = parseTSVRows(tsv) else { return nil }
    return renderMarkdownTable(rows: rows, alignments: [], asciiSafe: asciiSafe)
  }

  private static func stripANSI(_ string: String) -> String {
    let range = NSRange(location: 0, length: (string as NSString).length)
    return ansiRegex.stringByReplacingMatches(
      in: string,
      options: [],
      range: range,
      withTemplate: ""
    )
  }

  // cmark source ranges count these three endings. Unicode separators are
  // ordinary content, including when a fence token immediately follows one.
  private static func isMarkdownLineEnding(_ character: Character) -> Bool {
    character == "\n" || character == "\r" || character == "\r\n"
  }

  private static func makeASCIISafe(_ text: String) -> String {
    unicodeReplacements.reduce(text) { partial, replacement in
      partial.replacingOccurrences(of: replacement.0, with: replacement.1)
    }
  }

  private static func normalizePipes(_ line: String) -> String {
    line
      .replacingOccurrences(of: "\u{2502}", with: "|")
      .replacingOccurrences(of: "\u{2503}", with: "|")
      .replacingOccurrences(of: "\u{2551}", with: "|")
      .replacingOccurrences(of: "\u{00A6}", with: "|")
  }

  private static func looksLikeBorderLine(_ line: String) -> Bool {
    let stripped = normalizePipes(stripANSI(line)).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !stripped.isEmpty else { return false }

    if stripped.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
      return false
    }

    return stripped.unicodeScalars.allSatisfy { scalar in
      CharacterSet.whitespacesAndNewlines.contains(scalar)
        || borderScalarValues.contains(scalar.value)
    }
  }

  private static func looksLikeTableRow(_ line: String) -> Bool {
    let stripped = stripANSI(line)
    if stripped.unicodeScalars.contains(where: { boxScalarValues.contains($0.value) }) {
      return true
    }

    let pipeNormalized = normalizePipes(stripped)
    let trimmed = pipeNormalized.trimmingCharacters(in: .whitespacesAndNewlines)

    if isASCIIBorder(trimmed) {
      return true
    }

    let pipeCount = trimmed.reduce(0) { count, character in
      count + (character == "|" ? 1 : 0)
    }
    return pipeCount >= 3 && (trimmed.hasPrefix("|") || trimmed.hasSuffix("|"))
  }

  private static func isASCIIBorder(_ line: String) -> Bool {
    guard line.hasPrefix("+"), line.hasSuffix("+"), line.count >= 3 else { return false }
    let inner = line.dropFirst().dropLast()
    return !inner.isEmpty
      && inner.allSatisfy { character in
        character == "-" || character == "=" || character == "+"
      }
  }

  private static func parseRowCells(_ line: String) -> [String]? {
    let normalized = normalizePipes(stripANSI(line))
    guard normalized.contains("|") else { return nil }

    var parts =
      normalized
      .split(separator: "|", omittingEmptySubsequences: false)
      .map(String.init)

    if parts.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      parts.removeFirst()
    }
    if parts.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      parts.removeLast()
    }

    let cells = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    return cells.isEmpty ? nil : cells
  }

  private static func tableToMarkdown(_ tableLines: [String], source: Source) -> String? {
    // A clipboard fragment with bare pipe rows can be a Markdown syntax
    // example, including a deliberately invalid table. Require a terminal
    // frame for automatic conversion. The explicit command can infer one.
    if source == .paste
      && !tableLines.contains(where: { line in
        let trimmed = stripANSI(line).trimmingCharacters(in: .whitespaces)
        return isASCIIBorder(trimmed)
          || trimmed.unicodeScalars.first.map { boxScalarValues.contains($0.value) } == true
      })
    {
      return nil
    }
    var data: [[String]] = []
    for line in tableLines {
      let stripped = stripANSI(line).trimmingCharacters(in: .whitespaces)
      if isASCIIBorder(stripped)
        || (looksLikeBorderLine(line) && !normalizePipes(stripped).contains("|"))
      {
        continue
      }
      // A literal pipe in a box-drawn cell is content. Replacing the frame
      // with Markdown pipes would also turn that content into a new column.
      if stripped.contains("|") && stripped != normalizePipes(stripped) { return nil }
      guard !stripped.contains("\\|"), let cells = parseRowCells(line) else { return nil }
      data.append(cells)
    }

    guard let commonWidth = data.first?.count, data.count >= 2,
      data.allSatisfy({ $0.count == commonWidth })
    else { return nil }

    return renderMarkdownTable(rows: data, alignments: [], asciiSafe: false)
  }

  private enum ColumnAlignment {
    case none
    case left
    case center
    case right

    var delimiter: String {
      switch self {
      case .none: return "---"
      case .left: return ":---"
      case .center: return ":---:"
      case .right: return "---:"
      }
    }
  }

  /// Aggregate cell cap (`rows * columns`) enforced before dense padding so a
  /// ragged clipboard payload cannot allocate millions of cells on the editor
  /// thread.
  static let maxRenderedCells = 50_000

  private static func withinCellBudget(rowCount: Int, columnCount: Int) -> Bool {
    guard rowCount > 0, columnCount > 0 else { return false }
    let (totalCells, overflow) = rowCount.multipliedReportingOverflow(by: columnCount)
    return !overflow && totalCells <= maxRenderedCells
  }

  private static func renderMarkdownTable(
    rows: [[String]],
    alignments: [ColumnAlignment],
    asciiSafe: Bool
  ) -> String? {
    guard let header = rows.first, !header.isEmpty else { return nil }
    let columnCount = rows.map(\.count).max() ?? 0
    guard columnCount >= 1 else { return nil }
    guard withinCellBudget(rowCount: rows.count, columnCount: columnCount) else { return nil }

    let paddedRows = rows.map { row -> [String] in
      if row.count >= columnCount {
        return Array(row.prefix(columnCount))
      }
      return row + Array(repeating: "", count: columnCount - row.count)
    }

    let delimiters = (0..<columnCount).map { column -> String in
      if column < alignments.count {
        return alignments[column].delimiter
      }
      return ColumnAlignment.none.delimiter
    }

    var markdown: [String] = []
    markdown.append("| " + paddedRows[0].joined(separator: " | ") + " |")
    markdown.append("|" + delimiters.joined(separator: "|") + "|")
    for row in paddedRows.dropFirst() {
      markdown.append("| " + row.joined(separator: " | ") + " |")
    }
    let rendered = markdown.joined(separator: "\n")
    return asciiSafe ? makeASCIISafe(rendered) : rendered
  }

  /// Escapes literal clipboard text so characters that carry Markdown or HTML
  /// meaning render as the original visible text instead of active syntax.
  private static func escapeLiteralCellText(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.count)
    var index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      switch character {
      case "\\", "|", "<", "*", "_", "~", "`", "[", "]":
        result.append("\\")
        result.append(character)
      case "&":
        if looksLikeHTMLEntityReference(at: index, in: text) {
          result.append("\\&")
        } else {
          result.append("&")
        }
      default:
        result.append(character)
      }
      index = text.index(after: index)
    }
    return result
  }

  private static func looksLikeHTMLEntityReference(
    at ampIndex: String.Index,
    in text: String
  ) -> Bool {
    let afterAmp = text.index(after: ampIndex)
    guard afterAmp < text.endIndex else { return false }
    let windowEnd =
      text.index(afterAmp, offsetBy: 33, limitedBy: text.endIndex) ?? text.endIndex
    guard let semi = text[afterAmp..<windowEnd].firstIndex(of: ";"), semi > afterAmp else {
      return false
    }
    let body = text[afterAmp..<semi]
    if body.hasPrefix("#") {
      let digits = body.dropFirst()
      guard !digits.isEmpty else { return false }
      if digits.hasPrefix("x") || digits.hasPrefix("X") {
        let hex = digits.dropFirst()
        return !hex.isEmpty && hex.allSatisfy(\.isHexDigit)
      }
      return digits.allSatisfy(\.isNumber)
    }
    guard let first = body.first, first.isASCII && first.isLetter else { return false }
    return body.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
  }

  /// Inside a GFM table cell code span, `\|` is the only sequence unescaped by
  /// the table parser; other backslashes stay literal, so only `|` is escaped.
  private static func escapePipesInCodeSpan(_ text: String) -> String {
    guard text.contains("|") else { return text }
    return text.replacingOccurrences(of: "|", with: "\\|")
  }

  private static func containsFenceLine(_ text: String) -> Bool {
    let normalized =
      text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    return normalized.split(separator: "\n", omittingEmptySubsequences: false).contains { line in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      return trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
    }
  }

  private static func formatLiteralCellLines(_ raw: String) -> String {
    let normalized =
      raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines =
      normalized
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .map(escapeLiteralCellText)
    return lines.joined(separator: "<br>")
  }

  private static func formatPreEscapedCellLines(_ raw: String) -> String {
    let normalized =
      raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines =
      normalized
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    return lines.joined(separator: "<br>")
  }

  private static func parseTSVRows(_ raw: String) -> [[String]]? {
    let normalized =
      raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")

    var records: [[String]] = []
    var currentRow: [String] = []
    var currentField = ""
    var atFieldStart = true
    var inQuotes = false
    var afterClosingQuote = false

    var index = normalized.startIndex
    while index < normalized.endIndex {
      let ch = normalized[index]
      if inQuotes {
        if ch == "\"" {
          let next = normalized.index(after: index)
          if next < normalized.endIndex && normalized[next] == "\"" {
            currentField.append("\"")
            index = normalized.index(after: next)
            continue
          }
          inQuotes = false
          afterClosingQuote = true
          index = next
          continue
        }
        currentField.append(ch)
        index = normalized.index(after: index)
      } else {
        if atFieldStart && ch == "\"" {
          inQuotes = true
          atFieldStart = false
          index = normalized.index(after: index)
        } else if ch == "\t" {
          currentRow.append(currentField)
          currentField = ""
          atFieldStart = true
          afterClosingQuote = false
          index = normalized.index(after: index)
        } else if ch == "\n" {
          currentRow.append(currentField)
          records.append(currentRow)
          currentRow = []
          currentField = ""
          atFieldStart = true
          afterClosingQuote = false
          index = normalized.index(after: index)
        } else {
          if afterClosingQuote {
            guard ch == " " else { return nil }
          } else {
            currentField.append(ch)
            atFieldStart = false
          }
          index = normalized.index(after: index)
        }
      }
    }

    if inQuotes {
      return nil
    }
    if !currentRow.isEmpty || !currentField.isEmpty {
      currentRow.append(currentField)
      records.append(currentRow)
    }

    let leadingBlankCount = records.prefix(while: { record in
      record.count == 1 && record[0].trimmingCharacters(in: .whitespaces).isEmpty
    }).count
    if leadingBlankCount > 0 {
      records.removeFirst(leadingBlankCount)
    }
    while let last = records.last,
      last.count == 1 && last[0].trimmingCharacters(in: .whitespaces).isEmpty
    {
      records.removeLast()
    }

    guard records.count >= 2 else { return nil }
    guard records.allSatisfy({ $0.count >= 2 }) else { return nil }

    let maxColumns = records.map(\.count).max() ?? 0
    guard maxColumns >= 2 else { return nil }
    guard withinCellBudget(rowCount: records.count, columnCount: maxColumns) else { return nil }

    let rows = records.map { row in
      row.map(formatLiteralCellLines)
    }

    // Reject tab-indented source code / Makefile recipes where every row starts
    // with an empty first column or most rows only have leading tabs before code.
    if rows.allSatisfy({ $0.first?.isEmpty == true }) {
      return nil
    }
    let indentedCodeLikeCount = rows.reduce(0) { count, row in
      let isIndentedSingleValue =
        row.first?.isEmpty == true && row.filter({ !$0.isEmpty }).count <= 1
      return count + (isIndentedSingleValue ? 1 : 0)
    }
    if indentedCodeLikeCount * 2 >= rows.count {
      return nil
    }

    let hasAnyContent = rows.contains { row in row.contains { !$0.isEmpty } }
    guard hasAnyContent else { return nil }

    if rows.count == 2 {
      guard abs(rows[0].count - rows[1].count) <= 1 else { return nil }
    } else {
      var widthCounts: [Int: Int] = [:]
      for row in rows {
        widthCounts[row.count, default: 0] += 1
      }
      let modeCount = widthCounts.values.max() ?? 0
      guard modeCount * 2 > rows.count else { return nil }
    }

    return rows.map { row in
      if row.count >= maxColumns { return row }
      return row + Array(repeating: "", count: maxColumns - row.count)
    }
  }

  private struct ParsedHTMLTable {
    let caption: String?
    let rows: [[String]]
    let alignments: [ColumnAlignment]
  }

  private enum HTMLTableParser {
    private enum Token {
      case openTag(name: String, attributes: [String: String], selfClosing: Bool)
      case closeTag(name: String)
      case text(String)
    }

    private enum InlineKind {
      case bold
      case italic
      case code
      case strike
      case link(href: String)
    }

    private enum InlineSegment {
      case text(String)
      case bold(String)
      case italic(String)
      case strike(String)
      case code(content: String, preserveIndentation: Bool)

      var isBold: Bool {
        if case .bold = self { return true }
        return false
      }

      var endsWithNewline: Bool {
        switch self {
        case .text(let value): return value.isEmpty || value.hasSuffix("\n")
        case .bold(let value), .italic(let value), .strike(let value):
          return value.hasSuffix("\n")
        case .code(let content, _): return content.hasSuffix("\n")
        }
      }

      var endsWithAlphanumeric: Bool {
        switch self {
        case .text(let value):
          return value.last.map { $0.isLetter || $0.isNumber } ?? false
        default:
          return false
        }
      }

      var startsWithAlphanumeric: Bool {
        switch self {
        case .text(let value):
          return value.first.map { $0.isLetter || $0.isNumber } ?? false
        default:
          return false
        }
      }
    }

    private struct InlineFrame {
      let kind: InlineKind?
      var segments: [InlineSegment] = []
      var preserveIndentation: Bool = false
    }

    private enum TableSection {
      case head
      case body
      case foot
    }

    private enum RowspanState {
      case remaining(Int)
      case untilGroupEnd
    }

    private static let maxColspan = 64
    private static let maxRowspan = 1000
    private static let skippedSubtreeTags: Set<String> = [
      "style", "script", "noscript", "title", "head", "colgroup",
    ]
    private static let rawTextTags: Set<String> = ["style", "script"]
    private static let voidTags: Set<String> = [
      "area", "base", "br", "col", "embed", "hr", "img", "input",
      "link", "meta", "param", "source", "track", "wbr",
    ]
    private static let cellBlockTags: Set<String> = [
      "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6",
      "blockquote", "pre", "ul", "ol",
    ]

    static func parse(_ html: String) -> ParsedHTMLTable? {
      let normalized =
        html
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
      let tokens = tokenize(normalized)

      var skipStack: [String] = []
      var tableDepth = 0
      var topLevelTableCount = 0
      var hasProseOutsideTable = false

      var section: TableSection = .body
      var headRows: [[String]] = []
      var bodyRows: [[String]] = []
      var footRows: [[String]] = []
      var alignments: [ColumnAlignment] = []
      var sourceCellCount = 0
      var activeRowspans: [RowspanState?] = []
      var allocatedCellCount = 0
      var budgetExceeded = false
      var inCaption = false
      var captionBuffer = ""

      var inRow = false
      var currentRowCells: [String] = []
      var currentColumnIndex = 0

      var inCell = false
      var currentCellColspan = 1
      var currentCellRowspan: RowspanState?
      var inlineFrames: [InlineFrame] = []
      var preDepth = 0

      func reserveCellBudget(_ additionalCells: Int) -> Bool {
        guard !budgetExceeded else { return false }
        let (nextCount, overflow) = allocatedCellCount.addingReportingOverflow(additionalCells)
        if overflow || nextCount > TableNormalizer.maxRenderedCells {
          budgetExceeded = true
          return false
        }
        allocatedCellCount = nextCount
        return true
      }

      func appendToCaption(_ text: String) {
        guard !text.isEmpty else { return }
        if text.hasPrefix(" "), captionBuffer.hasSuffix(" ") {
          captionBuffer.append(contentsOf: text.dropFirst())
        } else {
          captionBuffer.append(text)
        }
      }

      func appendToActiveFrame(_ text: String) {
        guard !text.isEmpty, !inlineFrames.isEmpty else { return }
        let lastIndex = inlineFrames.count - 1
        if case .text(var existing) = inlineFrames[lastIndex].segments.last {
          _ = inlineFrames[lastIndex].segments.removeLast()
          if text.hasPrefix(" "), existing.hasSuffix(" "), preDepth == 0 {
            existing.append(contentsOf: text.dropFirst())
          } else {
            existing.append(text)
          }
          inlineFrames[lastIndex].segments.append(.text(existing))
        } else {
          inlineFrames[lastIndex].segments.append(.text(text))
        }
      }

      func appendSegmentToActiveFrame(_ segment: InlineSegment) {
        guard !inlineFrames.isEmpty else { return }
        let lastIndex = inlineFrames.count - 1
        switch segment {
        case .text(let text):
          appendToActiveFrame(text)
        case .bold(let content):
          guard !content.isEmpty else { return }
          if case .bold(var previous) = inlineFrames[lastIndex].segments.last {
            _ = inlineFrames[lastIndex].segments.removeLast()
            previous.append(content)
            inlineFrames[lastIndex].segments.append(.bold(previous))
          } else {
            inlineFrames[lastIndex].segments.append(.bold(content))
          }
        case .italic(let content):
          guard !content.isEmpty else { return }
          if case .italic(var previous) = inlineFrames[lastIndex].segments.last {
            _ = inlineFrames[lastIndex].segments.removeLast()
            previous.append(content)
            inlineFrames[lastIndex].segments.append(.italic(previous))
          } else {
            inlineFrames[lastIndex].segments.append(.italic(content))
          }
        case .strike(let content):
          guard !content.isEmpty else { return }
          if case .strike(var previous) = inlineFrames[lastIndex].segments.last {
            _ = inlineFrames[lastIndex].segments.removeLast()
            previous.append(content)
            inlineFrames[lastIndex].segments.append(.strike(previous))
          } else {
            inlineFrames[lastIndex].segments.append(.strike(content))
          }
        case .code(let content, let preserveIndentation):
          guard !content.isEmpty else { return }
          if case .code(var previousContent, let previousPreserve) = inlineFrames[lastIndex]
            .segments.last
          {
            _ = inlineFrames[lastIndex].segments.removeLast()
            previousContent.append(content)
            inlineFrames[lastIndex].segments.append(
              .code(
                content: previousContent,
                preserveIndentation: previousPreserve || preserveIndentation
              ))
          } else {
            inlineFrames[lastIndex].segments.append(
              .code(content: content, preserveIndentation: preserveIndentation))
          }
        }
      }

      func appendSoftBreakToActiveFrame() {
        guard !inlineFrames.isEmpty else { return }
        let lastIndex = inlineFrames.count - 1
        guard let lastSegment = inlineFrames[lastIndex].segments.last else { return }
        guard !lastSegment.endsWithNewline else { return }
        appendToActiveFrame("\n")
      }

      func rawText(of frame: InlineFrame) -> String {
        frame.segments.map { segment in
          switch segment {
          case .text(let value), .bold(let value), .italic(let value), .strike(let value):
            return value
          case .code(let content, _):
            return content
          }
        }.joined()
      }

      func renderSegments(of frame: InlineFrame) -> String {
        let segments = frame.segments
        return segments.indices.map { index in
          switch segments[index] {
          case .text(let value):
            return value
          case .bold(let content):
            return wrapInlineContent(content, kind: .bold)
          case .italic(let content):
            let adjacentToBold =
              (index > 0 && segments[index - 1].isBold)
              || (index + 1 < segments.count && segments[index + 1].isBold)
            let leftIsAlnum = index > 0 && segments[index - 1].endsWithAlphanumeric
            let rightIsAlnum =
              index + 1 < segments.count && segments[index + 1].startsWithAlphanumeric
            let useUnderscore = adjacentToBold && !leftIsAlnum && !rightIsAlnum
            return wrapInlineContent(
              content,
              kind: .italic,
              italicDelimiter: useUnderscore ? "_" : "*"
            )
          case .strike(let content):
            return wrapInlineContent(content, kind: .strike)
          case .code(let content, let preserveIndentation):
            return wrapInlineContent(
              content,
              kind: .code,
              preserveIndentation: preserveIndentation
            )
          }
        }.joined()
      }

      func collapseInlineFrameIntoParent(_ popped: InlineFrame) {
        guard let kind = popped.kind else {
          appendToActiveFrame(renderSegments(of: popped))
          return
        }
        switch kind {
        case .code:
          appendSegmentToActiveFrame(
            .code(content: rawText(of: popped), preserveIndentation: popped.preserveIndentation))
        case .bold:
          appendSegmentToActiveFrame(.bold(renderSegments(of: popped)))
        case .italic:
          appendSegmentToActiveFrame(.italic(renderSegments(of: popped)))
        case .strike:
          appendSegmentToActiveFrame(.strike(renderSegments(of: popped)))
        case .link:
          let rendered = wrapInlineContent(
            renderSegments(of: popped),
            kind: kind,
            preserveIndentation: popped.preserveIndentation
          )
          appendToActiveFrame(rendered)
        }
      }

      func consumeActiveRowspanAtCurrentColumn() -> Bool {
        guard !budgetExceeded,
          currentColumnIndex < activeRowspans.count,
          let state = activeRowspans[currentColumnIndex]
        else {
          return false
        }
        guard reserveCellBudget(1) else { return false }
        currentRowCells.append("")
        switch state {
        case .remaining(let count):
          activeRowspans[currentColumnIndex] = count > 1 ? .remaining(count - 1) : nil
        case .untilGroupEnd:
          break
        }
        currentColumnIndex += 1
        return true
      }

      func advancePastOccupiedColumns() {
        while consumeActiveRowspanAtCurrentColumn() {}
      }

      func flushCell() {
        guard inCell else { return }
        defer {
          inCell = false
          currentCellColspan = 1
          currentCellRowspan = nil
          inlineFrames.removeAll(keepingCapacity: true)
          preDepth = 0
        }
        guard reserveCellBudget(currentCellColspan) else { return }
        while inlineFrames.count > 1 {
          let popped = inlineFrames.removeLast()
          collapseInlineFrameIntoParent(popped)
        }
        let rawCell = inlineFrames.first.map(renderSegments(of:)) ?? ""
        let formattedCell = TableNormalizer.formatPreEscapedCellLines(rawCell)
        currentRowCells.append(formattedCell)
        if currentCellColspan > 1 {
          currentRowCells.append(contentsOf: Array(repeating: "", count: currentCellColspan - 1))
        }
        if let rowspanState = currentCellRowspan {
          let needed = currentColumnIndex + currentCellColspan
          if needed > TableNormalizer.maxRenderedCells {
            budgetExceeded = true
            return
          }
          if activeRowspans.count < needed {
            activeRowspans.append(
              contentsOf: repeatElement(nil, count: needed - activeRowspans.count))
          }
          for offset in 0..<currentCellColspan {
            activeRowspans[currentColumnIndex + offset] = rowspanState
          }
        }
        currentColumnIndex += currentCellColspan
      }

      func flushRow() {
        flushCell()
        guard inRow else { return }
        if !budgetExceeded, let lastActiveColumn = activeRowspans.lastIndex(where: { $0 != nil }) {
          while currentColumnIndex <= lastActiveColumn {
            if consumeActiveRowspanAtCurrentColumn() {
              continue
            }
            guard !budgetExceeded else { break }
            guard reserveCellBudget(1) else { break }
            currentRowCells.append("")
            currentColumnIndex += 1
          }
        }
        while let last = activeRowspans.last, last == nil {
          activeRowspans.removeLast()
        }
        if !budgetExceeded, !currentRowCells.isEmpty {
          switch section {
          case .head: headRows.append(currentRowCells)
          case .body: bodyRows.append(currentRowCells)
          case .foot: footRows.append(currentRowCells)
          }
        }
        currentRowCells.removeAll(keepingCapacity: true)
        currentColumnIndex = 0
        inRow = false
      }

      func resetRowspanGroup() {
        flushRow()
        activeRowspans.removeAll(keepingCapacity: true)
      }

      func recordAlignment(_ alignment: ColumnAlignment, at column: Int) {
        guard alignment != .none else { return }
        if column >= alignments.count {
          alignments.append(
            contentsOf: Array(repeating: ColumnAlignment.none, count: column - alignments.count + 1)
          )
        }
        if alignments[column] == .none {
          alignments[column] = alignment
        }
      }

      for token in tokens {
        if budgetExceeded { return nil }
        switch token {
        case .openTag(let name, let attributes, let selfClosing):
          if !skipStack.isEmpty {
            if skippedSubtreeTags.contains(name) && !selfClosing {
              skipStack.append(name)
            }
            continue
          }
          if skippedSubtreeTags.contains(name) {
            if !selfClosing && !voidTags.contains(name) {
              skipStack.append(name)
            }
            continue
          }

          if name == "table" {
            if tableDepth == 0 {
              topLevelTableCount += 1
              if topLevelTableCount > 1 {
                return nil
              }
            }
            tableDepth += 1
            continue
          }

          guard tableDepth >= 1 else { continue }

          if tableDepth > 1 {
            if inCell {
              if name == "tr" || cellBlockTags.contains(name) || name == "br" {
                appendSoftBreakToActiveFrame()
              } else if name == "td" || name == "th" {
                appendToActiveFrame(" ")
              }
            }
            continue
          }

          switch name {
          case "caption":
            if !inCell {
              flushRow()
              if !captionBuffer.isEmpty && !captionBuffer.hasSuffix(" ") {
                captionBuffer.append(" ")
              }
              inCaption = !selfClosing
            }
          case "thead":
            inCaption = false
            resetRowspanGroup()
            section = .head
          case "tbody":
            inCaption = false
            resetRowspanGroup()
            section = .body
          case "tfoot":
            inCaption = false
            resetRowspanGroup()
            section = .foot
          case "tr":
            inCaption = false
            flushRow()
            inRow = true
            currentRowCells = []
            currentColumnIndex = 0
          case "th", "td":
            inCaption = false
            if !inRow {
              inRow = true
              currentRowCells = []
              currentColumnIndex = 0
            }
            flushCell()
            advancePastOccupiedColumns()
            inCell = true
            sourceCellCount += 1
            let requestedColspan = parseColspan(attributes["colspan"])
            var effectiveColspan = 1
            while effectiveColspan < requestedColspan {
              let probe = currentColumnIndex + effectiveColspan
              if probe < activeRowspans.count, activeRowspans[probe] != nil {
                break
              }
              effectiveColspan += 1
            }
            currentCellColspan = effectiveColspan
            currentCellRowspan = parseRowspan(attributes["rowspan"])
            let alignment = parseAlignment(attributes)
            recordAlignment(alignment, at: currentColumnIndex)
            inlineFrames = [InlineFrame(kind: nil)]
            preDepth = 0
          default:
            if inCaption && !inCell {
              if name == "br" || cellBlockTags.contains(name) {
                if !captionBuffer.isEmpty && !captionBuffer.hasSuffix(" ") {
                  captionBuffer.append(" ")
                }
              }
              continue
            }
            guard inCell else { continue }
            if name == "br" {
              appendSoftBreakToActiveFrame()
            } else if name == "img" {
              if let alt = attributes["alt"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                !alt.isEmpty
              {
                let inCodeSpan = inlineFrames.contains {
                  if case .code = $0.kind { return true }
                  return false
                }
                appendToActiveFrame(
                  inCodeSpan ? alt : TableNormalizer.escapeLiteralCellText(alt))
              }
            } else if cellBlockTags.contains(name) {
              appendSoftBreakToActiveFrame()
              if name == "pre" && !selfClosing {
                preDepth += 1
              }
            } else if !selfClosing {
              if let inlineKind = inlineKind(for: name, attributes: attributes) {
                let preserveIndent =
                  if case .code = inlineKind { preDepth > 0 } else { false }
                inlineFrames.append(
                  InlineFrame(kind: inlineKind, preserveIndentation: preserveIndent))
              }
            }
          }

        case .closeTag(let name):
          if !skipStack.isEmpty {
            if let match = skipStack.lastIndex(of: name) {
              skipStack.removeSubrange(match...)
            }
            continue
          }

          if name == "table" {
            if tableDepth == 1 {
              resetRowspanGroup()
            }
            if tableDepth > 0 {
              tableDepth -= 1
            }
            continue
          }

          guard tableDepth >= 1 else { continue }

          if tableDepth > 1 {
            if inCell && (name == "tr" || cellBlockTags.contains(name)) {
              appendSoftBreakToActiveFrame()
            }
            continue
          }

          switch name {
          case "caption":
            inCaption = false
          case "thead", "tbody", "tfoot":
            resetRowspanGroup()
            section = .body
          case "tr":
            flushRow()
          case "th", "td":
            flushCell()
          default:
            guard inCell else { continue }
            if cellBlockTags.contains(name) {
              if name == "pre" && preDepth > 0 {
                preDepth -= 1
              }
              appendSoftBreakToActiveFrame()
            } else if let targetKind = closingInlineKind(for: name) {
              if let matchIndex = inlineFrames.lastIndex(where: { matches($0.kind, targetKind) }),
                matchIndex > 0
              {
                while inlineFrames.count - 1 >= matchIndex {
                  let popped = inlineFrames.removeLast()
                  collapseInlineFrameIntoParent(popped)
                }
              }
            }
          }

        case .text(let raw):
          guard skipStack.isEmpty else { continue }
          let decoded = decodeEntities(raw)
          if tableDepth == 0 {
            if containsVisibleProse(decoded) {
              hasProseOutsideTable = true
            }
            continue
          }
          if inCaption && !inCell && tableDepth == 1 {
            let collapsed = collapseHorizontalSpaces(
              decoded.replacingOccurrences(of: "\n", with: " "))
            appendToCaption(TableNormalizer.escapeLiteralCellText(collapsed))
            continue
          }
          guard inCell else { continue }
          let inCodeSpan = inlineFrames.contains {
            if case .code = $0.kind { return true }
            return false
          }
          let preserveSpaces = preDepth > 0 || inCodeSpan
          appendCellText(
            decoded,
            preserveSpaces: preserveSpaces,
            preserveAllNewlines: preDepth > 0,
            appendText: { segment in
              let text = inCodeSpan ? segment : TableNormalizer.escapeLiteralCellText(segment)
              appendToActiveFrame(text)
            },
            appendBreak: appendSoftBreakToActiveFrame
          )
        }
      }

      if tableDepth >= 1 {
        resetRowspanGroup()
      }

      guard !budgetExceeded, topLevelTableCount == 1, !hasProseOutsideTable else { return nil }

      let allRows = headRows + bodyRows + footRows
      guard !allRows.isEmpty, sourceCellCount >= 2 else { return nil }
      let maxColumns = allRows.map(\.count).max() ?? 0
      guard maxColumns >= 1 else { return nil }
      guard TableNormalizer.withinCellBudget(rowCount: allRows.count, columnCount: maxColumns)
      else { return nil }
      guard !(allRows.count == 1 && maxColumns == 1) else { return nil }
      let hasAnyContent = allRows.contains { row in row.contains { !$0.isEmpty } }
      guard hasAnyContent else { return nil }

      let trimmedCaption = captionBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
      let caption = trimmedCaption.isEmpty ? nil : trimmedCaption
      return ParsedHTMLTable(caption: caption, rows: allRows, alignments: alignments)
    }

    private static func appendCellText(
      _ decoded: String,
      preserveSpaces: Bool,
      preserveAllNewlines: Bool,
      appendText: (String) -> Void,
      appendBreak: () -> Void
    ) {
      if preserveAllNewlines {
        let parts = decoded.split(separator: "\n", omittingEmptySubsequences: false)
        for (offset, part) in parts.enumerated() {
          if offset > 0 {
            appendBreak()
          }
          appendText(String(part))
        }
        return
      }

      if !decoded.contains("\n") {
        let collapsed = preserveSpaces ? decoded : collapseHorizontalSpaces(decoded)
        appendText(collapsed)
        return
      }

      let rawLines = decoded.split(separator: "\n", omittingEmptySubsequences: false)
      let nonEmptyLineIndices = rawLines.indices.filter {
        !rawLines[$0].trimmingCharacters(in: .whitespaces).isEmpty
      }
      if nonEmptyLineIndices.isEmpty {
        // Pure whitespace containing newlines (e.g. indentation between tags).
        appendText(" ")
        return
      }

      for (position, lineIndex) in nonEmptyLineIndices.enumerated() {
        if position > 0 {
          appendBreak()
        }
        var segment = String(rawLines[lineIndex])
        if !preserveSpaces {
          segment = collapseHorizontalSpaces(segment)
        }
        if position > 0 {
          segment = trimLeadingSpaces(segment)
        } else if lineIndex > rawLines.startIndex {
          // Leading newline before text after an inline tag behaves as a single word space.
          segment = " " + trimLeadingSpaces(segment)
        }
        if position < nonEmptyLineIndices.count - 1 {
          segment = trimTrailingSpaces(segment)
        } else if lineIndex < rawLines.index(before: rawLines.endIndex) {
          // Trailing newline after the last non-empty segment before an inline tag
          // behaves as a single word space in HTML.
          segment = trimTrailingSpaces(segment) + " "
        }
        appendText(segment)
      }
    }

    private static func collapseHorizontalSpaces(_ text: String) -> String {
      var result = ""
      result.reserveCapacity(text.count)
      var previousWasSpace = false
      for ch in text {
        if ch == " " || ch == "\t" {
          if !previousWasSpace {
            result.append(" ")
            previousWasSpace = true
          }
        } else {
          result.append(ch)
          previousWasSpace = false
        }
      }
      return result
    }

    private static func trimLeadingSpaces(_ text: String) -> String {
      String(text.drop(while: { $0 == " " || $0 == "\t" }))
    }

    private static func trimTrailingSpaces(_ text: String) -> String {
      var end = text.endIndex
      while end > text.startIndex {
        let prev = text.index(before: end)
        if text[prev] == " " || text[prev] == "\t" {
          end = prev
        } else {
          break
        }
      }
      return String(text[..<end])
    }

    private static func inlineKind(
      for tagName: String,
      attributes: [String: String]
    ) -> InlineKind? {
      switch tagName {
      case "strong", "b": return .bold
      case "em", "i": return .italic
      case "code": return .code
      case "del", "s", "strike": return .strike
      case "a":
        let href = attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .link(href: href)
      default:
        return nil
      }
    }

    private static func closingInlineKind(for tagName: String) -> InlineKind? {
      switch tagName {
      case "strong", "b": return .bold
      case "em", "i": return .italic
      case "code": return .code
      case "del", "s", "strike": return .strike
      case "a": return .link(href: "")
      default: return nil
      }
    }

    private static func matches(_ lhs: InlineKind?, _ rhs: InlineKind) -> Bool {
      switch (lhs, rhs) {
      case (.bold, .bold), (.italic, .italic), (.code, .code), (.strike, .strike),
        (.link, .link):
        return true
      default:
        return false
      }
    }

    private static func wrapInlineContent(
      _ raw: String,
      kind: InlineKind,
      preserveIndentation: Bool = false,
      italicDelimiter: String = "*"
    ) -> String {
      if case .code = kind, preserveIndentation {
        let codeLines = raw.split(separator: "\n", omittingEmptySubsequences: false).map { line in
          let lineText = String(line)
          guard !lineText.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
          return wrapCodeSpan(TableNormalizer.escapePipesInCodeSpan(lineText))
        }
        return codeLines.joined(separator: "\n")
      }

      let leadingEnd = raw.firstIndex { !$0.isWhitespace } ?? raw.endIndex
      if leadingEnd == raw.endIndex {
        return raw.contains("\n") ? "\n" : (raw.isEmpty ? "" : " ")
      }
      var trailingStart = raw.endIndex
      while trailingStart > leadingEnd {
        let prev = raw.index(before: trailingStart)
        if raw[prev].isWhitespace {
          trailingStart = prev
        } else {
          break
        }
      }

      let leading = String(raw[..<leadingEnd])
      let core = String(raw[leadingEnd..<trailingStart])
      let trailing = String(raw[trailingStart...])

      let wrapped: String
      switch kind {
      case .bold:
        wrapped = "**\(core)**"
      case .italic:
        wrapped = "\(italicDelimiter)\(core)\(italicDelimiter)"
      case .strike:
        wrapped = "~~\(core)~~"
      case .code:
        let codeLines = core.split(separator: "\n", omittingEmptySubsequences: false).map { line in
          let lineText = String(line).trimmingCharacters(in: .whitespaces)
          guard !lineText.isEmpty else { return "" }
          return wrapCodeSpan(TableNormalizer.escapePipesInCodeSpan(lineText))
        }
        wrapped = codeLines.joined(separator: "\n")
      case .link(let href):
        if let safeHref = sanitizedLinkDestination(href) {
          wrapped = "[\(core)](\(safeHref))"
        } else {
          wrapped = core
        }
      }

      return leading + wrapped + trailing
    }

    private static func wrapCodeSpan(_ content: String) -> String {
      var longestRun = 0
      var currentRun = 0
      for ch in content {
        if ch == "`" {
          currentRun += 1
          longestRun = max(longestRun, currentRun)
        } else {
          currentRun = 0
        }
      }
      let fence = String(repeating: "`", count: longestRun + 1)
      let needsPadding =
        content.hasPrefix("`") || content.hasSuffix("`")
        || (content.hasPrefix(" ") && content.hasSuffix(" ") && !content.allSatisfy { $0 == " " })
      if needsPadding {
        return "\(fence) \(content) \(fence)"
      }
      return "\(fence)\(content)\(fence)"
    }

    private static func sanitizedLinkDestination(_ rawHref: String) -> String? {
      let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      let lowered = trimmed.lowercased()
      if lowered.hasPrefix("javascript:") || lowered.hasPrefix("vbscript:")
        || lowered.hasPrefix("data:")
      {
        return nil
      }
      let tableSafe = trimmed.replacingOccurrences(of: "|", with: "%7C")
      if tableSafe.contains(" ") || tableSafe.contains("(") || tableSafe.contains(")") {
        return "<\(tableSafe)>"
      }
      return tableSafe
    }

    private static func parseColspan(_ value: String?) -> Int {
      guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
        let parsed = Int(raw), parsed >= 1
      else { return 1 }
      return min(parsed, maxColspan)
    }

    private static func parseRowspan(_ value: String?) -> RowspanState? {
      guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
        let parsed = Int(raw)
      else { return nil }
      if parsed == 0 {
        return .untilGroupEnd
      }
      guard parsed > 1 else { return nil }
      return .remaining(min(parsed, maxRowspan) - 1)
    }

    private static func parseAlignment(_ attributes: [String: String]) -> ColumnAlignment {
      if let align = attributes["align"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
      {
        switch align {
        case "left": return .left
        case "center": return .center
        case "right": return .right
        default: break
        }
      }

      if let style = attributes["style"] {
        for declaration in style.split(separator: ";") {
          guard let colon = declaration.firstIndex(of: ":") else { continue }
          let property = declaration[..<colon]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
          guard property == "text-align" else { continue }
          var value = declaration[declaration.index(after: colon)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
          if let importantRange = value.range(of: "!important") {
            value = value[..<importantRange.lowerBound]
              .trimmingCharacters(in: .whitespacesAndNewlines)
          }
          switch value {
          case "left": return .left
          case "center": return .center
          case "right": return .right
          default: break
          }
        }
      }

      return .none
    }

    private static func containsVisibleProse(_ text: String) -> Bool {
      text.unicodeScalars.contains { scalar in
        if CharacterSet.whitespacesAndNewlines.contains(scalar) {
          return false
        }
        // Ignore zero-width space and BOM wrappers that browsers occasionally emit.
        return scalar.value != 0x200B && scalar.value != 0xFEFF
      }
    }

    private static func tokenize(_ html: String) -> [Token] {
      var tokens: [Token] = []
      var index = html.startIndex
      var textStart = index

      func flushText(upTo end: String.Index) {
        guard textStart < end else { return }
        tokens.append(.text(String(html[textStart..<end])))
        textStart = end
      }

      while index < html.endIndex {
        guard html[index] == "<" else {
          index = html.index(after: index)
          continue
        }

        let afterOpen = html.index(after: index)
        guard afterOpen < html.endIndex else {
          index = afterOpen
          break
        }

        // HTML comment: <!-- ... -->
        if html[afterOpen...].hasPrefix("!--") {
          flushText(upTo: index)
          let searchStart = html.index(afterOpen, offsetBy: 3)
          if let commentEnd = html[searchStart...].range(of: "-->") {
            index = commentEnd.upperBound
          } else {
            index = html.endIndex
          }
          textStart = index
          continue
        }

        // Declarations or processing instructions: <!DOCTYPE ...>, <?xml ...?>
        let firstChar = html[afterOpen]
        if firstChar == "!" || firstChar == "?" {
          flushText(upTo: index)
          if let closeBracket = html[afterOpen...].firstIndex(of: ">") {
            index = html.index(after: closeBracket)
          } else {
            index = html.endIndex
          }
          textStart = index
          continue
        }

        // Closing tag: </name>
        if firstChar == "/" {
          let nameStart = html.index(after: afterOpen)
          if nameStart < html.endIndex && isASCIIAlpha(html[nameStart]) {
            flushText(upTo: index)
            var cursor = nameStart
            while cursor < html.endIndex && isTagNameChar(html[cursor]) {
              cursor = html.index(after: cursor)
            }
            let tagName = html[nameStart..<cursor].lowercased()
            if let closeBracket = html[cursor...].firstIndex(of: ">") {
              index = html.index(after: closeBracket)
            } else {
              index = html.endIndex
            }
            tokens.append(.closeTag(name: tagName))
            textStart = index
            continue
          }
          index = afterOpen
          continue
        }

        // Opening tag: <name ...>
        guard isASCIIAlpha(firstChar) else {
          // Literal '<' in text (e.g. "1 < 2").
          index = afterOpen
          continue
        }

        flushText(upTo: index)
        var cursor = afterOpen
        while cursor < html.endIndex && isTagNameChar(html[cursor]) {
          cursor = html.index(after: cursor)
        }
        let tagName = html[afterOpen..<cursor].lowercased()

        var attributes: [String: String] = [:]
        var selfClosing = false

        while cursor < html.endIndex {
          while cursor < html.endIndex && html[cursor].isWhitespace {
            cursor = html.index(after: cursor)
          }
          guard cursor < html.endIndex else { break }

          if html[cursor] == ">" {
            cursor = html.index(after: cursor)
            break
          }
          if html[cursor] == "/" {
            let next = html.index(after: cursor)
            if next < html.endIndex && html[next] == ">" {
              selfClosing = true
              cursor = html.index(after: next)
              break
            }
            cursor = next
            continue
          }

          let attrNameStart = cursor
          while cursor < html.endIndex
            && !html[cursor].isWhitespace
            && html[cursor] != "="
            && html[cursor] != ">"
            && html[cursor] != "/"
          {
            cursor = html.index(after: cursor)
          }
          let attrName = html[attrNameStart..<cursor].lowercased()

          while cursor < html.endIndex && html[cursor].isWhitespace {
            cursor = html.index(after: cursor)
          }

          var attrValue = ""
          if cursor < html.endIndex && html[cursor] == "=" {
            cursor = html.index(after: cursor)
            while cursor < html.endIndex && html[cursor].isWhitespace {
              cursor = html.index(after: cursor)
            }
            if cursor < html.endIndex && (html[cursor] == "\"" || html[cursor] == "'") {
              let quote = html[cursor]
              cursor = html.index(after: cursor)
              let valueStart = cursor
              while cursor < html.endIndex && html[cursor] != quote {
                cursor = html.index(after: cursor)
              }
              attrValue = decodeEntities(String(html[valueStart..<cursor]))
              if cursor < html.endIndex && html[cursor] == quote {
                cursor = html.index(after: cursor)
              }
            } else {
              let valueStart = cursor
              while cursor < html.endIndex
                && !html[cursor].isWhitespace
                && html[cursor] != ">"
              {
                cursor = html.index(after: cursor)
              }
              attrValue = decodeEntities(String(html[valueStart..<cursor]))
            }
          }

          if !attrName.isEmpty {
            attributes[attrName] = attrValue
          }
        }

        let isSelfClosing = selfClosing || voidTags.contains(tagName)
        tokens.append(.openTag(name: tagName, attributes: attributes, selfClosing: isSelfClosing))
        index = cursor
        textStart = index

        // Raw-text elements (<style>, <script>) skip content up to their matching close tag
        // so CSS selectors like `td > p` or JS `<` operators cannot confuse tag parsing.
        if !isSelfClosing && rawTextTags.contains(tagName) {
          let closeNeedle = "</\(tagName)"
          if let closeRange = html[index...].range(of: closeNeedle, options: .caseInsensitive) {
            if let closeEnd = html[closeRange.upperBound...].firstIndex(of: ">") {
              index = html.index(after: closeEnd)
            } else {
              index = html.endIndex
            }
            tokens.append(.closeTag(name: tagName))
          } else {
            index = html.endIndex
          }
          textStart = index
        }
      }

      flushText(upTo: html.endIndex)
      return tokens
    }

    private static func decodeEntities(_ text: String) -> String {
      HTMLNamedEntities.decode(text, convertNBSPToSpace: true)
    }

    private static func isASCIIAlpha(_ ch: Character) -> Bool {
      guard ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value else {
        return false
      }
      return (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
    }

    private static func isTagNameChar(_ ch: Character) -> Bool {
      guard ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value else {
        return false
      }
      return (v >= 0x41 && v <= 0x5A)
        || (v >= 0x61 && v <= 0x7A)
        || (v >= 0x30 && v <= 0x39)
        || v == 0x2D  // -
        || v == 0x3A  // :
    }
  }
}
