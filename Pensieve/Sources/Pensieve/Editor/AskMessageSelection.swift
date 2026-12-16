import AppKit

/// Selection names turns, never rendered blocks or clipped previews. The
/// conversation remains the only owner of message text.
struct AskMessageSelection: Equatable, Sendable {
  private(set) var isActive = false
  private(set) var ids: Set<String> = []
  private var anchor: String?

  mutating func begin() { isActive = true }

  mutating func end() {
    isActive = false
    ids.removeAll()
    anchor = nil
  }

  mutating func toggle(_ id: String, in order: [String], extending: Bool = false) {
    guard isActive, let end = order.firstIndex(of: id) else { return }
    if extending, let anchor, let start = order.firstIndex(of: anchor) {
      ids.formUnion(order[min(start, end)...max(start, end)])
    } else {
      if !ids.insert(id).inserted { ids.remove(id) }
      anchor = id
    }
  }

  /// Enters selection mode with a single message chosen (for example from a
  /// right-click context menu).
  mutating func selectSingle(_ id: String, in order: [String]) {
    guard order.contains(id) else { return }
    isActive = true
    ids = [id]
    anchor = id
  }

  /// Selects every turn in the full conversation order, not just the bounded
  /// rendered viewport page.
  mutating func selectAll(_ order: [String]) {
    guard isActive else { return }
    ids = Set(order)
    anchor = order.last
  }

  mutating func clearSelection() {
    ids.removeAll()
    anchor = nil
  }

  func isAllSelected(in order: [String]) -> Bool {
    !order.isEmpty && order.allSatisfy { ids.contains($0) }
  }

  mutating func retain(_ validIDs: Set<String>) {
    ids.formIntersection(validIDs)
    if let anchor, !validIDs.contains(anchor) { self.anchor = nil }
  }
}

enum AskKeyboardShortcutAction: Equatable, Sendable {
  case copySelected
  case selectAll
  case cancelSelection
}

/// Decides when the Ask message-selection keyboard shortcuts (`⌘C`, `⌘A`, `Esc`)
/// should fire without interfering with editable text views (draft composer or
/// main Markdown editor) or active character selection inside prose views.
enum AskKeyboardShortcutPolicy {
  struct Context: Equatable, Sendable {
    var isSelectionActive: Bool
    var hasSelectedMessages: Bool
    var hasSelectableMessages: Bool
    var isTextInputFirstResponder: Bool
    var hasActiveTextSelection: Bool
    var isResponderInsideAsk: Bool
  }

  static func resolve(
    charactersIgnoringModifiers: String,
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags,
    context: Context
  ) -> AskKeyboardShortcutAction? {
    guard context.isSelectionActive else { return nil }
    guard !context.isTextInputFirstResponder else { return nil }
    guard context.isResponderInsideAsk else { return nil }

    let relevant = modifiers.intersection([.command, .option, .control, .shift])

    if keyCode == 53, relevant.isEmpty {
      return .cancelSelection
    }

    guard relevant == .command else { return nil }
    switch charactersIgnoringModifiers.lowercased() {
    case "c":
      guard !context.hasActiveTextSelection, context.hasSelectedMessages else { return nil }
      return .copySelected
    case "a":
      guard context.hasSelectableMessages else { return nil }
      return .selectAll
    default:
      return nil
    }
  }
}
