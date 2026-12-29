import AppKit
import SwiftUI

/// The composer owns Return; Shift-Return remains native multiline editing.
///
/// Implements `sizeThatFits` so an empty draft stays a sleek single line and
/// grows naturally line-by-line up to `maxHeight`, after which vertical
/// scrolling takes over smoothly inside the bounded composer band.
struct AskDraftEditor: NSViewRepresentable {
  static let minHeight: CGFloat = 22
  static let maxHeight: CGFloat = 78

  @Binding var text: String
  var isEnabled: Bool
  var onSubmit: () -> Void
  /// Routes image/file paste to the attachment lane. Returning true means the
  /// pasteboard held an attachable payload, so NOTHING is inserted into the
  /// draft — an image must never spill raw bytes or marker text into the
  /// editor. Text paste falls through to the native path unchanged.
  var attachmentPasteHandler: ((NSPasteboard) -> Bool)?
  /// The scope's draft identifier — the document and workspace composers
  /// share this editor but keep their own accessibility names.
  var accessibilityIdentifier: String = "pensieve.ask.draft"

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    let textStorage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    let textContainer = NSTextContainer(
      size: NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude))
    textContainer.widthTracksTextView = true
    layoutManager.addTextContainer(textContainer)
    textStorage.addLayoutManager(layoutManager)

    let view = AskDraftTextView(frame: .zero, textContainer: textContainer)
    view.isRichText = false
    view.drawsBackground = false
    view.font = .preferredFont(forTextStyle: .body)
    view.textColor = .labelColor
    view.textContainerInset = NSSize(width: 0, height: 2)
    view.isVerticallyResizable = true
    view.isHorizontallyResizable = false
    view.autoresizingMask = [.width]
    view.delegate = context.coordinator
    view.setAccessibilityLabel("Ask question")
    view.setAccessibilityIdentifier(accessibilityIdentifier)
    scroll.documentView = view
    updateNSView(scroll, context: context)
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let view = scroll.documentView as? AskDraftTextView else { return }
    if view.string != text { view.string = text }
    view.isEditable = isEnabled
    view.onSubmit = onSubmit
    view.attachmentPasteHandler = attachmentPasteHandler
    view.setAccessibilityIdentifier(accessibilityIdentifier)
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context
  ) -> CGSize? {
    let width = max(40, proposal.width ?? 240)
    guard let view = scroll.documentView as? AskDraftTextView else {
      return CGSize(width: width, height: Self.minHeight)
    }
    let measured = view.measuredContentHeight(forWidth: width)
    let clamped = min(max(measured, Self.minHeight), Self.maxHeight)
    return CGSize(width: width, height: clamped)
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: AskDraftEditor
    init(_ parent: AskDraftEditor) { self.parent = parent }
    func textDidChange(_ notification: Notification) {
      guard let view = notification.object as? NSTextView else { return }
      parent.text = view.string
    }
  }
}

final class AskDraftTextView: NSTextView {
  var onSubmit: (() -> Void)?
  var attachmentPasteHandler: ((NSPasteboard) -> Bool)?

  /// Pure measurement of wrapped text height without mutating view frames,
  /// layout flags, or the live `NSTextContainer`.
  func measuredContentHeight(forWidth proposedWidth: CGFloat) -> CGFloat {
    let width = max(20, proposedWidth)
    let insetWidth = textContainerInset.width * 2
    let targetContainerWidth = max(16, width - insetWidth)
    let resolvedFont = font ?? NSFont.preferredFont(forTextStyle: .body)
    let storage = NSTextStorage(
      string: string.isEmpty ? " " : string,
      attributes: [.font: resolvedFont])
    let manager = NSLayoutManager()
    let container = NSTextContainer(
      size: NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = textContainer?.lineFragmentPadding ?? 5
    manager.addTextContainer(container)
    storage.addLayoutManager(manager)
    manager.ensureLayout(for: container)
    let used = manager.usedRect(for: container)
    let extra = manager.extraLineFragmentRect
    let contentHeight = max(used.height, extra.isEmpty ? 0 : extra.maxY)
    return ceil(contentHeight + textContainerInset.height * 2)
  }

  override func keyDown(with event: NSEvent) {
    let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
    if event.keyCode == 36 || event.keyCode == 76, modifiers.isEmpty, !hasMarkedText() {
      if isEditable, !event.isARepeat { onSubmit?() }
      return
    }
    super.keyDown(with: event)
  }

  /// Image and file paste becomes an attachment, never inserted text.
  override func paste(_ sender: Any?) {
    if let handler = attachmentPasteHandler, handler(NSPasteboard.general) { return }
    super.paste(sender)
  }

  /// Dragging an image or file onto the draft attaches it instead of
  /// dropping a file-path string into the message.
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    if let handler = attachmentPasteHandler, handler(sender.draggingPasteboard) { return true }
    return super.performDragOperation(sender)
  }
}
