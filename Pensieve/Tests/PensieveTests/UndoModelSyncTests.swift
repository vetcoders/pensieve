import AppKit
import XCTest

@testable import Pensieve

/// ⌘Z / ⇧⌘Z must reach the document model, not only the editor's buffer.
///
/// AppKit registers typing undo against the TEXT STORAGE
/// (`-[NSTextStorage _undoRedoTextOperation:]`, see `MarkdownTextView`), so an
/// undo of typing rewrites the storage without going through the text view and
/// posts no `NSText.didChangeNotification`. (The editor's own "Tidy Table Paste"
/// undo does post it; one update is still one update, see below.) `textDidChange` was the only road from the
/// buffer to `DocumentSession.text`, so after an undo the model kept the text
/// the user had just taken back: a save, an autosave or a close wrote it to
/// disk, and the next SwiftUI pass pushed it back into the editor.
///
/// The chain here is the production one minus SwiftUI: the surface (the text
/// view's delegate) wired exactly like `EditorRepresentable.makeNSView`, the
/// window's undo manager reached through the responder chain with `undo:` /
/// `redo:` as the Edit menu sends them, a real `DocumentStore` and a file in a
/// temporary folder. The window is never shown (`defer: true`, never ordered).
@MainActor
final class UndoModelSyncTests: XCTestCase {
  private struct Rig {
    let surface: MarkdownEditorSurface
    let window: NSWindow
    let appState: AppState
    let store: DocumentStore
    let fileURL: URL
  }

