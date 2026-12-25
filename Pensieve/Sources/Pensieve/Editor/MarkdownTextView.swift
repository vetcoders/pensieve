import AppKit
import SwiftUI

class MarkdownTextView: NSTextView {

  weak var gutter: LineNumberGutter?
  var tableTidyOnPaste = true
  var asciiSafeTables = false
  var onFormatRequest: ((MarkdownFormat) -> Void)?
  var onEscape: (() -> Bool)?
  var onAcceptAutocomplete: (() -> Bool)?
  private let fallbackUndoManager = UndoManager()
  private var autocompleteGhostField: NSTextField?
  private(set) var autocompleteGhostText: String?
  private(set) var autocompleteGhostAnchor: Int?
  // In-window floating accessory (a subview of this text view) — NOT an NSPopover. A popover is a
  // separate key window: showing it makes the text view resign first-responder, so the user had to
  // press Esc before typing/copying again. A non-responder subview in the SAME window never becomes
  // key, so the text view keeps first-responder → no focus theft, no Esc. The bar is also draggable.
  private var formattingAccessory: FloatingFormatBarView?

  override var undoManager: UndoManager? {
    super.undoManager ?? fallbackUndoManager
  }

  /// Character range currently laid out in the viewport, or `nil` while layout
  /// has not established one yet (before the first viewport pass, or while the
  /// surface has no window at all — the launch ordering, where the skin is
  /// applied before the view is hosted).
  ///
  /// This is what lets a live skin switch repaint the visible text first and
  /// defer the rest of the document; see `MarkdownTextStorage.rethemeHighlighting`.
  var visibleCharacterRange: NSRange? {
    guard let layoutManager = textLayoutManager,
      let contentManager = layoutManager.textContentManager,
      let viewportRange = layoutManager.textViewportLayoutController.viewportRange
    else { return nil }

    let documentStart = contentManager.documentRange.location
    let location = contentManager.offset(from: documentStart, to: viewportRange.location)
    let end = contentManager.offset(from: documentStart, to: viewportRange.endLocation)
    guard location != NSNotFound, end != NSNotFound, end >= location else { return nil }
    return NSRange(location: location, length: end - location)
  }

  /// The window undo manager our entries land in, captured while attached so we can
  /// scrub them on detach. See `viewWillMove(toWindow:)` for why `self.window` is not a
  /// reliable source at detach time.
  private weak var attachedWindowUndoManager: UndoManager?

  /// Every object this editor's undo entries are registered AGAINST, so a detach can
  /// scrub all of them off the window's undo manager.
  ///
  /// `self` is only one of them, and not the dangerous one. AppKit's typing undo does
  /// NOT target the text view: it registers `_undoRedoTextOperation:` against the
  /// **text storage** (`-[NSTextStorage _undoRedoTextOperation:]` — the selector sitting
  /// in `x1` of crash report build 528, and the method NSTextView does not even
  /// implement). Scrubbing only `self`, as the first version of this guard did, therefore
  /// left every keystroke's entry in place and the SIGSEGV survived the fix.
  ///
  /// The TextKit 2 objects are reached through `textContentStorage`, never through the
  /// TextKit 1 `textStorage` / `layoutManager` compatibility accessors: touching those on
  /// a TextKit 2 view can force the whole surface back into the legacy layout path.
  /// Each surface builds its own storage/layout stack (`MarkdownEditorSurface.init`), so
  /// nothing here is shared with another live editor.
  private var undoTargets: [AnyObject] {
    var targets: [AnyObject] = [self]
    if let textContentStorage {
      targets.append(textContentStorage)
      if let storage = textContentStorage.textStorage {
        targets.append(storage)
      }
    }
    if let textLayoutManager {
      targets.append(textLayoutManager)
    }
    return targets
  }

  /// Drops this editor's text undo entries from the manager it undoes through
  /// now. Called when the buffer's text is replaced by something that is not an
  /// edit of it (another document, an external reload): every entry recorded
  /// against the old text would otherwise replay its ranges onto the new one.
  /// Entries of other fields and of other targets (an agent edit registered on
  /// the controller) stay.
  func discardTextUndoHistory() {
    scrubUndoEntries(from: undoManager)
  }

