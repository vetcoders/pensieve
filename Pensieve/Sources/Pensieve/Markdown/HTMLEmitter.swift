import Foundation
import Markdown

/// Walks a swift-markdown AST and emits HTML.
///
/// Implemented as a MarkupVisitor<String>. swift-markdown does not ship an
/// HTML renderer — Apple's documented pattern is a visitor that concatenates
/// strings while walking. We anchor block-level nodes with `data-vc-block="<index>"`
/// so the editor can drive synced scrolling by paragraph index.
struct HTMLEmitter: MarkupVisitor {
  typealias Result = String

  /// Monotonic counter assigned to top-level block elements while emitting.
  /// MarkdownRenderer reads it back via the returned `paragraphCount` to
  /// build editor↔preview anchor maps.
  var nextBlockIndex: Int = 0
  private var rendersWikilinks = true

  /// The markdown the visited document was parsed from — the SAME string handed
  /// to `Document(parsing:)`, or the source locations below will not line up.
  ///
  /// Needed because cmark resolves backslash escapes before it builds the AST:
  /// `\[~] wip` and `[~] wip` yield an identical `Text.string`, so only the
  /// source can say whether the author escaped the marker.
  private let source: String
  private var sourceIndex: SourceIndex?

  private let exportLinks: HTMLExportLinks?

  /// One emitted task checkbox.
  struct TaskMarker {
    /// Where the list item starts in `source` (cmark 1-based line and UTF-8
    /// column).
    let start: SourceLocation?
    /// The checkbox's accessible name: the item's own text. The page sends it
    /// back with a click, so a page rendered from older text cannot name a
    /// different task by its number alone.
    let label: String
  }

  /// Every emitted task checkbox, in emission order. The checkbox carries its
  /// position in this array as `data-vc-task`, so a click in the preview names
  /// one item of the source without the page knowing any markdown.
  private(set) var taskMarkers: [TaskMarker] = []

  /// The name a task with no text of its own is announced by.
  static let unnamedTaskLabel = "Task"

  /// `text` is the paragraph the item opens with, already free of its marker.
  /// The checkbox is a sibling of that paragraph, not its label, so without a
  /// name of its own a screen reader announces only "checkbox".
  private mutating func nextTaskAttr(_ listItem: ListItem, text: Paragraph?) -> String {
    let words = (text.map(Self.spokenText) ?? "").split(whereSeparator: \.isWhitespace)
    let label = words.isEmpty ? Self.unnamedTaskLabel : words.joined(separator: " ")
    taskMarkers.append(TaskMarker(start: listItem.range?.lowerBound, label: label))
    let name = Self.escapeAttribute(label)
    return " aria-label=\"\(name)\" data-vc-task=\"\(taskMarkers.count - 1)\""
  }

  /// The words of an inline run as they would be read out: text, code and image
  /// descriptions, without the tags of any raw HTML written between them.
  private static func spokenText(_ markup: any Markup) -> String {
    switch markup {
    case let text as Text: return text.string
    case let code as InlineCode: return code.code
    case is InlineHTML: return ""
    case is SoftBreak, is LineBreak: return " "
    default: return markup.children.map(spokenText).joined()
    }
  }

  init(source: String, exportLinks: HTMLExportLinks? = nil) {
    self.exportLinks = exportLinks
    self.source = source
  }

  mutating func defaultVisit(_ markup: any Markup) -> String {
    markup.children.map { visit($0) }.joined()
  }

  // MARK: - Block

  mutating func visitDocument(_ document: Document) -> String {
    document.children.map { visit($0) }.joined(separator: "\n")
  }

  mutating func visitHeading(_ heading: Heading) -> String {
    let inner = heading.children.map { visit($0) }.joined()
    let level = max(1, min(6, heading.level))
    return wrappedBlock("h\(level)", inner: inner)
  }

  mutating func visitParagraph(_ paragraph: Paragraph) -> String {
    if let displayMath = MarkdownMath.renderDisplayParagraph(paragraph.plainText) {
      return wrappedBlock("div", inner: displayMath)
    }
    let inner = paragraph.children.map { visit($0) }.joined()
    return wrappedBlock("p", inner: inner)
  }

  mutating func visitBlockQuote(_ blockQuote: BlockQuote) -> String {
    let inner = blockQuote.children.map { visit($0) }.joined(separator: "\n")
    return wrappedBlock("blockquote", inner: inner)
  }

  mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> String {
    let language = (codeBlock.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let escaped = Self.escapeText(codeBlock.code)
    if language.caseInsensitiveCompare("mermaid") == .orderedSame {
      let anchor = nextAnchorAttr()
      return "<div class=\"mermaid\"\(anchor) data-vc-mermaid=\"true\">\(escaped)</div>"
    }
    let classAttr = language.isEmpty ? "" : " class=\"language-\(Self.escapeAttribute(language))\""
    let anchor = nextAnchorAttr()
    return "<pre\(anchor)><code\(classAttr)>\(escaped)</code></pre>"
  }

  mutating func visitHTMLBlock(_ html: HTMLBlock) -> String {
    // Preserve raw HTML; this matches CommonMark spec and how preview was
    // expected to behave for embedded snippets.
    let anchor = nextAnchorAttr()
    return "<div\(anchor)>\(exportLinks?.rawHTML(html.rawHTML) ?? html.rawHTML)</div>"
  }

  mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) -> String {
    let anchor = nextAnchorAttr()
    return "<hr\(anchor) />"
  }

  mutating func visitUnorderedList(_ list: UnorderedList) -> String {
    let items = list.children.map { visit($0) }.joined()
    return wrappedBlock("ul", inner: items)
  }

  mutating func visitOrderedList(_ list: OrderedList) -> String {
    let items = list.children.map { visit($0) }.joined()
    let start = list.startIndex
    let startAttr = start == 1 ? "" : " start=\"\(start)\""
    let anchor = nextAnchorAttr()
    return "<ol\(anchor)\(startAttr)>\(items)</ol>"
  }

  mutating func visitListItem(_ listItem: ListItem) -> String {
    // List items inherit the parent list's block anchor; do not consume one.
    if let checkbox = listItem.checkbox {
      // Numbered BEFORE the children are visited: a nested task must get a
      // higher number than its parent, matching document order in the page.
      let task = nextTaskAttr(listItem, text: listItem.child(at: 0) as? Paragraph)
      let inner = listItem.children.map { visit($0) }.joined()
      let checked = checkbox == .checked ? " checked" : ""
      return
        "<li class=\"task-list-item\"><input type=\"checkbox\" class=\"task-list-item-checkbox\"\(task)\(checked) />\(inner)</li>"
    }
    if let children = strippingInProgressMarker(listItem) {
      let task = nextTaskAttr(listItem, text: children.first as? Paragraph)
      let inner = children.map { visit($0) }.joined()
      return
        "<li class=\"task-list-item\"><input type=\"checkbox\" class=\"task-list-item-checkbox\"\(task) data-vc-task-state=\"in-progress\" aria-checked=\"mixed\" />\(inner)</li>"
    }
    let inner = listItem.children.map { visit($0) }.joined()
    return "<li>\(inner)</li>"
  }

  mutating func visitTable(_ table: Table) -> String {
    let alignments = table.columnAlignments
    let head = tableRow(table.head, tag: "th", alignments: alignments)
    let rows = table.body.children.map { tableRow($0, tag: "td", alignments: alignments) }.joined()
    let html = "<table><thead>\(head)</thead><tbody>\(rows)</tbody></table>"
    return "<div class=\"vc-table-scroll\"\(nextAnchorAttr())>\(html)</div>"
  }

  private mutating func tableRow(
    _ row: any Markup, tag: String, alignments: [Table.ColumnAlignment?]
  ) -> String {
    let cells = row.children.enumerated().compactMap { index, cell -> String? in
      let tableCell = cell as? Table.Cell
      let colspan = tableCell?.colspan ?? 1
      let rowspan = tableCell?.rowspan ?? 1
      guard colspan > 0, rowspan > 0 else { return nil }

      var spanAttributes = ""
      if colspan > 1 {
        spanAttributes += " colspan=\"\(colspan)\""
      }
      if rowspan > 1 {
        spanAttributes += " rowspan=\"\(rowspan)\""
      }

      let alignmentAttribute: String
      switch alignments.indices.contains(index) ? alignments[index] : nil {
      case .left: alignmentAttribute = " style=\"text-align:left\""
      case .center: alignmentAttribute = " style=\"text-align:center\""
      case .right: alignmentAttribute = " style=\"text-align:right\""
      case nil: alignmentAttribute = ""
      }
      let value = tableCell?.plainText ?? ""
      let wrapping: String
      if value.split(whereSeparator: \.isWhitespace).contains(where: { $0.count > 40 }) {
        wrapping = " class=\"vc-long-token\""
      } else if value.count <= 12, value.contains("-"), !value.contains(where: \.isWhitespace) {
        wrapping = " class=\"vc-short-label\""
      } else {
        wrapping = ""
      }
      return "<\(tag)\(spanAttributes)\(alignmentAttribute)\(wrapping)>\(visit(cell))</\(tag)>"
    }.joined()
    return "<tr>\(cells)</tr>"
  }

