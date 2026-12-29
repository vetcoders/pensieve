import AppKit
import SwiftUI
import XCTest

@testable import Pensieve

@MainActor
final class AskUXMaximumTests: XCTestCase {
  // MARK: - U3: Jump to latest lives OUTSIDE ScrollView on the viewport container

  func testJumpToLatestAnchorsToViewportOutsideScrollContent() throws {
    let model = AskConversationModel(clock: { 0 })
    let turns = (0..<40).map { index in
      AskTurn(
        role: index.isMultiple(of: 2) ? .user : .assistant,
        text: "Message \(index)\n" + String(repeating: "Line of transcript content.\n", count: 4))
    }
    model.observe(turns: turns)
    model.userScrollBegan()
    model.userScrollEnded(isAtLiveEdge: false)
    XCTAssertTrue(model.snapshot.showsJumpToLatest)

    let themeManager = ThemeManager(defaults: makeEphemeralDefaults(prefix: "ask-jump-viewport"))
    // 1. AskTranscriptView itself must NOT render a Jump to latest overlay anymore.
    let transcriptOnly = NSHostingView(
      rootView: AskTranscriptView(
        snapshot: model.snapshot,
        tokens: themeManager.skin.tokens,
        containerWidth: 500
      ))
    transcriptOnly.frame = CGRect(x: 0, y: 0, width: 500, height: 300)
    transcriptOnly.layoutSubtreeIfNeeded()
    XCTAssertNil(
      findView(in: transcriptOnly, identifier: "pensieve.ask.jumpToLatest"),
      "Jump to latest must not live on the scrolling AskTranscriptView")

    // 2. AskConversationTranscript overlays Jump to latest on the ScrollView viewport
    //    (anchored inside the 280pt viewport even while the transcript content overflows).
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 280),
      styleMask: [.titled],
      backing: .buffered,
      defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    var reportedJumpFrame: CGRect?
    let viewport = NSHostingView(
      rootView: AskConversationTranscript(
        model: model,
        error: nil,
        providerError: nil,
        activity: nil,
        identifierPrefix: "pensieve.ask",
        onJumpOverlayFrame: { frame in
          reportedJumpFrame = frame
        }
      )
      .environmentObject(themeManager))
    viewport.sizingOptions = []
    viewport.frame = CGRect(x: 0, y: 0, width: 520, height: 280)
    window.contentView = viewport
    window.setContentSize(NSSize(width: 520, height: 280))
    viewport.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    viewport.layoutSubtreeIfNeeded()

    let viewportHeight = viewport.bounds.height
    let jumpFrame = try XCTUnwrap(
      reportedJumpFrame,
      "Jump to latest overlay must mount and report live viewport geometry when follow is paused")
    XCTAssertGreaterThan(jumpFrame.width, 40)
    XCTAssertGreaterThan(jumpFrame.height, 15)
    XCTAssertGreaterThanOrEqual(jumpFrame.minY, 0)
    XCTAssertLessThanOrEqual(
      jumpFrame.maxY, viewportHeight,
      "Jump to latest must stay anchored inside the visible viewport (\(viewportHeight)), not below the scroll content"
    )
    XCTAssertGreaterThan(
      jumpFrame.maxY, viewportHeight * 0.5,
      "Jump to latest must anchor near the bottom edge of the visible viewport")