  private func scrubUndoEntries(from manager: UndoManager?) {
    guard let manager else { return }
    for target in undoTargets {
      manager.removeAllActions(withTarget: target)
    }
  }

  /// Detach guard for the window's undo stack.
  ///
  /// This editor registers undo actions into the WINDOW's undo manager — implicitly
  /// (AppKit typing-undo via `allowsUndo`, targeting the text storage) and explicitly
  /// (`registerSmartPasteUndo`, targeting `self`). That manager lives with the window,
  /// not with the editor, and holds its targets `unsafe-unretained`. When SwiftUI tears
  /// this representable down and rebuilds it — a live skin switch does exactly that —
  /// the old view and its storage are freed while their entries stay in the surviving
  /// window's manager. The first Cmd+Z afterwards drives `undoNestedGroup → popAndInvoke
  /// → objc_msgSend` onto a dangling pointer (SIGSEGV, crash reports 2026-07-19 and
  /// build 528).
  ///
  /// Clearing on `deinit` cannot fix this: by then `super.undoManager` is already `nil`,
  /// so we would scrub the `fallbackUndoManager` and miss the window's real one. Nor can
  /// we read `self.window?.undoManager` here: when an ANCESTOR (the scroll view) is
  /// removed, the superview chain is already severed by the time this descendant's
  /// `viewWillMove` fires, so `self.window` resolves to `nil`. We therefore scrub the
  /// manager captured in `viewDidMoveToWindow` while the view was still attached.
  ///
  /// This is the single seam every close path funnels through: SwiftUI teardown removes
  /// the scroll view from its superview, and `DocumentWindow.close()` (Cmd+W, the tab ×,
  /// the red button, and the quit sweep alike) nils the window's `contentView` one runloop
  /// turn later — both send `viewWillMove(toWindow: nil)` down the whole subtree.
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window {
      scrubUndoEntries(from: window?.undoManager ?? attachedWindowUndoManager)
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // Remember the manager our undo entries register into while we are attached, so the
    // detach guard above has a handle on it even if a future detach path leaves
    // `self.window` unresolvable (e.g. a `contentView` swap rather than removeFromSuperview).
    attachedWindowUndoManager = window?.undoManager
  }

