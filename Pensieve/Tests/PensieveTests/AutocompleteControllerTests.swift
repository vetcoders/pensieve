import AppKit
import Combine
import Foundation
import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class AutocompleteControllerTests: XCTestCase {
  private func waitUntil(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    pollNanoseconds: UInt64 = 10_000_000,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) async {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while !condition() {
      if DispatchTime.now().uptimeNanoseconds >= deadline {
        XCTFail("condition timed out", file: file, line: line)
        return
      }
      try? await Task.sleep(nanoseconds: pollNanoseconds)
    }
  }

  /// Runs every block already queued on the main queue (FIFO) by queueing one
  /// more and waiting for it. The timeout bounds only a failure.
  private func drainMainQueue() async {
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { drained.fulfill() }
    await fulfillment(of: [drained], timeout: 10)
  }

  func testTypingPauseYieldsSuggestion() async {
    let engine = StubAutocompleteBackend(completionHandler: { prefix, maxTokens in
      XCTAssertEqual(prefix, "hello")
      XCTAssertEqual(maxTokens, 32)
      return " world"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 20_000_000)

    controller.textDidChange(prefix: "hello")
    XCTAssertNil(controller.suggestion)

    await waitUntil {
      controller.suggestion == " world"
    }

    XCTAssertEqual(controller.suggestion, " world")
    XCTAssertNil(controller.lastError)
  }

  func testNewKeystrokeSuppressesPriorCompletion() async {
    // Ordered by gates and conditions, not durations: the stale request is held
    // inside the provider until the fresh one has published, then released, so
    // "stale answers last" is guaranteed instead of hoped for under load.
    let staleStarted = expectation(description: "stale completion started")
    let staleGate = AsyncGate()
    let staleReturned = AttemptCounter()
    let engine = StubAutocompleteBackend(completionHandler: { prefix, _ in
      if prefix == "alpha" {
        staleStarted.fulfill()
        await staleGate.wait()
        staleReturned.increment()
        return " stale"
      }
      return " fresh"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 10_000_000)

    controller.textDidChange(prefix: "alpha")
    await fulfillment(of: [staleStarted], timeout: 10)
    controller.textDidChange(prefix: "alpha b")
    await waitUntil { controller.suggestion == " fresh" }

    await staleGate.open()
    await waitUntil { staleReturned.value == 1 }
    // Both requests OVER — the stale one included, whatever it would have done
    // on its last hop — not merely one main-queue turn later.
    await waitUntil { controller.settledRequestCount == 2 }

    XCTAssertEqual(controller.suggestion, " fresh")
    XCTAssertNotEqual(controller.suggestion, " stale")
  }

  func testNewKeystrokeCancelsPriorTaskBeforeEngineCompletes() async {
    let staleTaskGate = AsyncGate()
    let staleTaskStarted = expectation(description: "stale completion task started")
    let staleTaskObservedCancellation = expectation(
      description: "stale completion task observed cancellation")
    let engine = StubAutocompleteBackend(completionHandler: { prefix, _ in
      if prefix == "alpha" {
        staleTaskStarted.fulfill()
        await staleTaskGate.wait()
        XCTAssertTrue(Task.isCancelled)
        staleTaskObservedCancellation.fulfill()
        return " stale"
      }
      return " fresh"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 1)

    controller.textDidChange(prefix: "alpha")
    await fulfillment(of: [staleTaskStarted], timeout: 1.0)
    controller.textDidChange(prefix: "alpha b")
    await staleTaskGate.open()

    await fulfillment(of: [staleTaskObservedCancellation], timeout: 1.0)
    await waitUntil { controller.suggestion == " fresh" }

    XCTAssertEqual(controller.suggestion, " fresh")
    XCTAssertNotEqual(controller.suggestion, " stale")
  }

  func testAcceptAutocompleteInsertsSuggestionOnce() {
    let surface = makeSurface(text: "hello")
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setAutocompleteGhost(" world", at: 5)

    XCTAssertTrue(surface.acceptAutocompleteSuggestion())

    XCTAssertEqual(surface.textStorage.string, "hello world")
    XCTAssertNil(surface.textView.autocompleteGhostText)
  }

  func testOnlyAppliedSuggestionCommitsDocumentSession() async {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("AutocompleteSessionTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentAISessionStore(fileURL: root.appendingPathComponent("sessions.json"))
    let controller = AutocompleteController(
      engine: StubAutocompleteBackend(completionHandler: { _, _ in " world" }),
      debounceNanoseconds: 1,
      sessionStore: store)
    let surface = MarkdownEditorSurface(
      text: "hello",
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: true,
      documentID: "doc-accept",
      autocompleteController: controller)
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    controller.textDidChange(
      context: AutocompleteContext(beforeCursor: "hello", afterCursor: ""),
      replacementRange: NSRange(location: 5, length: 0))
    await waitUntil { controller.suggestion == " world" }
    surface.textView.setAutocompleteGhost(" world", at: 5)

    XCTAssertTrue(surface.acceptAutocompleteSuggestion())
    XCTAssertEqual(store.session(for: "doc-accept").acceptedTurns.map(\.output), [" world"])
  }

  func testDismissedSuggestionDoesNotCommitDocumentSession() async {
    let store = DocumentAISessionStore(
      fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("dismissed-\(UUID().uuidString).json"))
    let controller = AutocompleteController(
      engine: StubAutocompleteBackend(completionHandler: { _, _ in " world" }),
      debounceNanoseconds: 1,
      sessionStore: store)
    controller.configureDocument(id: "doc-dismiss")
    controller.textDidChange(
      context: AutocompleteContext(beforeCursor: "hello", afterCursor: ""),
      replacementRange: NSRange(location: 5, length: 0))
    await waitUntil { controller.suggestion == " world" }

    controller.cancel()

    XCTAssertTrue(store.session(for: "doc-dismiss").acceptedTurns.isEmpty)
  }

  func testNativeUndoRestoresExactBytesAndInvalidatesOpaqueContinuation() {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("undo-session-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = DocumentAISessionStore(fileURL: file)
    store.save(
      DocumentAISession(
        documentID: "doc-undo",
        providerFingerprint: ProviderFingerprint(
          shape: .openAIResponses,
          endpoint: "https://api.openai.com/v1/responses",
          model: "gpt-test"),
        acceptedTurns: [AcceptedAITurn(input: "hello", output: " world")],
        continuation: .openAI(previousResponseID: "resp-committed")))
    let controller = AutocompleteController(
      engine: StubAutocompleteBackend(), debounceNanoseconds: 1, sessionStore: store)
    let surface = MarkdownEditorSurface(
      text: "hello world",
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      documentID: "doc-undo",
      autocompleteController: controller)
    surface.textView.setSelectedRange(NSRange(location: 11, length: 0))

    surface.textView.insertText("!", replacementRange: NSRange(location: 11, length: 0))
    XCTAssertEqual(surface.textStorage.string, "hello world!")
    surface.textView.undoManager?.undo()

    XCTAssertEqual(surface.textStorage.string, "hello world")
    XCTAssertEqual(store.session(for: "doc-undo").continuation, .none)
  }

  /// The undo hook has to listen to the manager the editor really undoes through.
  /// `MarkdownTextView.undoManager` resolves up the responder chain to the WINDOW's
  /// manager, so a hosted editor's Cmd+Z never passes through the private
  /// `fallbackUndoManager` the surface answers with while it has no window — which
  /// is exactly what the observer used to be pinned to at `init` time. The
  /// windowless sibling test above cannot see that: there both sides are the
  /// fallback manager, so it stayed green while every real undo left the opaque
  /// continuation pointing at a document state the user had just rewound.
  func testUndoInAHostingWindowInvalidatesOpaqueContinuation() {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("undo-window-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = DocumentAISessionStore(fileURL: file)
    store.save(
      DocumentAISession(
        documentID: "doc-undo-window",
        providerFingerprint: ProviderFingerprint(
          shape: .openAIResponses,
          endpoint: "https://api.openai.com/v1/responses",
          model: "gpt-test"),
        acceptedTurns: [AcceptedAITurn(input: "hello", output: " world")],
        continuation: .openAI(previousResponseID: "resp-committed")))
    let controller = AutocompleteController(
      engine: StubAutocompleteBackend(), debounceNanoseconds: 1, sessionStore: store)
    let surface = MarkdownEditorSurface(
      text: "hello world",
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      documentID: "doc-undo-window",
      autocompleteController: controller)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: true)
    window.contentView = surface.scrollView
    window.makeFirstResponder(surface.textView)
    // The window is the undo authority once the surface is hosted; if this ever
    // stops holding, the rest of the test would be measuring the wrong manager.
    XCTAssertTrue(surface.textView.undoManager === window.undoManager)
    surface.textView.setSelectedRange(NSRange(location: 11, length: 0))

    surface.textView.insertText("!", replacementRange: NSRange(location: 11, length: 0))
    XCTAssertEqual(surface.textStorage.string, "hello world!")
    surface.textView.undoManager?.undo()

    // Asserted so the continuation check can never pass vacuously on an undo
    // that did not actually run.
    XCTAssertEqual(surface.textStorage.string, "hello world")
    XCTAssertEqual(store.session(for: "doc-undo-window").continuation, .none)
  }

  /// The routing itself, with no text edit in play: any undo on the manager this
  /// editor is attached to must reach the hook. Keeps the pin honest even if a
  /// future text-change path starts invalidating the continuation on its own and
  /// would otherwise mask a dead observer.
  func testUndoOnTheHostingWindowManagerReachesTheEditorHook() {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("undo-isolated-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = DocumentAISessionStore(fileURL: file)
    store.save(
      DocumentAISession(
        documentID: "doc-undo-isolated",
        providerFingerprint: ProviderFingerprint(
          shape: .openAIResponses,
          endpoint: "https://api.openai.com/v1/responses",
          model: "gpt-test"),
        acceptedTurns: [AcceptedAITurn(input: "hello", output: " world")],
        continuation: .openAI(previousResponseID: "resp-committed")))
    let controller = AutocompleteController(
      engine: StubAutocompleteBackend(), debounceNanoseconds: 1, sessionStore: store)
    let surface = MarkdownEditorSurface(
      text: "hello world",
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      documentID: "doc-undo-isolated",
      autocompleteController: controller)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: true)
    window.contentView = surface.scrollView
    window.makeFirstResponder(surface.textView)
    let manager = surface.textView.undoManager
    let sentinel = NSObject()
    manager?.registerUndo(withTarget: sentinel) { _ in }
    manager?.undo()

    XCTAssertEqual(store.session(for: "doc-undo-isolated").continuation, .none)
  }

  func testRewriteUsesExactSelectionAndAcceptsAsOneUndoableEdit() async {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("rewrite-session-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = DocumentAISessionStore(fileURL: file)
    let backend = RewriteStubBackend(output: "A polished sentence.")
    let controller = AutocompleteController(
      completionFactory: { backend }, debounceNanoseconds: 1, sessionStore: store)
    let surface = MarkdownEditorSurface(
      text: "A rough sentence.",
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      documentID: "doc-rewrite",
      autocompleteController: controller)
    surface.textView.setSelectedRange(NSRange(location: 0, length: 17))

    surface.applyRewriteCommand(AIRewriteCommand(action: .request(.improve)))
    await waitUntil { controller.rewritePreview != nil }
    XCTAssertEqual(backend.context?.text, "A rough sentence.")
    surface.applyRewriteCommand(AIRewriteCommand(action: .accept))

    XCTAssertEqual(surface.textStorage.string, "A polished sentence.")
    surface.textView.undoManager?.undo()
    XCTAssertEqual(surface.textStorage.string, "A rough sentence.")
    XCTAssertEqual(store.session(for: "doc-rewrite").continuation, .none)
  }

  func testSupersededRewriteFailureCannotDisableCancellationOfCurrentRewrite() async {
    let backend = SuspendedRewriteBackend()
    let controller = AutocompleteController(completionFactory: { backend })
    func request(_ text: String) {
      controller.requestRewrite(
        context: RewriteContext(
          text: text, rangeLocation: 0, rangeLength: text.utf16.count, documentRevision: 0),
        intent: .improve)
    }
    request("old")
    await backend.waitForRequest("old")
    request("current")
    await backend.waitForRequest("current")

    let staleError = expectation(description: "superseded failure must not reach the UI")
    staleError.isInverted = true
    let subscription = controller.$lastError.compactMap { $0 }.sink { _ in staleError.fulfill() }
    await backend.fail("old")
    await fulfillment(of: [staleError], timeout: 0.15)
    subscription.cancel()

    controller.cancelRewrite()
    await backend.succeed("current")
    let cancelled = await backend.waitForReturn("current")
    XCTAssertTrue(cancelled, "the current task must still be reachable by Cancel")
    // Drain publication after the controlled backend returns.
    await nonCancellableSleep(nanoseconds: 30_000_000)
    XCTAssertNil(controller.rewritePreview, "Cancel must not resurrect a late rewrite")
    XCTAssertNil(controller.lastError)
  }

  func testLateRewriteFailureCannotPublishIntoAnotherDocument() async {
    let backend = SuspendedRewriteBackend()
    let controller = AutocompleteController(completionFactory: { backend })
    controller.configureDocument(id: "first")
    controller.requestRewrite(
      context: RewriteContext(text: "first", rangeLocation: 0, rangeLength: 5, documentRevision: 0),
      intent: .improve)
    await backend.waitForRequest("first")
    controller.configureDocument(id: "second")

    let staleError = expectation(description: "previous document must not publish an error")
    staleError.isInverted = true
    let subscription = controller.$lastError.compactMap { $0 }.sink { _ in staleError.fulfill() }
    await backend.fail("first")
    await fulfillment(of: [staleError], timeout: 0.15)
    subscription.cancel()
    XCTAssertNil(controller.lastError)
    XCTAssertNil(controller.rewritePreview)
  }

  func testCurrentRewriteFailureStillReportsItsError() async {
    let backend = SuspendedRewriteBackend()
    let controller = AutocompleteController(completionFactory: { backend })
    controller.requestRewrite(
      context: RewriteContext(
        text: "current", rangeLocation: 0, rangeLength: 7, documentRevision: 0),
      intent: .improve)
    await backend.waitForRequest("current")
    await backend.fail("current")
    await waitUntil { controller.lastError != nil }
    XCTAssertNil(controller.rewritePreview)
  }

  func testRewriteWithoutSelectionUsesCurrentParagraphAndRefusesStaleRange() async {
    let backend = RewriteStubBackend(output: "Rewritten second paragraph.")
    let controller = AutocompleteController(
      completionFactory: { backend }, debounceNanoseconds: 1)
    let original = "First paragraph.\nSecond paragraph.\nThird paragraph."
    let surface = MarkdownEditorSurface(
      text: original,
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      documentID: "doc-stale-rewrite",
      autocompleteController: controller)
    surface.textView.setSelectedRange(NSRange(location: 20, length: 0))
    surface.applyRewriteCommand(AIRewriteCommand(action: .request(.improve)))
    await waitUntil { controller.rewritePreview != nil }
    XCTAssertEqual(backend.context?.text, "Second paragraph.")

    surface.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
    surface.applyRewriteCommand(AIRewriteCommand(action: .accept))

    XCTAssertEqual(surface.textStorage.string, "X" + original)
    XCTAssertNil(controller.rewritePreview)
  }

  func testDismissAutocompleteDoesNotMutateTextStorage() {
    let surface = makeSurface(text: "hello")
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setAutocompleteGhost(" world", at: 5)

    XCTAssertTrue(surface.dismissAutocompleteSuggestion())

    XCTAssertEqual(surface.textStorage.string, "hello")
    XCTAssertNil(surface.textView.autocompleteGhostText)
  }

  /// Regression (Maciej, 2026-11-19): the ghost was drawn in large bold type
  /// because it took `NSTextView.font`, which reports the face of the first
  /// character — a heading on most notes. The ghost must wear the face of the
  /// text it continues.
  func testAutocompleteGhostWearsTheFaceOfTheTextItContinues() throws {
    let text = "# Heading\n\nbody text"
    let surface = makeSurface(text: text)
    let storage = surface.textStorage
    let bodyEnd = (text as NSString).length
    let headingEnd = ("# Heading" as NSString).length

    let headingFace = try XCTUnwrap(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
    let bodyFace = try XCTUnwrap(
      storage.attribute(.font, at: bodyEnd - 1, effectiveRange: nil) as? NSFont)
    XCTAssertNotEqual(
      headingFace.fontName, bodyFace.fontName,
      "precondition: highlighting must give the heading a different face than the body")

    surface.textView.setSelectedRange(NSRange(location: bodyEnd, length: 0))
    surface.textView.setAutocompleteGhost(" continues", at: bodyEnd)
    let bodyGhost = try XCTUnwrap(surface.textView.autocompleteGhostFont)
    XCTAssertEqual(bodyGhost.pointSize, bodyFace.pointSize)
    XCTAssertEqual(bodyGhost.fontName, bodyFace.fontName)

    surface.textView.setSelectedRange(NSRange(location: headingEnd, length: 0))
    surface.textView.setAutocompleteGhost(" continues", at: headingEnd)
    let headingGhost = try XCTUnwrap(surface.textView.autocompleteGhostFont)
    XCTAssertEqual(headingGhost.pointSize, headingFace.pointSize)
    XCTAssertEqual(headingGhost.fontName, headingFace.fontName)
  }

  func testInvalidateAutocompleteClearsGhostOnly() {
    let surface = makeSurface(text: "hello")
    surface.textView.setAutocompleteGhost(" world", at: 5)

    surface.invalidateAutocomplete()

    XCTAssertEqual(surface.textStorage.string, "hello")
    XCTAssertFalse(surface.textView.hasAutocompleteGhost)
  }

  func testStaleAutocompleteAnchorDoesNotInsertAfterCaretMove() {
    let surface = makeSurface(text: "hello")
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setAutocompleteGhost(" world", at: 5)
    surface.textView.setSelectedRange(NSRange(location: 0, length: 0))

    XCTAssertFalse(surface.acceptAutocompleteSuggestion())

    XCTAssertEqual(surface.textStorage.string, "hello")
    XCTAssertFalse(surface.textView.hasAutocompleteGhost)
  }

  func testEditInvalidatesAutocompleteAndPreventsStaleInsert() {
    let surface = makeSurface(text: "hello")
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setAutocompleteGhost(" world", at: 5)

    XCTAssertTrue(surface.textView.insertTextAtSelection("!"))
    XCTAssertFalse(surface.acceptAutocompleteSuggestion())

    XCTAssertEqual(surface.textStorage.string, "hello!")
    XCTAssertFalse(surface.textView.hasAutocompleteGhost)
  }

  func testDefaultControllerWithoutEngineSurfacesUnavailableError() {
    let controller = AutocompleteController(debounceNanoseconds: 1)

    controller.textDidChange(prefix: "hello")

    XCTAssertNil(controller.suggestion)
    XCTAssertEqual(controller.lastError, AutocompleteController.engineUnavailableMessage)
  }

  func testEngineFactoryIsInvokedLazilyAndOnce() async {
    let factoryCalls = AttemptCounter()
    let controller = AutocompleteController(
      completionFactory: {
        factoryCalls.increment()
        return StubAutocompleteBackend(completionHandler: { _, _ in " world" })
      },
      debounceNanoseconds: 10_000_000)

    XCTAssertEqual(factoryCalls.value, 0, "the factory must not run at construction time")

    controller.textDidChange(prefix: "hello")
    await waitUntil { controller.suggestion == " world" }
    XCTAssertEqual(controller.suggestion, " world")

    controller.textDidChange(prefix: "hello w")
    await waitUntil { factoryCalls.value == 1 }

    XCTAssertEqual(factoryCalls.value, 1, "the resolved engine must be cached across requests")
  }

  func testProductionDefaultSurfaceHasEngineSource() {
    // Guards the EditorView wiring: the default MarkdownEditorSurface (the
    // production path through EditorRepresentable.makeNSView) must own a
    // controller with a configured backend factory.
    let surface = MarkdownEditorSurface(text: "hello", fontSize: 14)
    XCTAssertTrue(surface.autocompleteController.hasEngineSource)
  }

  func testTypedUnavailableLatchesAcrossKeystrokes() async {
    let attempts = AttemptCounter()
    let unavailable = AIModelError.modelError(
      msg: "completion LLM unavailable: set LLM_ENDPOINT, LLM_ASSISTIVE_ENDPOINT, "
        + "or LLM_FORMATTING_ENDPOINT")
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      attempts.increment()
      throw unavailable
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 10_000_000)

    controller.textDidChange(prefix: "hello")
    await waitUntil {
      attempts.value == 1
        && controller.lastError == AutocompleteController.completionProviderUnavailableMessage
    }

    XCTAssertEqual(attempts.value, 1)
    XCTAssertEqual(
      controller.lastError, AutocompleteController.completionProviderUnavailableMessage)

    controller.textDidChange(prefix: "hello a")
    try? await Task.sleep(nanoseconds: 80_000_000)

    XCTAssertEqual(
      attempts.value, 1, "typed unavailable must not be retried per keystroke")
    XCTAssertEqual(
      controller.lastError, AutocompleteController.completionProviderUnavailableMessage)
    XCTAssertNil(controller.suggestion)
  }

  func testTransientCompletionErrorDoesNotLatch() async {
    let attempts = AttemptCounter()
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      attempts.increment()
      throw AIModelError.modelError(msg: "completion request failed: connection reset")
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 10_000_000)

    // Both waits are conditions, not durations. The failure being pinned here is
    // a LATCH — a state that never arrives — so waiting on the state itself is
    // the honest test: a fixed sleep only asks whether this machine was fast
    // enough, and the reported error travels a debounce, a detached task and a
    // `MainActor` hop before it lands. Measured: this test is green locally and
    // was the one that timed out on a loaded CI runner.
    controller.textDidChange(prefix: "hello")
    await waitUntil { controller.lastError != nil }
    XCTAssertEqual(controller.lastError, "AI autocomplete failed: connection reset")

    controller.textDidChange(prefix: "hello a")
    await waitUntil { attempts.value == 2 }

    XCTAssertEqual(
      attempts.value, 2,
      "a transient failure must not kill autocomplete; the debounce is the storm guard")
  }

  func testCancelResetsUnavailableLatch() async {
    let attempts = AttemptCounter()
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      attempts.increment()
      throw AIModelError.modelError(msg: "completion LLM unavailable: set LLM_ENDPOINT")
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 10_000_000)

    // Condition waits, not durations (see testTransientCompletionErrorDoesNotLatch).
    // The latch must have landed before cancel(): a cancel racing the in-flight
    // error is discarded by the request guard, leaving the latch unarmed and
    // the retry path untested.
    controller.textDidChange(prefix: "hello")
    await waitUntil {
      attempts.value == 1
        && controller.lastError == AutocompleteController.completionProviderUnavailableMessage
    }
    XCTAssertEqual(attempts.value, 1)

    controller.cancel()
    XCTAssertNil(controller.lastError)
    controller.textDidChange(prefix: "hello again")
    await waitUntil {
      attempts.value == 2
        && controller.lastError == AutocompleteController.completionProviderUnavailableMessage
    }

    XCTAssertEqual(attempts.value, 2, "cancel() must re-open the deliberate retry path")
  }

  func testCancelIgnoresUnavailableErrorFromCancelledRequest() async {
    let attempts = AttemptCounter()
    let firstRequestStarted = expectation(description: "first request reached the engine")
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      attempts.increment()
      if attempts.value == 1 {
        firstRequestStarted.fulfill()
        await nonCancellableSleep(nanoseconds: 100_000_000)
        throw AIModelError.modelError(
          msg: "completion LLM unavailable: set LLM_ENDPOINT")
      }
      return " fresh"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 1)

    controller.textDidChange(prefix: "hello")
    await fulfillment(of: [firstRequestStarted], timeout: 1.0)
    controller.cancel()
    try? await Task.sleep(nanoseconds: 150_000_000)

    XCTAssertNil(
      controller.lastError,
      "a cancelled request must not restore an error or unavailable latch")

    controller.textDidChange(prefix: "hello again")
    await waitUntil {
      controller.suggestion == " fresh"
    }

    XCTAssertEqual(attempts.value, 2, "cancel() must keep the explicit retry path open")
  }

  func testControllerDeinitCancelsInFlightRequest() async {
    let requestStarted = expectation(description: "request reached the engine")
    let requestCancelled = expectation(description: "deinit cancelled the request")
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      requestStarted.fulfill()
      do {
        try await Task.sleep(nanoseconds: 10_000_000_000)
        return " should not complete"
      } catch is CancellationError {
        requestCancelled.fulfill()
        throw CancellationError()
      }
    })
    var controller: AutocompleteController? = AutocompleteController(
      engine: engine, debounceNanoseconds: 1)
    weak let weakController = controller

    controller?.textDidChange(prefix: "hello")
    await fulfillment(of: [requestStarted], timeout: 1.0)
    controller = nil

    await fulfillment(of: [requestCancelled], timeout: 1.0)
    XCTAssertNil(weakController, "the completion task must not retain its controller")
  }

  func testCompositionCancelsInFlightRequestAndSuppressesProviderState() async {
    let attempts = AttemptCounter()
    let firstRequestStarted = expectation(description: "first request reached the engine")
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      attempts.increment()
      if attempts.value == 1 {
        firstRequestStarted.fulfill()
        await nonCancellableSleep(nanoseconds: 100_000_000)
        return " stale"
      }
      return " fresh"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 1)

    controller.textDidChange(prefix: "hello")
    await fulfillment(of: [firstRequestStarted], timeout: 1.0)
    controller.textDidChange(prefix: "helloに", isComposing: true)
    try? await Task.sleep(nanoseconds: 150_000_000)

    XCTAssertNil(controller.suggestion)
    XCTAssertNil(controller.lastError)
    XCTAssertEqual(attempts.value, 1, "composition updates must not reach the provider")

    controller.textDidChange(prefix: "hello日本")
    await waitUntil {
      controller.suggestion == " fresh"
    }
    XCTAssertEqual(attempts.value, 2)
  }

  func testInitEnabledFlagSurvivesToTypingPath() async {
    // The trailing update() inside init defaults aiAutocompleteEnabled to
    // false; before the pass-through fix it silently disabled autocomplete on
    // every surface built with init(aiAutocompleteEnabled: true).
    let attempts = AttemptCounter()
    let surface = MarkdownEditorSurface(
      text: "hello",
      fontSize: 14,
      aiAutocompleteEnabled: true,
      autocompleteController: AutocompleteController(
        engine: StubAutocompleteBackend(completionHandler: { _, _ in
          attempts.increment()
          return " world"
        }),
        debounceNanoseconds: 1
      )
    )
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textDidChange(
      Notification(name: NSText.didChangeNotification, object: surface.textView))

    for _ in 0..<200 where attempts.value == 0 {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(
      attempts.value, 1,
      "init(aiAutocompleteEnabled: true) must survive the trailing update() defaults")
  }

  func testMarkedTextSuppressesCompletionRequest() async {
    // IME composition must not fire LLM requests: textDidChange fires per
    // candidate update, and half-composed characters are not a prompt.
    let attempts = AttemptCounter()
    let surface = MarkdownEditorSurface(
      text: "hello",
      fontSize: 14,
      aiAutocompleteEnabled: true,
      autocompleteController: AutocompleteController(
        engine: StubAutocompleteBackend(completionHandler: { _, _ in
          attempts.increment()
          return " world"
        }),
        debounceNanoseconds: 1
      )
    )
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setMarkedText(
      "に", selectedRange: NSRange(location: 0, length: 1),
      replacementRange: NSRange(location: 5, length: 0))
    XCTAssertTrue(surface.textView.hasMarkedText())

    surface.textDidChange(
      Notification(name: NSText.didChangeNotification, object: surface.textView))
    try? await Task.sleep(nanoseconds: 100_000_000)

    XCTAssertEqual(attempts.value, 0, "composition keystrokes must not reach the engine")
    XCTAssertFalse(surface.textView.hasAutocompleteGhost)
  }

  func testSuggestionArrivingMidCompositionDoesNotRenderGhost() async {
    // Models a completion that slips past the request-side marked-text skip
    // (fired straight at the controller): when it publishes while composition
    // is active and the selection has been stable since the capture, the
    // render path itself must refuse to paint a ghost into the marked range.
    let surface = MarkdownEditorSurface(
      text: "hello",
      fontSize: 14,
      aiAutocompleteEnabled: true,
      autocompleteController: AutocompleteController(
        engine: StubAutocompleteBackend(completionHandler: { _, _ in " world" }),
        debounceNanoseconds: 1
      )
    )
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    // Caret AFTER the composed character (zero-length selection): the render
    // path's selection-length guard must not be what saves us here.
    surface.textView.setMarkedText(
      "に", selectedRange: NSRange(location: 1, length: 0),
      replacementRange: NSRange(location: 5, length: 0))
    XCTAssertTrue(surface.textView.hasMarkedText())
    XCTAssertEqual(surface.textView.selectedRange().length, 0)

    // The request is OVER (its last main-actor hop has run), then drain twice:
    // the ghost render is two main-queue hops after the publication — the
    // `.receive(on: .main)` sink, which queues `scheduleAutocompleteRender`'s own
    // `main.async`. Each drain runs everything queued before it, so the second
    // one runs the render block the first one let the sink enqueue.
    surface.autocompleteController.textDidChange(prefix: "hello")
    await waitUntil { surface.autocompleteController.settledRequestCount == 1 }
    await drainMainQueue()
    await drainMainQueue()

    XCTAssertEqual(surface.autocompleteController.suggestion, " world")
    XCTAssertFalse(
      surface.textView.hasAutocompleteGhost,
      "a ghost must never render inside an active IME composition")
  }

  func testAcceptRefusedDuringComposition() {
    let surface = makeSurface(text: "hello")
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setAutocompleteGhost(" world", at: 5)
    surface.textView.setMarkedText(
      "に", selectedRange: NSRange(location: 0, length: 1),
      replacementRange: NSRange(location: 5, length: 0))
    XCTAssertTrue(surface.textView.hasMarkedText())

    XCTAssertFalse(surface.acceptAutocompleteSuggestion())

    XCTAssertFalse(surface.textStorage.string.contains("world"))
    XCTAssertFalse(surface.textView.hasAutocompleteGhost)
  }

  func testBoundedAutocompletePrefixCapsTail() {
    let cap = MarkdownEditorSurface.autocompletePrefixMaxUTF16
    let text = String(repeating: "a", count: cap + 1000) as NSString

    let bounded = MarkdownEditorSurface.boundedAutocompletePrefix(text, caret: text.length)
    XCTAssertEqual(bounded.utf16.count, cap)
    XCTAssertTrue(bounded.allSatisfy { $0 == "a" })

    // Short documents pass through untouched.
    let short = "hello" as NSString
    XCTAssertEqual(MarkdownEditorSurface.boundedAutocompletePrefix(short, caret: 5), "hello")
    // Caret clamped into bounds.
    XCTAssertEqual(MarkdownEditorSurface.boundedAutocompletePrefix(short, caret: 99), "hello")
  }

  func testBoundedAutocompletePrefixNeverSplitsSurrogatePair() {
    let cap = MarkdownEditorSurface.autocompletePrefixMaxUTF16
    // Layout: cap UTF-16 units of emoji, one 'x', then 10 more emoji.
    // caret-at-end puts the raw window start at an ODD offset inside the
    // leading emoji run — mid-surrogate-pair without the boundary snap.
    let text =
      (String(repeating: "😀", count: cap / 2) + "x"
      + String(repeating: "😀", count: 10)) as NSString
    let caret = text.length

    let bounded = MarkdownEditorSurface.boundedAutocompletePrefix(text, caret: caret)

    XCTAssertLessThanOrEqual(bounded.utf16.count, cap + 1)
    XCTAssertTrue(bounded.hasPrefix("😀"), "window start must snap to a composed boundary")
    XCTAssertTrue(bounded.hasSuffix("😀"))
  }

  func testBoundedAutocompleteContextPreservesBothSidesOfCaret() {
    let text = "Przed kursorem?Po kursorze." as NSString
    let caret = ("Przed kursorem?" as NSString).length

    let context = MarkdownEditorSurface.boundedAutocompleteContext(
      text, caret: caret, beforeMaxUTF16: 9, afterMaxUTF16: 11)

    XCTAssertEqual(context.beforeCursor, "kursorem?")
    XCTAssertEqual(context.afterCursor, "Po kursorze")
  }

  func testBoundedAutocompleteContextDoesNotSplitSuffixEmoji() {
    let text = "start😀middle" as NSString
    let caret = ("start" as NSString).length

    let context = MarkdownEditorSurface.boundedAutocompleteContext(
      text, caret: caret, beforeMaxUTF16: 20, afterMaxUTF16: 1)

    XCTAssertEqual(context.beforeCursor, "start")
    XCTAssertEqual(context.afterCursor, "😀")
  }

  func testTypingPathSendsBoundedPrefix() async {
    let cap = MarkdownEditorSurface.autocompletePrefixMaxUTF16
    let capturedLength = AttemptCounter()
    let surface = MarkdownEditorSurface(
      text: String(repeating: "a", count: cap + 2000),
      fontSize: 14,
      aiAutocompleteEnabled: true,
      autocompleteController: AutocompleteController(
        engine: StubAutocompleteBackend(completionHandler: { prefix, _ in
          capturedLength.record(prefix.utf16.count)
          return " world"
        }),
        debounceNanoseconds: 1
      )
    )
    surface.textView.setSelectedRange(NSRange(location: cap + 2000, length: 0))
    surface.textDidChange(
      Notification(name: NSText.didChangeNotification, object: surface.textView))

    for _ in 0..<200 where capturedLength.value == 0 {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(
      capturedLength.value, cap,
      "the live typing path must cap the prompt payload at the prefix window")
  }

  func testOnlyPlainTabAcceptsAutocomplete() {
    // Shift-Tab is backtab (outdent / focus navigation); Ctrl/Option/Command
    // chords carry their own meanings. None of them may swallow a visible
    // ghost and insert text the user asked nothing about.
    XCTAssertTrue(
      MarkdownTextView.isAutocompleteAcceptKeyEvent(keyCode: 48, modifierFlags: []))
    // Caps Lock / device-state bits do not change what Tab means.
    XCTAssertTrue(
      MarkdownTextView.isAutocompleteAcceptKeyEvent(keyCode: 48, modifierFlags: [.capsLock]))
    for chord: NSEvent.ModifierFlags in [.shift, .control, .option, .command, [.shift, .option]] {
      XCTAssertFalse(
        MarkdownTextView.isAutocompleteAcceptKeyEvent(keyCode: 48, modifierFlags: chord),
        "Tab + \(chord) must not accept the ghost")
    }
    // Any other key is never the accept chord, ghost or not.
    XCTAssertFalse(MarkdownTextView.isAutocompleteAcceptKeyEvent(keyCode: 36, modifierFlags: []))
  }

  func testShiftTabKeyDownDoesNotInsertGhost() {
    let surface = makeSurface(text: "hello")
    surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    surface.textView.setAutocompleteGhost(" world", at: 5)

    guard
      let backtab = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
        windowNumber: 0, context: nil, characters: "\u{19}",
        charactersIgnoringModifiers: "\u{9}", isARepeat: false, keyCode: 48)
    else {
      XCTFail("could not synthesize a Shift-Tab key event")
      return
    }
    surface.textView.keyDown(with: backtab)

    // The chord falls through to AppKit (which may handle it natively); the
    // contract under test is that the ghost suggestion is NOT inserted.
    XCTAssertFalse(surface.textStorage.string.contains("world"))
  }

  func testMultilineCompletionIsCappedAtFirstLine() {
    // The ghost renderer is a single-line field at the caret: what it shows
    // must be exactly what accept inserts, so the published suggestion stops
    // at the first non-empty line.
    XCTAssertEqual(
      AutocompleteController.singleLineSuggestion(from: " world\nand more\nlines"), " world")
    XCTAssertEqual(
      AutocompleteController.singleLineSuggestion(from: "\n\nlate start\ntail"), "late start")
    XCTAssertEqual(
      AutocompleteController.singleLineSuggestion(from: " \t\n  useful continuation\ntail"),
      "  useful continuation")
    XCTAssertEqual(AutocompleteController.singleLineSuggestion(from: " world"), " world")
    XCTAssertEqual(AutocompleteController.singleLineSuggestion(from: "hello\n"), "hello")
    XCTAssertNil(AutocompleteController.singleLineSuggestion(from: "\n\n"))
    XCTAssertNil(AutocompleteController.singleLineSuggestion(from: " \t\n  \n"))
    XCTAssertNil(AutocompleteController.singleLineSuggestion(from: ""))
  }

  func testUnavailableErrorsUseProviderWordingWithoutKernelDetails() async {
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      throw AIModelError.modelError(
        msg: "completion LLM unavailable: set LLM_ENDPOINT or LLM_ASSISTIVE_ENDPOINT")
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 1)

    controller.textDidChange(prefix: "hello")
    await waitUntil {
      controller.lastError != nil
    }

    XCTAssertEqual(
      controller.lastError, AutocompleteController.completionProviderUnavailableMessage)
    XCTAssertFalse(controller.lastError?.localizedCaseInsensitiveContains("vista") == true)
    XCTAssertFalse(controller.lastError?.contains("LLM_ENDPOINT") == true)
  }

  func testEditorSurfacePublishesAutocompleteFailureToProductStatusSink() async {
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      throw AIModelError.modelError(msg: "completion request failed: provider offline")
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 1)
    let surface = MarkdownEditorSurface(
      text: "hello",
      fontSize: 14,
      aiAutocompleteEnabled: true,
      autocompleteController: controller
    )
    var observedError: String?
    surface.onAutocompleteErrorChanged = { observedError = $0 }

    controller.textDidChange(prefix: "hello")
    await waitUntil { observedError != nil }

    XCTAssertEqual(observedError, "AI autocomplete failed: provider offline")
  }

  func testMultilineCompletionPublishesOnlyFirstLine() async {
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      " world\nnever shown by the single-line ghost"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 10_000_000)

    // Wait for the publication itself, not a duration: the suggestion travels a
    // debounce, a detached task and a `MainActor` hop, so a fixed 100 ms only
    // asked how loaded the machine was (CI run 31791442752 read `nil` here).
    controller.textDidChange(prefix: "hello")
    await waitUntil { controller.suggestion != nil }

    XCTAssertEqual(controller.suggestion, " world")
  }

  func testAIAutocompleteSettingDefaultsOffAndPersists() {
    let defaults = makeEphemeralDefaults(prefix: "AutocompleteControllerTests")

    let model = DocumentWindowModel(defaults: defaults)
    XCTAssertFalse(model.aiAutocompleteEnabled)

    model.aiAutocompleteEnabled = true
    let reloaded = DocumentWindowModel(defaults: defaults)
    XCTAssertTrue(reloaded.aiAutocompleteEnabled)
  }

  func testOAuthAccountSelectionClearsUnavailableLatchAndCompletesWithoutAPIKey() async {
    let env = MutableAutocompleteTestEnvironment()
    let suite = "pensieve.tests.autocomplete-oauth.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let runtime = AIProviderRuntime(
      environment: env,
      laneChoiceSuiteName: suite
    ) { request in
      let data = Data(
        #"{"id":"resp_grok","status":"completed","output_text":" from oauth"}"#.utf8)
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
      return (data, response)
    }
    let controller = AutocompleteController(
      completionFactory: { runtime },
      debounceNanoseconds: 1)

    controller.textDidChange(prefix: "hello")
    await waitUntil {
      controller.lastError == AutocompleteController.completionProviderUnavailableMessage
    }

    try? env.setValue(
      #"{"provider":"xai-responses","access_token":"grok-tok"}"#,
      forKey: "LLM_XAI_ACCOUNT_TOKENS")
    NotificationCenter.default.post(name: .completionProviderSettingsDidChange, object: nil)
    await waitUntil { controller.lastError == nil }

    controller.textDidChange(prefix: "hello again")
    await waitUntil { controller.suggestion == " from oauth" }
    XCTAssertEqual(controller.suggestion, " from oauth")
    XCTAssertNil(controller.lastError)
  }
}