  private func makeRig(
    autoSave: Bool, autosaveDelayMs: UInt64 = 20, groupsByEvent: Bool = false
  ) throws -> Rig {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensieveUndoModelSync-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let fileURL = folder.appendingPathComponent("note.md").standardizedFileURL
    try "hello world".write(to: fileURL, atomically: true, encoding: .utf8)

    let store = makeTestDocumentStore(
      autosaver: Autosaver(
        saveDelayMilliseconds: autosaveDelayMs, indexDelayMilliseconds: 10_000),
      indexDatabase: IndexDatabase(databaseURL: folder.appendingPathComponent("index.db")),
      savingSettings: makeAutoSaveSettings(enabled: autoSave))
    let appState = AppState()
    appState.documentSession.load(document: DocumentRef(id: fileURL), text: "hello world")

    let surface = MarkdownEditorSurface(text: appState.documentSession.text, fontSize: 14)
    // `EditorRepresentable.makeNSView`: the text binding, the dirty binding and
    // `onDocumentChanged` (→ `AppController.documentDidChange`).
    surface.onTextChanged = { newText in
      appState.documentSession.text = newText
      appState.documentSession.isDirty = true
      store.documentDidChange(appState: appState)
    }
    // `makeNSView`: the model text the editor syncs to before an undo or redo.
    surface.currentModelText = { appState.documentSession.text }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled, .closable], backing: .buffered, defer: true)
    window.contentView = surface.scrollView
    window.makeFirstResponder(surface.textView)
    XCTAssertTrue(surface.textView.undoManager === window.undoManager)
    window.undoManager?.groupsByEvent = groupsByEvent
    return Rig(
      surface: surface, window: window, appState: appState, store: store, fileURL: fileURL)
  }

  private func type(_ text: String, _ rig: Rig, at location: Int? = nil) {
    let end = location ?? rig.surface.textStorage.length
    // One undo group per call, the way one key event is one group in the app.
    // Headless there is no event to close the manager's automatic group, so the
    // rig opens and closes it explicitly (`groupsByEvent` is off, see `makeRig`).
    let manager =
      rig.surface.textView.undoManager?.groupsByEvent == false
      ? rig.surface.textView.undoManager : nil
    manager?.beginUndoGrouping()
    rig.surface.textView.setSelectedRange(NSRange(location: end, length: 0))
    rig.surface.textView.insertText(text, replacementRange: NSRange(location: end, length: 0))
    rig.surface.textView.breakUndoCoalescing()
    manager?.endUndoGrouping()
  }

  /// The Edit menu's ⌘Z / ⇧⌘Z: the action travels the responder chain from the
  /// first responder to the window, whose undo manager runs the storage's entry.
  private func send(_ action: String, _ rig: Rig) {
    XCTAssertTrue(
      rig.surface.textView.tryToPerform(Selector((action)), with: nil), "\(action) not handled")
  }

  /// One `EditorRepresentable.updateNSView` pass pushing the model down.
  private func renderPass(_ rig: Rig) {
    rig.surface.update(
      text: rig.appState.documentSession.text, fontSize: 14, syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true, asciiSafeTables: false, aiAutocompleteEnabled: false,
      findQuery: "", findBarVisible: false)
  }

  private func disk(_ rig: Rig) -> String? {
    try? String(contentsOf: rig.fileURL, encoding: .utf8)
  }

  func testUndoReachesTheModelAndAnExplicitSave() throws {
    let rig = try makeRig(autoSave: false)
    type("!", rig)
    send("undo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world")
    XCTAssertEqual(
      rig.appState.documentSession.text, "hello world", "the model kept the undone '!'")
    XCTAssertEqual(rig.surface.textView.selectedRange(), NSRange(location: 11, length: 0))
    rig.store.save(appState: rig.appState)
    XCTAssertEqual(disk(rig), "hello world")
  }

  func testUndoReachesTheAutosave() async throws {
    let rig = try makeRig(autoSave: true)
    type("!", rig)
    send("undo:", rig)

    // The autosave the keystroke scheduled fires 20 ms later and writes the model.
    let deadline = Date().addingTimeInterval(5)
    while rig.appState.documentSession.isDirty, Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertFalse(rig.appState.documentSession.isDirty, "the autosave never ran")
    XCTAssertEqual(disk(rig), "hello world")
  }

  func testRedoReachesTheModelAndAnExplicitSave() throws {
    let rig = try makeRig(autoSave: false)
    type("!", rig)
    type("?", rig, at: 0)
    send("undo:", rig)
    send("undo:", rig)
    send("redo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world!")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world!")
    rig.store.save(appState: rig.appState)
    XCTAssertEqual(disk(rig), "hello world!")
  }

  func testRedoReachesTheAutosave() async throws {
    let rig = try makeRig(autoSave: true)
    type("!", rig)
    type("?", rig, at: 0)
    send("undo:", rig)
    send("undo:", rig)
    send("redo:", rig)

    let deadline = Date().addingTimeInterval(5)
    while rig.appState.documentSession.isDirty, Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(disk(rig), "hello world!")
  }

  /// ⌘W after ⌘Z: with auto-save on the close flushes silently, so what it
  /// flushes is the model.
  func testUndoThenCloseWritesTheUndoneText() throws {
    let rig = try makeRig(autoSave: true, autosaveDelayMs: 60_000)
    type("!", rig)
    send("undo:", rig)

    XCTAssertEqual(rig.store.closeDecision(appState: rig.appState), .saveWithoutPrompting)
    XCTAssertTrue(rig.store.savePendingChangesOnClose(appState: rig.appState))
    XCTAssertEqual(disk(rig), "hello world")
  }

  /// A SwiftUI pass after ⌘Z must not put the undone text back into the editor.
  func testRenderPassAfterUndoKeepsTheUndo() throws {
    let rig = try makeRig(autoSave: false)
    type("!", rig)
    send("undo:", rig)
    renderPass(rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world")
    XCTAssertEqual(rig.surface.textView.selectedRange(), NSRange(location: 11, length: 0))
  }

  /// One undo is one model update: the sync must neither double nor loop.
  func testOneUndoIsOneModelUpdate() throws {
    let rig = try makeRig(autoSave: false)
    var updates = 0
    let wired = rig.surface.onTextChanged
    rig.surface.onTextChanged = { text in
      updates += 1
      wired?(text)
    }
    type("!", rig)
    XCTAssertEqual(updates, 1)
    send("undo:", rig)
    renderPass(rig)
    XCTAssertEqual(updates, 2)
    send("redo:", rig)
    renderPass(rig)
    XCTAssertEqual(updates, 3)
  }

  /// An undo on the same window manager that does NOT touch this editor (another
  /// field's entry) must not mark the document dirty.
  func testForeignUndoOnTheSameManagerLeavesTheModelAlone() throws {
    let rig = try makeRig(autoSave: false)
    var updates = 0
    rig.surface.onTextChanged = { _ in updates += 1 }
    let manager = try XCTUnwrap(rig.surface.textView.undoManager)
    let sentinel = NSObject()
    manager.beginUndoGrouping()
    manager.registerUndo(withTarget: sentinel) { _ in }
    manager.endUndoGrouping()
    send("undo:", rig)

    XCTAssertEqual(updates, 0)
    XCTAssertFalse(rig.appState.documentSession.isDirty)
  }

  // MARK: - Undo history across a text replacement that is not an edit

  private func switchModel(to text: String, file: URL? = nil, _ rig: Rig) {
    rig.appState.documentSession.load(
      document: DocumentRef(id: file ?? rig.fileURL), text: text)
    renderPass(rig)
  }

  /// ⌘Z after switching to another document in the same window must not replay
  /// the first document's typing onto the second one — and, now that undo
  /// reaches the model, must not save the result.
  func testUndoAfterSwitchingDocumentLeavesTheNewDocumentAlone() throws {
    let rig = try makeRig(autoSave: true)
    let other = rig.fileURL.deletingLastPathComponent().appendingPathComponent("other.md")
    try "other text here".write(to: other, atomically: true, encoding: .utf8)
    type("!", rig)
    switchModel(to: "other text here", file: other.standardizedFileURL, rig)
    XCTAssertEqual(rig.surface.textStorage.string, "other text here")

    send("undo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "other text here")
    XCTAssertEqual(rig.appState.documentSession.text, "other text here")
    XCTAssertFalse(rig.appState.documentSession.isDirty)
  }

  /// The same file reloaded after an external change: the old history no longer
  /// describes the text.
  func testUndoAfterAnExternalReloadLeavesTheReloadedTextAlone() throws {
    let rig = try makeRig(autoSave: false)
    type("!", rig)
    switchModel(to: "hello world, changed elsewhere", rig)

    send("undo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world, changed elsewhere")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world, changed elsewhere")
  }

  /// Back to the first document: its history went with the switch, so ⌘Z is a
  /// no-op rather than an undo against a buffer it no longer owns.
  func testUndoAfterReturningToTheFirstDocumentIsANoOp() throws {
    let rig = try makeRig(autoSave: false)
    let other = rig.fileURL.deletingLastPathComponent().appendingPathComponent("other.md")
    type("!", rig)
    switchModel(to: "other text here", file: other.standardizedFileURL, rig)
    switchModel(to: "hello world!", rig)

    send("undo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world!")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world!")
  }

  /// An ordinary render pass (the model echoing the editor) keeps the history.
  func testRenderPassBeforeUndoKeepsTheHistory() throws {
    let rig = try makeRig(autoSave: false)
    type("!", rig)
    renderPass(rig)
    renderPass(rig)

    send("undo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world")
  }

  // MARK: - Undo entries that do post the notification

  /// "Tidy Table Paste" registers its own undo, which goes through
  /// `didChangeText()` and posts the notification itself: still one update.
  func testTidyTablePasteUndoIsOneModelUpdate() throws {
    let rig = try makeRig(autoSave: false)
    var updates = 0
    let wired = rig.surface.onTextChanged
    rig.surface.onTextChanged = { text in
      updates += 1
      wired?(text)
    }
    rig.surface.textView.tableTidyOnPaste = true
    type("\n", rig)
    let end = rig.surface.textStorage.length
    rig.surface.textView.setSelectedRange(NSRange(location: end, length: 0))
    let pasteboard = NSPasteboard(
      name: NSPasteboard.Name("PensieveUndoModelSync-\(UUID().uuidString)"))
    pasteboard.clearContents()
    pasteboard.setString("│ a │ b │\n│ c │ d │", forType: .string)
    let manager = try XCTUnwrap(rig.surface.textView.undoManager)
    manager.beginUndoGrouping()
    XCTAssertTrue(rig.surface.textView.pasteTableIfNeeded(from: pasteboard))
    manager.endUndoGrouping()
    let pasted = rig.surface.textStorage.string
    let before = updates

    send("undo:", rig)

    XCTAssertNotEqual(rig.surface.textStorage.string, pasted)
    XCTAssertEqual(updates - before, 1, "one undo, one model update")
    XCTAssertEqual(rig.appState.documentSession.text, rig.surface.textStorage.string)
  }

  // MARK: - The app's own grouping

  /// Undo, type, undo, redo with the manager grouping by event as in the app.
  func testUndoTypeUndoRedoWithEventGrouping() throws {
    let rig = try makeRig(autoSave: false, groupsByEvent: true)
    type("!", rig)
    send("undo:", rig)
    XCTAssertEqual(rig.appState.documentSession.text, "hello world")
    type("?", rig)
    XCTAssertEqual(rig.appState.documentSession.text, "hello world?")
    send("undo:", rig)
    XCTAssertEqual(rig.surface.textStorage.string, "hello world")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world")
    send("redo:", rig)
    XCTAssertEqual(rig.surface.textStorage.string, "hello world?")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world?")
  }

  // MARK: - Undoable model edits (agent edit, preview task toggle)

  /// The rig plus a real `AppController`, wired to the editor exactly as
  /// `EditorView` wires it: the typed-change binding forgets a pending marker,
  /// the buffer replacement consumes it.
  private func makeControllerRig() throws -> (Rig, AppController) {
    let rig = try makeRig(autoSave: false)
    let support = rig.fileURL.deletingLastPathComponent()
    let bookmarks = BookmarkStore(defaults: makeEphemeralDefaults(prefix: "PensieveUndoSync"))
    let controller = AppController(
      appState: rig.appState,
      folderManager: FolderManager(
        metadataStore: WorkspaceMetadataStore(
          metadataURL: support.appendingPathComponent("workspace.json")),
        indexDatabase: IndexDatabase(
          databaseURL: support.appendingPathComponent("fm-\(UUID().uuidString).db")),
        bookmarkStore: bookmarks,
        workspaceSubstrate: WorkspaceSubstrate(
          store: WorkspaceCacheStore(
            baseDirectory: support.appendingPathComponent("WorkspaceCache", isDirectory: true)))),
      documentStore: rig.store,
      indexDatabase: IndexDatabase(databaseURL: support.appendingPathComponent("ctl.db")))
    controller.hostWindowProvider = { rig.window }
    let wired = rig.surface.onTextChanged
    rig.surface.onTextChanged = { text in
      controller.forgetUndoableModelEdit()
      wired?(text)
    }
    rig.surface.consumesUndoableTextEdit = { text in
      controller.consumeUndoableModelEdit(
        text: text, documentID: rig.appState.documentSession.askThreadID)
    }
    return (rig, controller)
  }

  private func agentEdit(_ replacement: String, _ rig: Rig, _ controller: AppController) {
    let manager = rig.surface.textView.undoManager
    manager?.beginUndoGrouping()
    XCTAssertTrue(
      controller.applyAgentDocumentEdit(
        id: rig.appState.documentSession.askThreadID,
        expected: rig.appState.documentSession.text, replacement: replacement))
    manager?.endUndoGrouping()
  }

  /// Type, toggle a task from the preview (an undoable model edit), and undo
  /// twice: the toggle comes off, then the typing. It used to stop after one —
  /// the replacement that applied the toggle had dropped the typing history.
  func testTypingHistorySurvivesAnUndoableModelEdit() throws {
    let (rig, controller) = try makeControllerRig()
    type("!", rig)
    agentEdit("hello world! [x]", rig, controller)
    renderPass(rig)
    XCTAssertEqual(rig.surface.textStorage.string, "hello world! [x]")

    send("undo:", rig)
    renderPass(rig)
    XCTAssertEqual(rig.surface.textStorage.string, "hello world!")
    send("undo:", rig)
    renderPass(rig)

    XCTAssertEqual(rig.surface.textStorage.string, "hello world")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world")
  }

  /// …and both come back with redo, in order.
  func testRedoReplaysTypingAndTheUndoableModelEdit() throws {
    let (rig, controller) = try makeControllerRig()
    type("!", rig)
    agentEdit("hello world! [x]", rig, controller)
    renderPass(rig)
    send("undo:", rig)
    renderPass(rig)
    send("undo:", rig)
    renderPass(rig)

    send("redo:", rig)
    renderPass(rig)
    XCTAssertEqual(rig.surface.textStorage.string, "hello world!")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world!")
    send("redo:", rig)
    renderPass(rig)
    XCTAssertEqual(rig.surface.textStorage.string, "hello world! [x]")
    XCTAssertEqual(rig.appState.documentSession.text, "hello world! [x]")
  }

  /// The marker belongs to that one replacement: a document switch landing
  /// before the render must still drop the history.
  func testAnUndoableModelEditFollowedBySwitchBeforeRenderDropsTheHistory() throws {
    let (rig, controller) = try makeControllerRig()
    let other = rig.fileURL.deletingLastPathComponent().appendingPathComponent("other.md")
    type("!", rig)
    agentEdit("hello world! [x]", rig, controller)
    switchModel(to: "other text here", file: other.standardizedFileURL, rig)

    send("undo:", rig)
    renderPass(rig)
    send("undo:", rig)

    XCTAssertEqual(rig.surface.textStorage.string, "other text here")
    XCTAssertEqual(rig.appState.documentSession.text, "other text here")
  }

  /// Two ⌘Z before SwiftUI gets to render between them: the second one must not
  /// replay the typing entry onto the text the first one has not yet put back.
  func testTwoUndosBeforeARenderLeaveCoherentText() throws {
    let (rig, controller) = try makeControllerRig()
    type("!", rig)
    agentEdit("hello world! [x]", rig, controller)
    renderPass(rig)

    send("undo:", rig)
    send("undo:", rig)
    renderPass(rig)

    XCTAssertEqual(rig.surface.textStorage.string, rig.appState.documentSession.text)
    XCTAssertTrue(
      ["hello world", "hello world!"].contains(rig.appState.documentSession.text),
      "two undos produced \(rig.appState.documentSession.text)")
  }

  /// A document switch whose render has not happened yet, then ⌘Z: the undo
  /// must not replay the first document's typing onto the second one.
  func testUndoAfterASwitchBeforeItsRenderLeavesTheNewDocumentAlone() throws {
    let rig = try makeRig(autoSave: false)
    let other = rig.fileURL.deletingLastPathComponent().appendingPathComponent("other.md")
    type("!", rig)
    rig.appState.documentSession.load(
      document: DocumentRef(id: other.standardizedFileURL), text: "other text here")

    send("undo:", rig)
    renderPass(rig)

    XCTAssertEqual(rig.surface.textStorage.string, "other text here")
    XCTAssertEqual(rig.appState.documentSession.text, "other text here")
  }
}
