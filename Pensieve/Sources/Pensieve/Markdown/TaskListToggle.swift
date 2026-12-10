import Foundation
import Markdown

/// Flips one task marker (`[ ]`, `[x]`, `[~]`) in markdown source.
///
/// The preview names a task by its `data-vc-task` number. This type resolves
/// that number with the SAME parse and the same emitter that produced the
/// page, so the two can never disagree about which list item is "task 3".
enum TaskListToggle {
  enum State: String, Sendable {
    case open, done, inProgress

    /// One click finishes an open or in-progress task and reopens a done one.
    var toggled: State { self == .done ? .open : .done }

    fileprivate init?(marker: UInt8) {
      switch marker {
      case UInt8(ascii: " "): self = .open
      case UInt8(ascii: "x"), UInt8(ascii: "X"): self = .done
      case UInt8(ascii: "~"): self = .inProgress
      default: return nil
      }
    }

    fileprivate var marker: UInt8 {
      switch self {
      case .open: return UInt8(ascii: " ")
      case .done: return UInt8(ascii: "x")
      case .inProgress: return UInt8(ascii: "~")
      }
    }
  }

  /// The markdown with task `index` toggled, or nil when the request no longer
  /// describes this text: no such task, or the task is not in the state the
  /// page showed when it was clicked (the preview renders a moment behind the
  /// editor, so a click can arrive for text that has already moved on).
  static func toggling(task index: Int, shownAs shown: State, in markdown: String) -> String? {
    let parsed = MarkdownRenderer.strippingLeadingFrontmatter(markdown)
    let all = Array(markdown.utf8)
    var bytes = Array(parsed.utf8)
    // The preview renders the text after the frontmatter; the edit lands in the
    // whole document, so the hidden head is carried over untouched.
    guard all.count >= bytes.count, all.suffix(bytes.count).elementsEqual(bytes) else { return nil }
    let head = all.prefix(all.count - bytes.count)

    var emitter = HTMLEmitter(source: parsed)
    _ = emitter.visit(Document(parsing: parsed))
    guard emitter.taskMarkers.indices.contains(index), let start = emitter.taskMarkers[index]
    else { return nil }

    var cursor = 0
    for _ in 1..<max(start.line, 1) {
      guard let newline = bytes[cursor...].firstIndex(of: UInt8(ascii: "\n")) else { return nil }
      cursor = newline + 1
    }
    cursor += start.column - 1
    // Only the list marker and its padding may stand between the item's start
    // and the bracket; anything else means this is not the line we rendered.
    let listMarker = Set("-*+0123456789.) \t".utf8)
    while cursor < bytes.count, bytes[cursor] != UInt8(ascii: "[") {
      guard listMarker.contains(bytes[cursor]) else { return nil }
      cursor += 1
    }
    guard cursor + 2 < bytes.count, bytes[cursor + 2] == UInt8(ascii: "]"),
      let current = State(marker: bytes[cursor + 1]), current == shown
    else { return nil }
    bytes[cursor + 1] = current.toggled.marker
    return String(decoding: head + bytes, as: UTF8.self)
  }
}