  override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
    super.init(frame: frameRect, textContainer: container)
    setup()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    setup()
  }

  private func setup() {
    isAutomaticQuoteSubstitutionEnabled = false
    isAutomaticDashSubstitutionEnabled = false
    isAutomaticTextReplacementEnabled = false
    isAutomaticSpellingCorrectionEnabled = false
    allowsUndo = true
    usesFindBar = false
    isRichText = false

    // Seed the editor's font + typing attributes with the same monospaced base the
    // highlighter applies. Without this, freshly typed text inherits NSTextView's default
    // (proportional system) font and visibly "pops" to monospace only once the debounced
    // highlight pass re-applies attributes — the font-jump the operator saw per keystroke.
    // `EditorRepresentable.update` keeps these in sync when the font size changes.
    // No theme has landed yet, so `monoFamily` is empty and this resolves to the
    // system monospaced face; `applyTheme` swaps in the skin's family.
    let baseFont = MonoFontResolver.font(family: monoFamily, size: 14)
    font = baseFont
    typingAttributes = [.font: baseFont, .foregroundColor: NSColor.textColor]
  }

  /// Monospace family the active theme dresses the source panel in
  /// (`ThemeTokens.monoFamily`). Empty until a theme lands — and empty for the
  /// adaptive skins — which resolves to the system monospaced face.
  private(set) var monoFamily: String = ""

  /// Applies the active theme to the editor surface: the pane background is the
  /// theme `source`, the caret + typing colour follow the theme `text`, the pane
  /// takes the theme's monospace family, and the gutter receives its own
  /// source-panel tokens. Called from `MarkdownEditorSurface` on setup and
  /// whenever the skin changes.
  ///
  /// The family has to land here, not only in the highlighter: `font` and
  /// `typingAttributes` are what freshly typed characters are drawn with before
  /// the debounced highlight pass reaches them, so leaving them on the previous
  /// family would make every keystroke flash the old face.
  ///
  /// `baseSize` is passed in rather than read back from `font`. `NSTextView.font`
  /// is a *rendered* attribute — it answers with the font of the FIRST character,
  /// which the highlighter has already grown to a heading size on any document
  /// that opens with `#` (h1 is `baseFontSize + 12`). Deriving the base face from
  /// it made every live skin switch re-seed the caret at heading size, so the
  /// next character typed came out 26 pt on a 14 pt document. The authority is
  /// the storage's own base size, which is what the highlighter lays down.
  func applyTheme(_ tokens: ThemeTokens, baseSize: CGFloat) {
    let source = tokens.source.nsColor
    let text = tokens.text.nsColor
    drawsBackground = true
    backgroundColor = source
    insertionPointColor = text
    monoFamily = tokens.monoFamily
    let baseFont = MonoFontResolver.font(family: monoFamily, size: baseSize)
    font = baseFont
    var attributes = typingAttributes
    attributes[.font] = baseFont
    attributes[.foregroundColor] = text
    typingAttributes = attributes
    autocompleteGhostField?.font = baseFont
    gutter?.applyTokens(tokens)
  }

  func setupGutter(layoutManager: NSTextLayoutManager) {
    guard let scrollView = enclosingScrollView else { return }
    let newGutter = LineNumberGutter(scrollView: scrollView, textLayoutManager: layoutManager)
    scrollView.verticalRulerView = newGutter
    scrollView.hasVerticalRuler = true
    scrollView.rulersVisible = true
    self.gutter = newGutter

    // Force a FULL gutter redraw on every scroll. Without explicit bounds-change posting the
    // ruler can repaint only a partial dirty rect, leaving stale line numbers behind at the old
    // scroll offset — the doubled/ghosted gutter the operator saw while the viewport jumped.
    scrollView.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(boundsDidChange), name: NSView.boundsDidChangeNotification,
      object: scrollView.contentView)
  }

  @objc private func boundsDidChange() {
    gutter?.needsDisplay = true
    scheduleAutocompleteGhostReposition()
    clampFormattingAccessoryIntoChrome()
  }

  override func layout() {
    super.layout()
    gutter?.needsDisplay = true
    scheduleAutocompleteGhostReposition()
    clampFormattingAccessoryIntoChrome()
  }

  override func paste(_ sender: Any?) {
    guard pasteTableIfNeeded(from: .general) else {
      super.paste(sender)
      return
    }
  }

  override func keyDown(with event: NSEvent) {
    if Self.isAutocompleteAcceptKeyEvent(
      keyCode: event.keyCode, modifierFlags: event.modifierFlags),
      onAcceptAutocomplete?() == true
    {
      return
    }
    if event.keyCode == 53 {
      // Esc dismisses the floating bar too (parity with the old transient popover), without
      // consuming the key event meant for `onEscape` (find-bar / selection clearing).
      hideFormattingPopover()
      if onEscape?() == true {
        return
      }
    }
    super.keyDown(with: event)
  }

  /// Only a PLAIN Tab accepts the ghost. Shift-Tab is backtab (outdent /
  /// focus navigation), and Ctrl/Option/Command chords carry their own
  /// meanings — swallowing any of them while a ghost happens to be visible
  /// would insert text the user asked nothing about. Caps Lock and
  /// device-state bits do not change what Tab means, so they pass through.
  static func isAutocompleteAcceptKeyEvent(
    keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags
  ) -> Bool {
    keyCode == 48
      && modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
  }

  var hasAutocompleteGhost: Bool {
    autocompleteGhostText != nil
  }

  func setAutocompleteGhost(_ suggestion: String, at caretLocation: Int) {
    guard !suggestion.isEmpty else {
      dismissAutocompleteGhost()
      return
    }
    autocompleteGhostText = suggestion
    autocompleteGhostAnchor = caretLocation

    let ghostField = autocompleteGhostField ?? makeAutocompleteGhostField()
    if ghostField.superview !== self {
      addSubview(ghostField)
    }
    ghostField.stringValue = suggestion
    ghostField.font = autocompleteGhostFont(caretLocation: caretLocation)
    ghostField.sizeToFit()
    ghostField.setFrameOrigin(
      autocompleteGhostOrigin(caretLocation: caretLocation, size: ghostField.frame.size))
    autocompleteGhostField = ghostField
  }

  /// Face the visible ghost is drawn in; `nil` while no ghost is shown.
  var autocompleteGhostFont: NSFont? { autocompleteGhostField?.font }

  /// The ghost wears the face of the text it continues: the font of the character before the
  /// caret, or of the line's first character when the caret opens a line. It used to read
  /// `NSTextView.font`, which is the FIRST character's rendered face — a heading on most markdown
  /// documents — so every suggestion came out bold and heading-sized (2026-11-19). Same trap
  /// `applyTheme` documents for the caret.
  private func autocompleteGhostFont(caretLocation: Int) -> NSFont {
    if let storage = textStorage, storage.length > 0 {
      let text = storage.string as NSString
      let location = min(max(caretLocation, 0), storage.length)
      let isLineBreak: (Int) -> Bool = { index in
        let character = text.character(at: index)
        return character == 0x0A || character == 0x0D
      }
      let probe: Int? =
        if location > 0, !isLineBreak(location - 1) {
          location - 1
        } else if location < storage.length, !isLineBreak(location) {
          location
        } else {
          nil
        }
      if let probe {
        if let face = storage.attribute(.font, at: probe, effectiveRange: nil) as? NSFont {
          return face
        }
      }
    }
    if let face = typingAttributes[.font] as? NSFont {
      return face
    }
    return MonoFontResolver.font(family: monoFamily, size: 14)
  }

  func dismissAutocompleteGhost() {
    autocompleteGhostText = nil
    autocompleteGhostAnchor = nil
    autocompleteGhostField?.removeFromSuperview()
  }

  func scheduleAutocompleteGhostReposition() {
    guard let ghostField = autocompleteGhostField,
      ghostField.superview === self,
      let anchor = autocompleteGhostAnchor
    else {
      return
    }

    DispatchQueue.main.async { [weak self, weak ghostField] in
      guard let self,
        let ghostField,
        ghostField.superview === self,
        self.autocompleteGhostAnchor == anchor
      else {
        return
      }
      ghostField.setFrameOrigin(
        self.autocompleteGhostOrigin(caretLocation: anchor, size: ghostField.frame.size))
    }
  }

  private func makeAutocompleteGhostField() -> NSTextField {
    let field = NSTextField(labelWithString: "")
    field.isEditable = false
    field.isSelectable = false
    field.drawsBackground = false
    field.isBordered = false
    field.textColor = NSColor.placeholderTextColor
    field.alphaValue = 0.9
    field.lineBreakMode = .byClipping
    field.setAccessibilityIdentifier("pensieve.autocomplete.ghostText")
    return field
  }

  private func autocompleteGhostOrigin(caretLocation: Int, size: NSSize) -> NSPoint {
    let textLength = (textStorage?.string as NSString?)?.length ?? 0
    let location = min(max(caretLocation, 0), textLength)
    let range = NSRange(location: location, length: 0)
    var actualRange = NSRange(location: NSNotFound, length: 0)
    let screenRect = firstRect(forCharacterRange: range, actualRange: &actualRange)
    guard screenRect != .zero else {
      return NSPoint(x: textContainerInset.width, y: textContainerInset.height)
    }

    let localRect: NSRect
    if let window {
      localRect = convert(window.convertFromScreen(screenRect), from: nil)
    } else {
      localRect = screenRect
    }
    let baselineY = localRect.minY + max(0, (localRect.height - size.height) / 2)
    return NSPoint(x: localRect.maxX + 1, y: baselineY)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = super.menu(for: event) ?? NSMenu()
    guard selectedRange().length > 0 else { return menu }

    if menu.items.isEmpty == false {
      menu.addItem(.separator())
    }
    for format in MarkdownFormat.allCases {
      let item = NSMenuItem(
        title: format.label,
        action: #selector(applyMarkdownFormatFromMenu(_:)),
        keyEquivalent: "")
      item.image = NSImage(systemSymbolName: format.systemImageName, accessibilityDescription: nil)
      item.target = self
      item.representedObject = format
      menu.addItem(item)
    }
    return menu
  }

  func showFormattingPopover() {
    guard selectedRange().length > 0, window?.firstResponder === self else {
      hideFormattingPopover()
      return
    }

    let selection = selectedRange()
    var actualRange = NSRange(location: 0, length: 0)
    let screenRect = firstRect(forCharacterRange: selection, actualRange: &actualRange)
    // The selection rect lives in this (flipped) text view's own coordinate space; anchoring the
    // accessory there makes it scroll in lockstep with the text, so it never sits over a stale spot.
    let localRect: NSRect
    if let window {
      localRect = convert(window.convertFromScreen(screenRect), from: nil)
    } else {
      localRect = visibleRect
    }

    let accessory =
      formattingAccessory
      ?? FloatingFormatBarView { [weak self] format in
        self?.applyFloatingFormat(format)
      }
    if accessory.superview !== self {
      accessory.removeFromSuperview()
      addSubview(accessory)
    }
    formattingAccessory = accessory

    let size = accessory.fittingBarSize
    accessory.setFrameSize(size)
    accessory.setFrameOrigin(
      Self.accessoryOrigin(
        for: localRect, size: size, allowed: accessoryAllowedRect(), isFlipped: isFlipped))
  }

  /// The region the floating accessories may occupy: the visible rect minus any window
  /// chrome overlapping it. With a full-size content view the text view's `visibleRect`
  /// extends UNDER the translucent titlebar/toolbar, so a bar clamped only to it ghosts
  /// through the toolbar material. `window.contentLayoutRect` is the boundary truth for
  /// where the chrome ends (same rule as the preview glass strip).
  func accessoryAllowedRect() -> NSRect {
    let visible = visibleRect
    return WindowChromeRecipe.chromeClippedVisibleRect(for: self, fallback: visible)
  }

  /// Default position near the current selection, clamped into `allowed`. The bar prefers
  /// to sit just above the selection's first line; if there is no room above (the anchor
  /// sits at — or under — the toolbar edge), it drops below; the final origin is pinned
  /// inside `allowed` either way. The user can still drag it from there via the grip.
  static func accessoryOrigin(
    for selectionRect: NSRect, size: NSSize, allowed: NSRect, isFlipped: Bool
  ) -> NSPoint {
    let gap: CGFloat = 6
    var y: CGFloat
    if isFlipped {
      y = selectionRect.minY - size.height - gap
      if y < allowed.minY { y = selectionRect.maxY + gap }
    } else {
      y = selectionRect.maxY + gap
      if y + size.height > allowed.maxY { y = selectionRect.minY - size.height - gap }
    }
    return clampedAccessoryOrigin(
      NSPoint(x: selectionRect.minX, y: y), size: size, allowed: allowed)
  }

  /// Pin an accessory origin inside `allowed`. Pure so the positioning seam is testable;
  /// used at presentation time, on every scroll tick, and while dragging, so a bar whose
  /// text anchor slides under the toolbar is pinned just below the chrome edge instead
  /// of following the selection through it.
  static func clampedAccessoryOrigin(
    _ origin: NSPoint, size: NSSize, allowed: NSRect
  ) -> NSPoint {
    var clamped = origin
    clamped.x = min(
      max(clamped.x, allowed.minX + 4), max(allowed.minX + 4, allowed.maxX - size.width - 4))
    clamped.y = min(max(clamped.y, allowed.minY), max(allowed.minY, allowed.maxY - size.height))
    return clamped
  }

  /// The bar is a subview of this text view, so it scrolls in lockstep with the text —
  /// which also means a scroll can carry it under the titlebar. Re-pin it after every
  /// bounds/layout change.
  private func clampFormattingAccessoryIntoChrome() {
    guard let bar = formattingAccessory, bar.superview === self else { return }
    let clamped = Self.clampedAccessoryOrigin(
      bar.frame.origin, size: bar.frame.size, allowed: accessoryAllowedRect())
    if clamped != bar.frame.origin {
      bar.setFrameOrigin(clamped)
    }
  }

  func hideFormattingPopover() {
    formattingAccessory?.removeFromSuperview()
    formattingAccessory = nil
  }

  private static let tabSeparatedValuesPasteboardType = NSPasteboard.PasteboardType(
    "public.tab-separated-values-text")

  /// Test seam: invoked only when `pasteTableIfNeeded(from:)` reaches the
  /// full-document Markdown context probe (after cheap clipboard-candidate and
  /// line-boundary guards).
  var pasteContextProbeObserver: (() -> Void)?

  @discardableResult
  func pasteTableIfNeeded(from pasteboard: NSPasteboard) -> Bool {
    guard isEditable, tableTidyOnPaste else { return false }

    let rawString = pasteboard.string(forType: .string)

    // 1) Keep the existing Markdown / box-drawing / ASCII path authoritative.
    //    If the plain-text payload is already a Markdown table (including escaped
    //    pipes like `A \| B`) or terminal box-drawn table, never fall through to
    //    HTML or TSV re-conversion.
    if let rawString,
      TableNormalizer.containsTableSmell(rawString)
        || TableNormalizer.containsMarkdownTable(rawString)
    {
      return pasteTableIfNeeded(rawString)
    }

    // Cheap clipboard-candidate guard before probing the document context so
    // ordinary plain-text pastes never reparse large documents on the main actor.
    let htmlCandidate = pasteboard.string(forType: .html).flatMap {
      TableNormalizer.hasHTMLTableCandidate($0) ? $0 : nil
    }
    let tsvCandidates = [
      pasteboard.string(forType: .tabularText),
      pasteboard.string(forType: Self.tabSeparatedValuesPasteboardType),
      rawString,
    ].compactMap { candidate -> String? in
      guard let candidate, TableNormalizer.hasTSVCandidate(candidate) else { return nil }
      return candidate
    }
    guard htmlCandidate != nil || !tsvCandidates.isEmpty else { return false }

    let insertionRange = selectedRange()
    let source = string
    guard let selection = Range(insertionRange, in: source) else { return false }
    let prefix = source[..<selection.lowerBound]
    let suffix = source[selection.upperBound...]

    // Match the existing normalization path: decline conversion on partial lines
    // so surrounding text is never glued onto the table header or final row.
    guard !TableNormalizer.isPartialLinePasteContext(prefix: prefix, suffix: suffix) else {
      return false
    }

    // Protect fenced/indented code blocks and existing Markdown tables at the caret.
    pasteContextProbeObserver?()
    guard !TableNormalizer.isProtectedPasteContext(prefix: prefix, suffix: suffix) else {
      return false
    }

    // 2) HTML `<table>` payloads (browsers, spreadsheets, Notion, ChatGPT, etc.).
    if let html = htmlCandidate,
      let markdown = TableNormalizer.markdownTable(fromHTML: html, asciiSafe: asciiSafeTables)
    {
      return insertSmartPasteTable(
        markdown,
        rawFallback: rawString,
        selection: selection,
        insertionRange: insertionRange
      )
    }

    // 3) TSV payloads (`tabularText`, `public.tab-separated-values-text`, or plain text).
    for tsv in tsvCandidates {
      if let markdown = TableNormalizer.markdownTable(fromTSV: tsv, asciiSafe: asciiSafeTables) {
        return insertSmartPasteTable(
          markdown,
          rawFallback: rawString ?? tsv,
          selection: selection,
          insertionRange: insertionRange
        )
      }
    }

    return false
  }

  @discardableResult
  func pasteTableIfNeeded(_ raw: String) -> Bool {
    guard isEditable, tableTidyOnPaste, TableNormalizer.containsTableSmell(raw) else {
      return false
    }
    let insertionRange = selectedRange()
    let source = string
    guard let selection = Range(insertionRange, in: source) else { return false }
    let normalized = TableNormalizer.normalize(
      raw, asciiSafe: asciiSafeTables, source: .paste, prefix: source[..<selection.lowerBound],
      suffix: source[selection.upperBound...])
    guard normalized != raw else { return false }
    return insertSmartPasteTable(
      normalized,
      rawFallback: raw,
      selection: selection,
      insertionRange: insertionRange
    )
  }

  @discardableResult
  private func insertSmartPasteTable(
    _ normalized: String,
    rawFallback: String?,
    selection: Range<String.Index>,
    insertionRange: NSRange
  ) -> Bool {
    if !selection.isEmpty || rawFallback == nil || rawFallback == normalized {
      // AppKit undo restores the actual text replaced by this paste (or clears an HTML-only paste).
      return insertTextAtSelection(normalized)
    }

    // With no selection the existing first Undo restores the raw clipboard
    // text. Avoid registering both AppKit's insertion and the custom undo
    // for the same range in one undo group.
    let manager = undoManager
    manager?.disableUndoRegistration()
    let accepted = insertTextAtSelection(normalized)
    manager?.enableUndoRegistration()
    if accepted, let rawFallback {
      registerSmartPasteUndo(
        location: insertionRange.location, current: normalized, replacement: rawFallback)
    }
    return accepted
  }

  @discardableResult
  func insertTextAtSelection(_ text: String) -> Bool {
    let insertionRange = selectedRange()
    let currentLength = (string as NSString).length
    guard NSMaxRange(insertionRange) <= currentLength else { return false }
    guard shouldChangeText(in: insertionRange, replacementString: text) else { return false }

    if let textStorage {
      textStorage.replaceCharacters(in: insertionRange, with: text)
    } else {
      replaceCharacters(in: insertionRange, with: text)
    }
    setSelectedRange(
      NSRange(location: insertionRange.location + (text as NSString).length, length: 0))
    didChangeText()
    return true
  }

  private func registerSmartPasteUndo(location: Int, current: String, replacement: String) {
    undoManager?.registerUndo(withTarget: self) { target in
      target.replaceSmartPasteText(location: location, current: current, replacement: replacement)
    }
    undoManager?.setActionName("Tidy Table Paste")
  }

  private func replaceSmartPasteText(location: Int, current: String, replacement: String) {
    let currentLength = (current as NSString).length
    let range = NSRange(location: location, length: currentLength)
    guard let textStorage, NSMaxRange(range) <= (textStorage.string as NSString).length else {
      return
    }
    guard (textStorage.string as NSString).substring(with: range) == current else {
      return
    }
    textStorage.replaceCharacters(in: range, with: replacement)
    setSelectedRange(NSRange(location: location + (replacement as NSString).length, length: 0))
    didChangeText()
    registerSmartPasteUndo(location: location, current: replacement, replacement: current)
  }

  @objc private func applyMarkdownFormatFromMenu(_ sender: NSMenuItem) {
    guard let format = sender.representedObject as? MarkdownFormat else { return }
    applyFloatingFormat(format)
  }

  private func applyFloatingFormat(_ format: MarkdownFormat) {
    hideFormattingPopover()
    onFormatRequest?(format)
  }
}