  // MARK: - Inline

  mutating func visitText(_ text: Text) -> String {
    MarkdownMath.renderText(text.string, wikilinks: rendersWikilinks)
  }

  mutating func visitSoftBreak(_ softBreak: SoftBreak) -> String {
    "\n"
  }

  mutating func visitLineBreak(_ lineBreak: LineBreak) -> String {
    "<br />"
  }

  mutating func visitEmphasis(_ emphasis: Emphasis) -> String {
    "<em>\(emphasis.children.map { visit($0) }.joined())</em>"
  }

  mutating func visitStrong(_ strong: Strong) -> String {
    "<strong>\(strong.children.map { visit($0) }.joined())</strong>"
  }

  mutating func visitStrikethrough(_ strikethrough: Strikethrough) -> String {
    "<del>\(strikethrough.children.map { visit($0) }.joined())</del>"
  }

  mutating func visitInlineCode(_ inlineCode: InlineCode) -> String {
    "<code>\(Self.escapeText(inlineCode.code))</code>"
  }

  mutating func visitInlineHTML(_ inlineHTML: InlineHTML) -> String {
    exportLinks?.rawHTML(inlineHTML.rawHTML) ?? inlineHTML.rawHTML
  }

  mutating func visitLink(_ link: Link) -> String {
    let previousRendersWikilinks = rendersWikilinks
    rendersWikilinks = false
    let inner = link.children.map { visit($0) }.joined()
    rendersWikilinks = previousRendersWikilinks
    let href = link.destination.map { Self.escapeAttribute(exportLinks?.reference($0) ?? $0) } ?? ""
    let title = link.title.map { " title=\"\(Self.escapeAttribute($0))\"" } ?? ""
    return "<a href=\"\(href)\"\(title)>\(inner)</a>"
  }

  mutating func visitImage(_ image: Image) -> String {
    let alt = image.plainText
    let src = image.source.map(Self.escapeAttribute) ?? ""
    let title = image.title.map { " title=\"\(Self.escapeAttribute($0))\"" } ?? ""
    return "<img src=\"\(src)\" alt=\"\(Self.escapeAttribute(alt))\"\(title) />"
  }

  // MARK: - Helpers

  /// The third task-checkbox state: `- [~] …` meaning "in progress".
  ///
  /// GFM — and therefore cmark inside swift-markdown — only knows `[ ]` and
  /// `[x]`, so `listItem.checkbox` is `nil` here and the marker survives as
  /// literal text at the head of the item's first paragraph. Promoting it in the
  /// emitter keeps the parser untouched (it is a vendored dependency) while the
  /// preview still receives a real task-list item.
  private static let inProgressMarker = "[~]"

  /// The marker as the SOURCE must spell it — all three bytes, literally.
  private static let inProgressMarkerBytes = Array(inProgressMarker.utf8)

  /// Returns the item's children with a leading `[~]` marker stripped, or `nil`
  /// when the item is not an in-progress task.
  ///
  /// Mirrors GFM's own rule for `[ ]`/`[x]`: the marker counts only when it
  /// opens the item's first paragraph, is not backslash-escaped, and is followed
  /// by whitespace (or is that paragraph's entire text). `- [~]wip` and
  /// `- \[~] wip` are therefore prose, exactly as `- [x]wip` and `- \[x] done`
  /// are. When stripping empties the paragraph it is dropped, so `- [~]` emits
  /// the same bare `<li>` shape as `- [ ]`.
  private mutating func strippingInProgressMarker(_ listItem: ListItem) -> [any Markup]? {
    var children = Array(listItem.children)
    guard let paragraph = children.first as? Paragraph else { return nil }
    var inlines = Array(paragraph.inlineChildren)
    guard var text = inlines.first as? Text, text.string.hasPrefix(Self.inProgressMarker)
    else { return nil }
    // cmark resolves escapes AND character references while building the Text
    // node, so a marker the author never wrote is indistinguishable from a real
    // one in the AST — ask the source.
    guard sourceOpensWithLiteralMarker(text) else { return nil }
    let remainder = text.string.dropFirst(Self.inProgressMarker.count)
    guard remainder.first.map(\.isWhitespace) ?? true else { return nil }

    text.string = String(remainder.drop(while: \.isWhitespace))
    if text.string.isEmpty {
      inlines.removeFirst()
    } else {
      inlines[0] = text
    }
    if inlines.isEmpty {
      children.removeFirst()
    } else {
      children[0] = Paragraph(inlines)
    }
    return children
  }