    if let scrollView = findScrollView(in: viewport),
      let documentView = scrollView.documentView
    {
      XCTAssertGreaterThan(
        documentView.bounds.height, viewportHeight * 2,
        "transcript content must genuinely overflow the viewport for this regression test")
    }
  }

  // MARK: - D5: Header target label (`model · host`)

  func testTargetLabelFormatsAPIKeyHostAndAccountProviders() {
    XCTAssertEqual(
      AskTargetLabel.format(
        provider: .apiKey("sk-live"),
        model: "chat-medium",
        endpoint: "https://api.libraxis.com/v1/responses"),
      "chat-medium · api.libraxis.com")
    XCTAssertEqual(
      AskTargetLabel.format(
        provider: .apiKey(""),
        model: "qwen3-coder",
        endpoint: "http://127.0.0.1:8000/v1/responses"),
      "qwen3-coder · 127.0.0.1:8000")
    XCTAssertEqual(
      AskTargetLabel.format(
        provider: .apiKey("sk"),
        model: "gpt-4.1",
        endpoint: "https://api.openai.com:443/v1/responses"),
      "gpt-4.1 · api.openai.com")
    XCTAssertEqual(
      AskTargetLabel.format(
        provider: .grok(accountAuthorized: true),
        model: "ignored",
        endpoint: "https://api.libraxis.com/v1/responses"),
      "Grok")
    XCTAssertEqual(
      AskTargetLabel.format(
        provider: .codex(accountAuthorized: true),
        model: "ignored",
        endpoint: "https://api.libraxis.com/v1/responses"),
      "Codex")
    XCTAssertEqual(
      AskTargetLabel.format(
        provider: .onDevice,
        model: "",
        endpoint: ""),
      "On-device")
    XCTAssertEqual(
      AskTargetLabel.format(provider: .apiKey(""), model: "  ", endpoint: ""),
      "Not configured")
  }

  // MARK: - U5: History formatting, thread deletion, context drift, floating collapse & draft sizing

  func testHistoryPresentationIncludesTitleTurnCountAndTimestamp() {
    let now = Date(timeIntervalSince1970: 1_700_000_600)
    let recent = AskHistoryRecord(
      id: UUID(),
      context: .empty,
      turns: [
        AskTurn(role: .user, text: "Explain\nthe  architecture"),
        AskTurn(role: .assistant, text: "Sure!"),
      ],
      createdAt: now.addingTimeInterval(-300),
      updatedAt: now.addingTimeInterval(-20))
    let label = AskHistoryPresentation.menuLabel(for: recent, relativeTo: now)
    XCTAssertTrue(label.contains("Explain the architecture"))
    XCTAssertTrue(label.contains("2 turns"))
    XCTAssertTrue(label.contains("Just now"))

    let empty = AskHistoryRecord(id: UUID(), context: .empty, turns: [], updatedAt: now)
    XCTAssertTrue(AskHistoryPresentation.menuLabel(for: empty, relativeTo: now).contains("Empty"))
  }

  func testDeleteThreadRemovesFromSQLiteAndSwitchesActiveThread() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ask-delete-thread-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbURL = directory.appendingPathComponent("history.sqlite")
    let history = try AskHistoryStore(databaseURL: dbURL)
    let store = AskThreadStore(history: history)
    let controller = AskPanelController(threads: store)

    let first = controller.ensureThread(context: .empty)
    first.restore(turns: [AskTurn(role: .user, text: "First")], draft: "")
    XCTAssertTrue(store.flushHistory())

    controller.newThread(context: .empty)
    let second = controller.ensureThread(context: .empty)
    second.restore(turns: [AskTurn(role: .user, text: "Second")], draft: "")
    XCTAssertTrue(store.flushHistory())
    XCTAssertEqual(store.historyRecords.count, 2)
    XCTAssertEqual(controller.activeThreadID, second.id)

    XCTAssertTrue(controller.deleteThread(second.id))
    XCTAssertEqual(store.historyRecords.map(\.id), [first.id])
    XCTAssertEqual(controller.activeThreadID, first.id)
    XCTAssertNil(try history.load(id: second.id))
    XCTAssertNotNil(try history.load(id: first.id))

    // Deleting the last remaining thread mints a fresh active thread.
    XCTAssertTrue(controller.deleteThread(first.id))
    XCTAssertNotEqual(controller.activeThreadID, first.id)
    XCTAssertNil(try history.load(id: first.id))
  }

  func testContextMembershipDetectsFilesOutsideThreadContext() {
    let root = URL(fileURLWithPath: "/tmp/pensieve-workspace")
    let inRootFile = DocumentRef(
      id: root.appendingPathComponent("inside.md"), rootURL: root, relativePath: "inside.md")
    let explicitFile = DocumentRef(id: URL(fileURLWithPath: "/tmp/pinned.md"), isAdHoc: true)
    let outsideFile = DocumentRef(id: URL(fileURLWithPath: "/tmp/elsewhere.md"), isAdHoc: true)

    let context = AskContext(roots: [root], files: [explicitFile])
    XCTAssertNil(
      AskContextMembership.activeFileOutsideContext(
        context: context, hasEditableBuffer: true, activeDocument: inRootFile,
        activeDraftID: nil, activeTitle: "inside.md"))
    XCTAssertNil(
      AskContextMembership.activeFileOutsideContext(
        context: context, hasEditableBuffer: true, activeDocument: explicitFile,
        activeDraftID: nil, activeTitle: "pinned.md"))
    XCTAssertEqual(
      AskContextMembership.activeFileOutsideContext(
        context: context, hasEditableBuffer: true, activeDocument: outsideFile,
        activeDraftID: nil, activeTitle: "elsewhere.md"),
      "elsewhere.md")
    XCTAssertNil(
      AskContextMembership.activeFileOutsideContext(
        context: context, hasEditableBuffer: false, activeDocument: outsideFile,
        activeDraftID: nil, activeTitle: "elsewhere.md"))

    let draftID = UUID()
    let draftContext = AskContext(draftID: draftID)
    XCTAssertNil(
      AskContextMembership.activeFileOutsideContext(
        context: draftContext, hasEditableBuffer: true, activeDocument: nil,
        activeDraftID: draftID, activeTitle: "Untitled.md"))
    XCTAssertEqual(
      AskContextMembership.activeFileOutsideContext(
        context: draftContext, hasEditableBuffer: true, activeDocument: nil,
        activeDraftID: UUID(), activeTitle: "Untitled 2.md"),
      "Untitled 2.md")
  }

  func testFloatingPanelCollapseShrinksContentSizeAndPreservesPreferredFloatSize() {
    let panel = NonActivatingTaflaPanel(
      contentRect: NSRect(x: 100, y: 100, width: 640, height: 520),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
      backing: .buffered,
      defer: true)
    defer { panel.close() }
    var presented = false
    let controller = AskPanelController(
      panelFactory: { panel },
      presentPanel: { _ in presented = true },
      dismissPanel: { _ in presented = false },
      panelIsVisible: { _ in presented })

    var state = AskPresentationState.expandedDefault
    state.mode = .floating
    state.preferredFloatSize = CGSize(width: 640, height: 520)
    controller.syncPresentation(state, contentSize: CGSize(width: 900, height: 700))
    XCTAssertEqual(panel.contentView?.bounds.height ?? 0, 520, accuracy: 1)

    state.isExpanded = false
    controller.syncPresentation(state, contentSize: CGSize(width: 900, height: 700))
    let expectedCollapsed = AskSurfaceLayout.collapsedPanelHeight(width: 640)
    XCTAssertEqual(panel.contentView?.bounds.height ?? 0, expectedCollapsed, accuracy: 1)
    XCTAssertEqual(controller.presentation.preferredFloatSize, CGSize(width: 640, height: 520))

    state.isExpanded = true
    controller.syncPresentation(state, contentSize: CGSize(width: 900, height: 700))
    XCTAssertEqual(panel.contentView?.bounds.height ?? 0, 520, accuracy: 1)
  }

  func testDraftTextViewMeasuresSingleLineCompactAndGrowsWithMultilineText() {
    let storage = NSTextStorage()
    let manager = NSLayoutManager()
    let container = NSTextContainer(
      size: NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude))
    manager.addTextContainer(container)
    storage.addLayoutManager(manager)

    let textView = AskDraftTextView(frame: .zero, textContainer: container)
    textView.isRichText = false
    textView.font = .preferredFont(forTextStyle: .body)
    textView.textContainerInset = NSSize(width: 0, height: 2)

    textView.string = ""
    let emptyHeight = textView.measuredContentHeight(forWidth: 260)

    textView.string = "Line 1\nLine 2\nLine 3"
    let multiHeight = textView.measuredContentHeight(forWidth: 260)

    XCTAssertLessThan(emptyHeight, multiHeight)
    XCTAssertLessThanOrEqual(emptyHeight, 30)
  }

  // MARK: - Helpers

  private func findView(in root: NSView, identifier: String) -> NSView? {
    if root.accessibilityIdentifier() == identifier { return root }
    for child in root.subviews {
      if let match = findView(in: child, identifier: identifier) { return match }
    }
    return nil
  }

  private func findScrollView(in root: NSView) -> NSScrollView? {
    if let scroll = root as? NSScrollView { return scroll }
    for child in root.subviews {
      if let match = findScrollView(in: child) { return match }
    }
    return nil
  }
}
