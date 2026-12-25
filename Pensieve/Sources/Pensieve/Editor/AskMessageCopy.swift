import AppKit
import Foundation

struct AskSelectedMessage: Equatable, Sendable {
  var id: String
  var roleLabel: String
  var text: String
}

enum AskCopyFormat: Equatable, Sendable {
  case markdown
  case plainText
}

enum AskMessageCopy {
  /// Called off the UI actor after capturing the selected canonical turns.
  /// Keep Markdown, Unicode, line breaks and conversation order verbatim.
  static func source(_ messages: [AskSelectedMessage]) -> String {
    messages.map { "\($0.roleLabel):\n\($0.text)" }.joined(separator: "\n\n")
  }

  /// Plain-text multi-message export with Markdown syntax stripped cleanly.
  static func plainSource(_ messages: [AskSelectedMessage]) -> String {
    messages.map { "\($0.roleLabel):\n\(plainText(from: $0.text))" }.joined(separator: "\n\n")
  }

  /// Strips Markdown formatting into clean, readable plain text while
  /// preserving Unicode, code bodies, lists, tables, and line breaks.
  static func plainText(from markdown: String) -> String {
    let document = AskMarkdownParser.parse(markdown)
    guard !document.blocks.isEmpty else { return markdown }
    return plainBlocks(document.blocks)
  }

  /// Formats a parsed table back into canonical GitHub-Flavored Markdown.
  static func markdownTable(header: [AskMarkdownText], rows: [[AskMarkdownText]]) -> String {
    let columns = max(header.count, rows.map(\.count).max() ?? 0)
    guard columns > 0 else { return "" }

    func formatRow(_ cells: [AskMarkdownText]) -> String {
      let padded = (0..<columns).map { index -> String in
        let raw = index < cells.count ? cells[index].source : ""
        return raw.replacingOccurrences(of: "|", with: "\\|")
      }
      return "| " + padded.joined(separator: " | ") + " |"
    }

    let separator = "| " + Array(repeating: "---", count: columns).joined(separator: " | ") + " |"
    var lines = [formatRow(header), separator]
    lines.append(contentsOf: rows.map(formatRow))
    return lines.joined(separator: "\n")
  }

  /// Formats selected messages or a full conversation into a standalone
  /// Markdown note ready to be saved as a `.md` file and opened in Pensieve.
  static func noteMarkdown(title: String?, messages: [AskSelectedMessage]) -> String {
    let heading = resolvedNoteTitle(title: title, messages: messages)
    guard !messages.isEmpty else { return "# \(heading)\n" }
    let sections = messages.map { message -> String in
      let role = message.roleLabel.isEmpty ? "Message" : message.roleLabel
      return "## \(role)\n\n\(message.text)"
    }
    return "# \(heading)\n\n" + sections.joined(separator: "\n\n") + "\n"
  }

  /// Sanitizes a thread title into a safe macOS `.md` filename.
  static func suggestedNoteFilename(title: String?, fallback: String = "Ask Note") -> String {
    let raw = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let base = raw.isEmpty ? fallback : raw
    let forbidden = CharacterSet(charactersIn: "/:\\\n\r\t\"*?<>|")
    let cleanedScalars = base.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }
      .joined()
    let collapsed = cleanedScalars.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let trimmed = String(collapsed.prefix(60)).trimmingCharacters(
      in: CharacterSet(charactersIn: ". "))
    let finalBase = trimmed.isEmpty ? fallback : trimmed
    return finalBase.lowercased().hasSuffix(".md") ? finalBase : "\(finalBase).md"
  }

  /// A slower export must not overwrite a newer clipboard action while it
  /// was assembling the source. Tests use an independently named pasteboard.
  @MainActor
  static func write(_ text: String, to pasteboard: NSPasteboard, expecting changeCount: Int) -> Bool
  {
    guard !text.isEmpty, pasteboard.changeCount == changeCount else { return false }
    pasteboard.clearContents()
    return pasteboard.setString(text, forType: .string)
  }

  /// Synchronous write for immediate user-initiated copy buttons (single
  /// message, code block, or table).
  @MainActor
  @discardableResult
  static func writeImmediate(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
    guard !text.isEmpty else { return false }
    pasteboard.clearContents()
    return pasteboard.setString(text, forType: .string)
  }

  // MARK: - Private plain-text helpers

  private static func resolvedNoteTitle(
    title: String?, messages: [AskSelectedMessage]
  ) -> String {
    let candidate = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !candidate.isEmpty { return candidate }
    if let firstUser = messages.first(where: {
      $0.roleLabel == "You" || $0.roleLabel == "Dictation"
    }
    ) {
      let compact = firstUser.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      if !compact.isEmpty {
        return compact.count > 64 ? String(compact.prefix(64)) + "…" : compact
      }
    }
    return "Ask Conversation"
  }

  private static func plainBlocks(_ blocks: [AskMarkdownBlock]) -> String {
    var sections: [String] = []
    var listBuffer: [String] = []

    func flushList() {
      guard !listBuffer.isEmpty else { return }
      sections.append(listBuffer.joined(separator: "\n"))
      listBuffer.removeAll(keepingCapacity: true)
    }

    for block in blocks {
      switch block {
      case .bullet(let indent, let text):
        let prefix = String(repeating: "  ", count: indent) + "• "
        listBuffer.append(prefix + plainInline(text))
      case .ordered(let indent, let number, let text):
        let prefix = String(repeating: "  ", count: indent) + "\(number). "
        listBuffer.append(prefix + plainInline(text))
      case .task(let indent, let done, let text):
        let prefix = String(repeating: "  ", count: indent) + (done ? "[x] " : "[ ] ")
        listBuffer.append(prefix + plainInline(text))
      case .paragraph(let text):
        flushList()
        sections.append(plainInline(text))
      case .heading(_, let text):
        flushList()
        sections.append(plainInline(text))
      case .blockquote(let fallback, let children):
        flushList()
        let rendered = children.isEmpty ? plainInline(fallback) : plainBlocks(children)
        sections.append(rendered)
      case .callout(let kind, let fallback, let children):
        flushList()
        let body = children.isEmpty ? plainInline(fallback) : plainBlocks(children)
        sections.append("\(kind.label): \(body)")
      case .code(_, let content):
        flushList()
        sections.append(content)
      case .table(let header, let rows, _):
        flushList()
        var tableLines: [String] = []
        if !header.isEmpty {
          tableLines.append(header.map(plainInline).joined(separator: "\t"))
        }
        for row in rows {
          tableLines.append(row.map(plainInline).joined(separator: "\t"))
        }
        sections.append(tableLines.joined(separator: "\n"))
      case .thematicBreak:
        flushList()
        sections.append("---")
      }
    }
    flushList()
    return sections.joined(separator: "\n\n")
  }

  private static func plainInline(_ text: AskMarkdownText) -> String {
    guard !text.inlines.isEmpty else { return text.source }
    return text.inlines.map { run in
      switch run {
      case .text(let value), .strong(let value), .emphasis(let value), .code(let value):
        return value
      case .link(let label, let url):
        return label == url ? label : "\(label) (\(url))"
      }
    }.joined()
  }
}