private final class MutableAutocompleteTestEnvironment: ProviderEnvironmentManaging {
  private let values = Mutex<[String: String]>([:])
  func value(forKey key: String) -> String? { values.withLock { $0[key] } }
  func setValue(_ value: String, forKey key: String) throws {
    values.withLock { $0[key] = value }
  }
  func removeValue(forKey key: String) throws {
    _ = values.withLock { $0.removeValue(forKey: key) }
  }
}

private final class AttemptCounter: Sendable {
  private struct State: Sendable {
    var count = 0
  }
  private let state = Mutex(State())

  func increment() {
    state.withLock { state in
      state.count += 1
    }
  }

  func record(_ newValue: Int) {
    state.withLock { state in
      state.count = newValue
    }
  }

  var value: Int {
    return state.withLock { state in
      return state.count
    }
  }
}

private func nonCancellableSleep(nanoseconds: UInt64) async {
  await withCheckedContinuation { continuation in
    DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) {
      continuation.resume()
    }
  }
}

private actor AsyncGate {
  private var continuation: CheckedContinuation<Void, Never>?
  private var isOpen = false

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { continuation in
      self.continuation = continuation
    }
  }

  func open() {
    isOpen = true
    continuation?.resume()
    continuation = nil
  }
}

private actor SuspendedRewriteBackend: AutocompleteCompleting, AIRewriting {
  private struct Pending {
    let context: RewriteContext
    let session: DocumentAISession
    let continuation: CheckedContinuation<AICandidate, Error>
  }
  private var pending: [String: Pending] = [:]
  private var returned: [String: Bool] = [:]

  func complete(context: AutocompleteContext, maxTokens: UInt32) async throws -> String { "" }

  func rewrite(context: RewriteContext, intent: RewriteIntent, session: DocumentAISession)
    async throws -> AICandidate
  {
    defer { returned[context.text] = Task.isCancelled }
    return try await withCheckedThrowingContinuation { continuation in
      pending[context.text] = Pending(
        context: context, session: session, continuation: continuation)
    }
  }

  func waitForRequest(_ text: String) async {
    for _ in 0..<1000 {
      if pending[text] != nil { return }
      try? await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("rewrite request did not start: \(text)")
  }

  func waitForReturn(_ text: String) async -> Bool {
    for _ in 0..<1000 {
      if let cancelled = returned[text] { return cancelled }
      try? await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("rewrite request did not return: \(text)")
    return false
  }

  func fail(_ text: String) {
    pending.removeValue(forKey: text)?.continuation.resume(
      throwing: URLError(.networkConnectionLost))
  }

  func succeed(_ text: String) {
    guard let request = pending.removeValue(forKey: text) else { return }
    request.continuation.resume(
      returning: AICandidate(
        documentID: request.session.documentID, text: "rewritten \(text)", providerInput: text,
        providerFingerprint: ProviderFingerprint(
          shape: .openAIResponses, endpoint: "injected", model: "injected"),
        pendingContinuation: .none, invalidatedOpaqueContinuation: false,
        documentRevision: request.context.documentRevision,
        replacementRange: NSRange(
          location: request.context.rangeLocation, length: request.context.rangeLength)))
  }
}

private final class RewriteStubBackend: AutocompleteCompleting, AIRewriting, Sendable {
  private struct State: Sendable {
    var storedContext: RewriteContext? = nil
  }
  private let state = Mutex(State())
  private let output: String

  init(output: String) {
    self.output = output
  }

  func complete(context: AutocompleteContext, maxTokens: UInt32) async throws -> String {
    output
  }

  func rewrite(
    context: RewriteContext,
    intent: RewriteIntent,
    session: DocumentAISession
  ) async throws -> AICandidate {
    state.withLock { state in
      state.storedContext = context
    }
    return AICandidate(
      documentID: session.documentID,
      text: output,
      providerInput: context.text,
      providerFingerprint: ProviderFingerprint(
        shape: .openAIResponses, endpoint: "https://rewrite.test/v1/responses", model: "test"),
      pendingContinuation: .openAI(previousResponseID: "resp-rewrite"),
      invalidatedOpaqueContinuation: false,
      documentRevision: context.documentRevision,
      replacementRange: NSRange(location: context.rangeLocation, length: context.rangeLength))
  }

  var context: RewriteContext? {
    state.withLock { state in state.storedContext }
  }
}

@MainActor
private func makeSurface(text: String) -> MarkdownEditorSurface {
  MarkdownEditorSurface(
    text: text,
    fontSize: 14,
    syntaxHighlightingEnabled: true,
    tableTidyOnPaste: true,
    asciiSafeTables: false,
    aiAutocompleteEnabled: true,
    autocompleteController: AutocompleteController(
      engine: StubAutocompleteBackend(),
      debounceNanoseconds: 1
    )
  )
}
