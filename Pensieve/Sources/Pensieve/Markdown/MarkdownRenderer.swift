import Foundation
import Markdown

/// Orchestrates markdown→HTML conversion with a single-slot cache.
///
/// MVP keeps caching trivial: the most recent (sourceHash, fontSize, theme)
/// triple wins. The preview only cares about the latest text, so a 1-entry
/// LRU avoids re-parsing identical input when SwiftUI re-renders the view.
final class MarkdownRenderer {
  struct Output {
    let body: String
    let paragraphCount: Int
  }

  private struct CacheKey: Equatable {
    let sourceHash: Int
    let length: Int
  }

  let exportLinks: HTMLExportLinks?

  init(exportLinks: HTMLExportLinks? = nil) {
    self.exportLinks = exportLinks
  }

  private var cacheKey: CacheKey?
  private var cachedOutput: Output?

  func render(_ markdown: String) -> Output {
    let key = CacheKey(sourceHash: markdown.hashValue, length: markdown.count)
    if let cached = cachedOutput, cacheKey == key {
      return cached
    }
    // ONE string feeds both the parser and the emitter: the emitter resolves
    // cmark source locations against it (escaped-marker disambiguation), so a
    // frontmatter-stripped parse must not be paired with the unstripped source.
    let source = Self.strippingLeadingFrontmatter(markdown)
    let preview = Self.parseForPreview(source)
    var emitter = HTMLEmitter(source: preview.source, exportLinks: exportLinks)
    let body = emitter.visit(preview.document)
    let output = Output(body: body, paragraphCount: emitter.nextBlockIndex)
    cacheKey = key
    cachedOutput = output
    return output
  }

  /// The text the preview is drawn from, which is not always the text it was
  /// given. Anything that has to agree with the page about what a line IS (a
  /// task, a paragraph, a table row) must read this parse, not its own.
  struct PreviewParse {
    let source: String
    let document: Document
    /// UTF-8 offsets, in `source`, of the line breaks added to the given text.
    let insertedBreaks: [Int]
  }

  /// GFM pads an ordinary paragraph immediately following a table into column one.
  /// For top-level multicolumn tables, unpiped prose starts a new preview block.
  /// Use parser ranges so fenced examples and nested containers are left alone.
  static func parseForPreview(_ source: String) -> PreviewParse {
    let document = Document(parsing: source)
    let unchanged = PreviewParse(source: source, document: document, insertedBreaks: [])
    let tables = document.children.compactMap { $0 as? Table }.filter { $0.head.childCount > 1 }
    guard !tables.isEmpty else { return unchanged }
    // cmark counts only CR, LF and CRLF as line endings. Keep slices of the
    // original so an adjustment cannot alter code or other Unicode content.
    let lines = source.split(omittingEmptySubsequences: false) {
      $0 == "\n" || $0 == "\r" || $0 == "\r\n"
    }
    var breaks: [String.Index] = []
    for table in tables {
      for row in table.body.children {
        guard let line = row.range?.lowerBound.line, lines.indices.contains(line - 1) else {
          continue
        }
        let content = lines[line - 1]
        if !content.contains("|") {
          breaks.append(content.startIndex)
          break
        }
      }
    }
    guard !breaks.isEmpty else { return unchanged }
    var separated = ""
    var inserted: [Int] = []
    var start = source.startIndex
    for boundary in breaks {
      separated += source[start..<boundary]
      inserted.append(separated.utf8.count)
      // An LF after a lone CR would only complete one CRLF line ending; the
      // blank line that ends the table needs a second ending of its own.
      separated += separated.last == "\r" ? "\r" : "\n"
      start = boundary
    }
    separated += source[start...]
    return PreviewParse(
      source: separated, document: Document(parsing: separated), insertedBreaks: inserted)
  }

  /// Hides a leading YAML frontmatter block from the rendered preview, matching
  /// the Jekyll / Hugo / Obsidian convention (and gray-matter): a fence that is
  /// the document's VERY FIRST line and has a matching `---` or `...` close.
  ///
  /// Only the leading block counts. A `---` anywhere else is a genuine thematic
  /// break (or a setext heading underline) and is left untouched — that mid-doc
  /// case is correct CommonMark, not metadata. If the opening `---` has no
  /// closing fence it is not frontmatter either, so the text is returned as-is.
  static func strippingLeadingFrontmatter(_ markdown: String) -> String {
    var text = Substring(markdown)
    if text.first == "\u{FEFF}" {  // tolerate a leading BOM
      text = text.dropFirst()
    }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    guard let first = lines.first,
      first.trimmingCharacters(in: .whitespaces) == "---"
    else {
      return markdown
    }
    for index in 1..<lines.count {
      let fence = lines[index].trimmingCharacters(in: .whitespaces)
      guard fence == "---" || fence == "..." else { continue }
      // Everything after the closing fence is the real document body; drop the
      // blank line(s) the fence usually leaves so rendering starts cleanly.
      let remainder = lines[(index + 1)...].joined(separator: "\n")
      return String(remainder.drop(while: { $0 == "\n" }))
    }
    return markdown  // open fence with no close → not frontmatter
  }
}