private struct MarkdownFloatingFormatBar: View {
  let apply: (MarkdownFormat) -> Void

  var body: some View {
    HStack(spacing: 2) {
      ForEach(MarkdownFormat.allCases) { format in
        Button {
          apply(format)
        } label: {
          Image(systemName: format.systemImageName)
            .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .help(format.label)
        .accessibilityIdentifier(format.floatingAccessibilityIdentifier)
      }
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 4)
    .background(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(Color(NSColor.windowBackgroundColor).opacity(0.96))
    )
  }
}

/// In-window host for the floating format bar. It is a plain `NSView` subview of the text view, so it
/// never becomes the window's key/first-responder — the text view keeps focus while the bar is shown.
/// A leading grip lets the user drag the whole bar to reposition it without intercepting button taps.
private final class FloatingFormatBarView: NSView {
  private let grip = FormatBarGrip()
  private let hostingView: NSHostingView<MarkdownFloatingFormatBar>
  private let gripWidth: CGFloat = 14

  init(apply: @escaping (MarkdownFormat) -> Void) {
    hostingView = NSHostingView(rootView: MarkdownFloatingFormatBar(apply: apply))
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.masksToBounds = false
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.18
    layer?.shadowRadius = 6
    layer?.shadowOffset = .zero
    hostingView.translatesAutoresizingMaskIntoConstraints = true
    addSubview(grip)
    addSubview(hostingView)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // Never participate in the responder chain — that is the whole point of not using NSPopover.
  override var acceptsFirstResponder: Bool { false }

  /// Intrinsic size of the SwiftUI bar plus the drag grip.
  var fittingBarSize: NSSize {
    let inner = hostingView.fittingSize
    return NSSize(width: inner.width + gripWidth, height: max(inner.height, 28))
  }

  override func layout() {
    super.layout()
    grip.frame = NSRect(x: 0, y: 0, width: gripWidth, height: bounds.height)
    hostingView.frame = NSRect(
      x: gripWidth, y: 0, width: max(0, bounds.width - gripWidth), height: bounds.height)
  }
}

/// Drag handle drawn as a column of dots. Dragging it moves the parent `FloatingFormatBarView` within
/// its superview (the text view), clamped to the visible rect so the bar cannot be lost off-screen.
private final class FormatBarGrip: NSView {
  private var lastWindowPoint: NSPoint = .zero

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .openHand)
  }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.secondaryLabelColor.withAlphaComponent(0.5).setFill()
    let dot: CGFloat = 2
    let columnX = (bounds.width - dot) / 2
    var y = bounds.midY - (dot * 3 + 4)
    for _ in 0..<3 {
      NSBezierPath(ovalIn: NSRect(x: columnX, y: y, width: dot, height: dot)).fill()
      y += dot + 4
    }
  }

  override func mouseDown(with event: NSEvent) {
    lastWindowPoint = event.locationInWindow
  }

  override func mouseDragged(with event: NSEvent) {
    guard let bar = superview, let canvas = bar.superview else { return }
    let now = event.locationInWindow
    let dx = now.x - lastWindowPoint.x
    let dy = now.y - lastWindowPoint.y
    lastWindowPoint = now

    var origin = bar.frame.origin
    origin.x += dx
    // Window y grows upward; a flipped canvas (NSTextView) grows downward, so invert there.
    origin.y += canvas.isFlipped ? -dy : dy

    // Drag clamps to the same chrome-aware rect as automatic placement, so the user
    // cannot park the bar under the translucent toolbar either.
    let visible = (canvas as? MarkdownTextView)?.accessoryAllowedRect() ?? canvas.visibleRect
    origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - bar.frame.width))
    origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - bar.frame.height))
    bar.setFrameOrigin(origin)
  }
}

extension MarkdownFormat {
  fileprivate var floatingAccessibilityIdentifier: String {
    switch self {
    case .bold: return "pensieve.editor.floatingFormat.bold"
    case .italic: return "pensieve.editor.floatingFormat.italic"
    case .strike: return "pensieve.editor.floatingFormat.strike"
    case .quote: return "pensieve.editor.floatingFormat.quote"
    case .code: return "pensieve.editor.floatingFormat.code"
    case .link: return "pensieve.editor.floatingFormat.link"
    case .bulletedList: return "pensieve.editor.floatingFormat.bulletedList"
    case .numberedList: return "pensieve.editor.floatingFormat.numberedList"
    }
  }
}