  /// True when the inline really begins with the whole `[~]` its AST text claims.
  ///
  /// Deliberately a POSITIVE test rather than "is the first byte a backslash?".
  /// A backslash is not the only route to a marker the author never typed: cmark
  /// decodes character references during inline parsing, so `&#91;~] wip`
  /// reaches the AST as a pristine `[~] wip` whose first source byte is `&`.
  /// Enumerating the ways to spell a character is a losing game — requiring the
  /// literal bytes covers every one of them at once.
  ///
  /// And it has to be ALL THREE bytes. Checking only the opening `[` left the
  /// other two free to be spelled any way at all: `- [&#126;] wip` and
  /// `- [~&#93; wip` open with a real bracket, cmark decodes the reference, and a
  /// leading `Text` reading `[~] wip` arrives with the one byte this asked about
  /// in perfect order. The marker is a three-character token, so the source is
  /// asked for the three-character token.
  ///
  /// Without resolvable source bytes (source positions disabled, or a `source`
  /// that does not match the parsed string) the answer is "allow", which is the
  /// behaviour that predates this check.
  private mutating func sourceOpensWithLiteralMarker(_ inline: some InlineMarkup) -> Bool {
    guard let start = inline.range?.lowerBound else { return true }
    if sourceIndex == nil { sourceIndex = SourceIndex(source) }
    guard let index = sourceIndex,
      let written = index.bytes(at: start, count: Self.inProgressMarkerBytes.count)
    else { return true }
    return written.elementsEqual(Self.inProgressMarkerBytes)
  }

  /// `source` as UTF-8 bytes plus each line's start offset, so a cmark
  /// `SourceLocation` (1-based line, 1-based column) resolves to a byte in O(1).
  /// Built at most once per emitted document, and only when a candidate marker
  /// actually asks — a document with no `[~]` never pays for it.
  ///
  /// `TaskListToggle` resolves a clicked task through the same index, so the
  /// edit and the render agree on where a line starts.
  struct SourceIndex {
    private let bytes: [UInt8]
    private let lineStarts: [Int]

    init(_ source: String) {
      let bytes = Array(source.utf8)
      var lineStarts = [0]
      for (offset, byte) in bytes.enumerated() {
        // cmark ends a line on LF, on CRLF, AND on a lone CR — and its
        // `SourceLocation.line` counts all three. Counting only LF left a
        // CR-only document knowing exactly one line, so every lookup past the
        // first ran off the end of `lineStarts`, answered nil, and the caller
        // fell back to "allow" — promoting markers the author had escaped.
        // Nothing normalizes lone CR on the render path, so the index is where
        // this has to be right.
        //
        // The CR half of a CRLF must NOT open a line of its own: that would
        // shift every later offset one byte early and break the documents that
        // already worked.
        if byte == UInt8(ascii: "\n") {
          lineStarts.append(offset + 1)
        } else if byte == UInt8(ascii: "\r"),
          offset + 1 == bytes.count || bytes[offset + 1] != UInt8(ascii: "\n")
        {
          lineStarts.append(offset + 1)
        }
      }
      self.bytes = bytes
      self.lineStarts = lineStarts
    }

    /// The byte offset of `location`, or nil when it names no line of the source.
    func offset(of location: SourceLocation) -> Int? {
      guard location.line >= 1, location.line <= lineStarts.count, location.column >= 1
      else { return nil }
      return lineStarts[location.line - 1] + location.column - 1
    }

    /// The `count` source bytes starting at `location`, or nil when the location
    /// does not resolve or the source ends before that many bytes are available.
    func bytes(at location: SourceLocation, count: Int) -> ArraySlice<UInt8>? {
      guard let offset = offset(of: location), offset + count <= bytes.count else { return nil }
      return bytes[offset..<(offset + count)]
    }
  }

  private mutating func wrappedBlock(_ tag: String, inner: String) -> String {
    let anchor = nextAnchorAttr()
    return "<\(tag)\(anchor)>\(inner)</\(tag)>"
  }

  private mutating func nextAnchorAttr() -> String {
    let index = nextBlockIndex
    nextBlockIndex += 1
    return " data-vc-block=\"\(index)\""
  }

  static func escapeText(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    for ch in s {
      switch ch {
      case "&": out.append("&amp;")
      case "<": out.append("&lt;")
      case ">": out.append("&gt;")
      default: out.append(ch)
      }
    }
    return out
  }

  static func escapeAttribute(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    for ch in s {
      switch ch {
      case "&": out.append("&amp;")
      case "<": out.append("&lt;")
      case ">": out.append("&gt;")
      case "\"": out.append("&quot;")
      case "'": out.append("&#39;")
      default: out.append(ch)
      }
    }
    return out
  }
}
