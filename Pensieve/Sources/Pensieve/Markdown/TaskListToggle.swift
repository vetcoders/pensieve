import Foundation
import Markdown

/// Flips one task marker (`[ ]`, `[x]`, `[~]`) in markdown source.
///
/// The preview names a task by its `data-vc-task` number and the text beside
/// it. This type resolves both with the SAME parse (`parseForPreview`) and the
/// same emitter that produced the page, so the two can never disagree about
/// which list item is "task 3" in one and the same text.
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

  /// What the page reports for one click: the checkbox's `data-vc-task` number,
  /// the state it was showing, its accessible name, and the buffer the page was
  /// rendered from (nil when the page does not say).
  struct Click: Equatable, Sendable {
    let index: Int
    let shown: State
    let label: String
    var document: UUID? = nil
  }

  /// The markdown with the clicked task toggled, or nil when the click no
  /// longer describes this text.
  ///
  /// The page can be older than the text: the preview renders a moment behind
  /// the editor, and with auto-reload off it stays behind for as long as the
  /// author likes. A number alone is therefore not an identity. Insert a task
  /// above the clicked one and its number names the new task; delete the task
  /// above and it names the next one down. So the click also carries the text
  /// the checkbox was drawn beside:
  ///
  /// - the task at that number still has that text: it must also still be in
  ///   the state the page showed, or the click is stale and changes nothing;
  /// - it does not: the task has moved or is gone. It is followed only when
  ///   exactly one task with that text is still in the shown state.
  static func toggling(_ click: Click, in markdown: String) -> String? {
    let parsed = MarkdownRenderer.strippingLeadingFrontmatter(markdown)
    let all = Array(markdown.utf8)
    var bytes = Array(parsed.utf8)
    // The preview renders the text after the frontmatter; the edit lands in the
    // whole document, so the hidden head is carried over untouched.
    guard all.count >= bytes.count, all.suffix(bytes.count).elementsEqual(bytes) else { return nil }
    let head = all.prefix(all.count - bytes.count)

    // The page is not always drawn from the text as written: the preview splits
    // a table from prose that follows it directly, and what comes after can be
    // a task in one reading and plain text in the other. Tasks are found in the
    // reading the page was drawn from, then carried back to the text as written.
    let preview = MarkdownRenderer.parseForPreview(parsed)
    let drawn = Array(preview.source.utf8)
    var emitter = HTMLEmitter(source: preview.source)
    _ = emitter.visit(preview.document)
    let tasks = emitter.taskMarkers
    // cmark numbers lines across LF, CRLF and a lone CR alike; the emitter's
    // index is the one place that already counts them the same way.
    let lines = HTMLEmitter.SourceIndex(preview.source)

    let target: Marker
    if tasks.indices.contains(click.index), tasks[click.index].label == click.label {
      guard let marker = Marker(of: tasks[click.index], in: drawn, lines: lines),
        marker.state == click.shown
      else { return nil }
      target = marker
    } else {
      var moved: [Marker] = []
      for task in tasks where task.label == click.label {
        if let marker = Marker(of: task, in: drawn, lines: lines), marker.state == click.shown {
          moved.append(marker)
        }
      }
      guard moved.count == 1 else { return nil }
      target = moved[0]
    }
    let written = target.offset - preview.insertedBreaks.filter { $0 < target.offset }.count
    guard bytes.indices.contains(written), bytes[written] == drawn[target.offset] else {
      return nil
    }
    bytes[written] = target.state.toggled.marker
    return String(decoding: head + bytes, as: UTF8.self)
  }

  /// The one byte between a task's brackets, and the state it spells.
  private struct Marker {
    let offset: Int
    let state: State

    init?(of task: HTMLEmitter.TaskMarker, in bytes: [UInt8], lines: HTMLEmitter.SourceIndex) {
      guard let start = task.start, var cursor = lines.offset(of: start) else { return nil }
      // Only the list marker and its padding may stand between the item's start
      // and the bracket; anything else means this is not the line we rendered.
      while cursor < bytes.count, bytes[cursor] != UInt8(ascii: "[") {
        guard Self.listMarker.contains(bytes[cursor]) else { return nil }
        cursor += 1
      }
      guard cursor + 2 < bytes.count, bytes[cursor + 2] == UInt8(ascii: "]"),
        let state = State(marker: bytes[cursor + 1])
      else { return nil }
      self.offset = cursor + 1
      self.state = state
    }

    private static let listMarker = Set("-*+0123456789.) \t".utf8)
  }
}
