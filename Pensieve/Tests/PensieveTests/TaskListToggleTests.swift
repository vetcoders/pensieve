import AppKit
import WebKit
import XCTest

@testable import Pensieve

final class TaskListToggleTests: XCTestCase {
  private func rendered(_ markdown: String) -> String {
    MarkdownRenderer().render(markdown).body
  }

  func testEveryTaskCheckboxIsNumberedInDocumentOrderAndClickable() {
    let html = rendered("- [ ] one\n  - [x] nested\n- [~] wip\n- plain\n")
    XCTAssertTrue(html.contains("data-vc-task=\"0\" />"))
    XCTAssertTrue(html.contains("data-vc-task=\"1\" checked />"))
    XCTAssertTrue(html.contains("data-vc-task=\"2\" data-vc-task-state=\"in-progress\""))
    XCTAssertFalse(html.contains("data-vc-task=\"3\""))
    XCTAssertFalse(html.contains("disabled"), "a disabled input never reports its click")
  }

  private func toggling(
    _ index: Int, _ shown: TaskListToggle.State, _ label: String, in source: String
  ) -> String? {
    TaskListToggle.toggling(.init(index: index, shown: shown, label: label), in: source)
  }

  func testToggleFlipsExactlyTheNamedMarker() {
    let source = "# Plan\n\n- [ ] one\n  - [x] nested\n1. [ ] numbered\n- [~] wip\n"
    XCTAssertEqual(
      toggling(0, .open, "one", in: source),
      "# Plan\n\n- [x] one\n  - [x] nested\n1. [ ] numbered\n- [~] wip\n")
    XCTAssertEqual(
      toggling(1, .done, "nested", in: source),
      "# Plan\n\n- [ ] one\n  - [ ] nested\n1. [ ] numbered\n- [~] wip\n")
    XCTAssertEqual(
      toggling(2, .open, "numbered", in: source),
      "# Plan\n\n- [ ] one\n  - [x] nested\n1. [x] numbered\n- [~] wip\n")
    XCTAssertEqual(
      toggling(3, .inProgress, "wip", in: source),
      "# Plan\n\n- [ ] one\n  - [x] nested\n1. [ ] numbered\n- [x] wip\n")
  }

  func testToggleSkipsLookalikesTheRendererDoesNotDrawAsTasks() {
    // Escaped, fenced and quoted markers render as text, so they take no number.
    let source =
      "- \\[ ] escaped\n\n```\n- [ ] in code\n```\n\n> - [ ] quoted\n\n- [ ] real, zażółć 🧠\n"
    XCTAssertEqual(
      toggling(0, .open, "real, zażółć 🧠", in: source),
      "- \\[ ] escaped\n\n```\n- [ ] in code\n```\n\n> - [ ] quoted\n\n- [x] real, zażółć 🧠\n")
    // Not by number, and not by the words beside them either.
    for lookalike in ["escaped", "[ ] escaped", "in code", "quoted"] {
      XCTAssertNil(toggling(1, .open, lookalike, in: source), lookalike)
    }
  }

  func testToggleKeepsFrontmatterAndWindowsLineEndings() {
    let source = "---\ntitle: t\n---\n\n- [ ] a\r\n- [ ] b\r\n"
    XCTAssertEqual(
      toggling(1, .open, "b", in: source),
      "---\ntitle: t\n---\n\n- [ ] a\r\n- [x] b\r\n")
  }

  /// cmark ends a line on a lone CR too. Counting only LF found no second line
  /// at all, so every checkbox below the first silently did nothing.
  func testToggleFindsTasksAcrossLoneCarriageReturnsAndMixedLineEndings() {
    XCTAssertEqual(toggling(1, .open, "b", in: "- [ ] a\r- [ ] b\r"), "- [ ] a\r- [x] b\r")
    XCTAssertEqual(toggling(1, .open, "b", in: "- [ ] a\r- [ ] b"), "- [ ] a\r- [x] b")
    let mixed = "- [ ] a\r\n- [ ] b\r- [x] c\n- [~] d\r\n"
    XCTAssertEqual(toggling(1, .open, "b", in: mixed), "- [ ] a\r\n- [x] b\r- [x] c\n- [~] d\r\n")
    XCTAssertEqual(toggling(2, .done, "c", in: mixed), "- [ ] a\r\n- [ ] b\r- [ ] c\n- [~] d\r\n")
    XCTAssertEqual(
      toggling(3, .inProgress, "d", in: mixed), "- [ ] a\r\n- [ ] b\r- [x] c\n- [x] d\r\n")
  }

  func testAStaleClickChangesNothing() {
    let source = "- [x] already done\n"
    XCTAssertNil(toggling(0, .open, "already done", in: source))
    XCTAssertNil(toggling(4, .open, "already done", in: source))
  }

  /// The page can be older than the text for as long as auto-reload is off. A
  /// checkbox drawn as the first task must never tick whatever is first now.
  func testAClickOnAnOutdatedPageFollowsItsTaskOrChangesNothing() {
    // Page: A, B. A task was inserted above; the click on A must tick A.
    XCTAssertEqual(
      toggling(0, .open, "A", in: "- [ ] new\n- [ ] A\n- [ ] B\n"),
      "- [ ] new\n- [x] A\n- [ ] B\n")
    // Page: A, B. A was deleted; the click on A must not tick B.
    XCTAssertNil(toggling(0, .open, "A", in: "- [ ] B\n"))
    // Page: A, B. A was reworded in place; it is no longer the task shown.
    XCTAssertNil(toggling(0, .open, "A", in: "- [ ] A, rewritten\n- [ ] B\n"))
    // The task moved AND was already finished in the editor: nothing to do.
    XCTAssertNil(toggling(0, .open, "A", in: "- [ ] new\n- [x] A\n"))
    // Two candidates left for a moved task: the click cannot choose between them.
    XCTAssertNil(toggling(0, .open, "A", in: "- [ ] new\n- [ ] A\n- [ ] A\n"))
    // ...but only one of them is still in the state the page showed.
    XCTAssertEqual(
      toggling(0, .open, "A", in: "- [ ] new\n- [x] A\n- [ ] A\n"),
      "- [ ] new\n- [x] A\n- [x] A\n")
  }

  /// The name the page sends back is the one the emitter wrote, whatever the
  /// item's text looked like in the source.
  func testTheNameAClickCarriesIsTheNameTheCheckboxWasDrawnWith() {
    let source = "- [ ] ship \"v2\" & *more*\n  second line\n- [ ] ![](a.png)\n"
    XCTAssertTrue(
      rendered(source).contains("aria-label=\"ship “v2” &amp; more second line\""),
      rendered(source))
    XCTAssertEqual(
      toggling(0, .open, "ship “v2” & more second line", in: source),
      "- [x] ship \"v2\" & *more*\n  second line\n- [ ] ![](a.png)\n")
    XCTAssertNil(
      toggling(0, .done, "ship \"v2\" & more second line", in: source),
      "the name is the one on the page, not the spelling in the source")
    XCTAssertEqual(
      toggling(1, .open, HTMLEmitter.unnamedTaskLabel, in: source),
      "- [ ] ship \"v2\" & *more*\n  second line\n- [x] ![](a.png)\n")
  }

  /// The preview parses a table followed directly by prose as two blocks; a
  /// plain parse reads the prose as one more table row. What follows can then
  /// be a task in one reading and text in the other, so the toggle has to read
  /// the text the way the page did.
  func testToggleReadsTheTextTheWayThePreviewDid() {
    let source = "| a | b |\n|---|---|\n| 1 | 2 |\nprose\n2. [ ] same\n\n- [ ] same\n"
    let html = rendered(source)
    XCTAssertEqual(html.components(separatedBy: "data-vc-task=").count - 1, 1, html)
    XCTAssertEqual(
      toggling(0, .open, "same", in: source),
      "| a | b |\n|---|---|\n| 1 | 2 |\nprose\n2. [ ] same\n\n- [x] same\n")
    // The same document on lone CRs: the page's extra line ending is a CR there.
    XCTAssertEqual(
      toggling(0, .open, "t", in: "| a | b |\r|---|---|\r| 1 | 2 |\rprose\r\r- [ ] t\r"),
      "| a | b |\r|---|---|\r| 1 | 2 |\rprose\r\r- [x] t\r")
  }

  @MainActor
  func testPreviewClickEditsTheBufferUndoablyAndAStaleOneOnlyRepaints() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let state = AppState()
    state.documentSession = .untitled()
    state.documentSession.text = "- [ ] ship\n- [~] review\n"
    let controller = AppController(
      appState: state,
      folderManager: FolderManager(
        metadataStore: WorkspaceMetadataStore(
          metadataURL: root.appendingPathComponent("workspace.json"))),
      documentStore: makeTestDocumentStore())
    let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    controller.hostWindowProvider = { window }
    let undo = try XCTUnwrap(window.undoManager)
    undo.groupsByEvent = false

    undo.beginUndoGrouping()
    let buffer = state.documentSession.askThreadID
    controller.togglePreviewTask(
      .init(index: 1, shown: .inProgress, label: "review", document: buffer))
    undo.endUndoGrouping()
    XCTAssertEqual(state.documentSession.text, "- [ ] ship\n- [x] review\n")
    XCTAssertTrue(state.documentSession.isDirty)
    XCTAssertEqual(undo.undoActionName, "Toggle Task")
    undo.undo()
    XCTAssertEqual(state.documentSession.text, "- [ ] ship\n- [~] review\n")

    let token = state.previewRefreshToken
    controller.togglePreviewTask(.init(index: 0, shown: .done, label: "ship", document: buffer))
    XCTAssertEqual(
      state.documentSession.text, "- [ ] ship\n- [~] review\n",
      "a click made on an outdated render must not edit")
    XCTAssertNotEqual(state.previewRefreshToken, token, "the outdated page is repainted")

    // The pane is reused across documents. A click from another document's page
    // describes a task this buffer also has, and still must not edit it.
    for stranger in [UUID(), nil] {
      let before = state.previewRefreshToken
      controller.togglePreviewTask(
        .init(index: 0, shown: .open, label: "ship", document: stranger))
      XCTAssertEqual(
        state.documentSession.text, "- [ ] ship\n- [~] review\n",
        "a click from a page of another buffer must not edit this one")
      XCTAssertNotEqual(state.previewRefreshToken, before, "the foreign page is repainted")
    }
  }

  @MainActor
  func testPreviewMessageReachesTheOwnerAndMalformedOnesDoNot() {
    let view = PreviewWebView(frame: .zero, createsWebContent: false)
    var received: [TaskListToggle.Click] = []
    view.onTaskToggle = { received.append($0) }
    let buffer = UUID()
    view.handleTaskMessage([
      "index": 2, "was": "inProgress", "label": "wip", "document": buffer.uuidString,
    ])
    view.handleTaskMessage(["index": -1, "was": "open", "label": "a"])
    view.handleTaskMessage(["index": 1, "was": "half", "label": "a"])
    view.handleTaskMessage(["index": 1, "was": "open"])
    view.handleTaskMessage(["index": 1, "was": "open", "label": 7])
    view.handleTaskMessage("index=1")
    XCTAssertEqual(
      received, [.init(index: 2, shown: .inProgress, label: "wip", document: buffer)])
    // A page that does not say which buffer it shows is reported as such; the
    // owner of the buffer is the one that refuses it.
    view.handleTaskMessage(["index": 0, "was": "open", "label": "a", "document": "not-a-uuid"])
    view.handleTaskMessage(["index": 0, "was": "open", "label": "a", "document": ""])
    XCTAssertEqual(received.dropFirst().map(\.document), [nil, nil])
  }

  /// The real page script in a real WebKit process: a click on a rendered
  /// checkbox must arrive as "task N, shown as S". Unit tests above cover the
  /// Swift half; this is the half that lives in JavaScript.
  @MainActor
  func testAClickInLiveWebKitReportsTheTaskAndItsShownState() async throws {
    final class Sink: NSObject, WKScriptMessageHandler {
      var bodies: [[String: Any]] = []
      func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
      ) {
        if let body = message.body as? [String: Any] { bodies.append(body) }
      }
    }
    let sink = Sink()
    let configuration = WKWebViewConfiguration()
    configuration.userContentController.add(sink, name: PreviewWebView.taskMessageName)
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: PreviewWebView.taskClickScript, injectionTime: .atDocumentEnd,
        forMainFrameOnly: true))
    let webView = WKWebView(
      frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
    let body = MarkdownRenderer().render("- [ ] open \"it\" & go\n- [x] done\n- [~] wip\n").body
    let buffer = UUID()
    let page = PreviewDocument.make(
      body: body, css: "", fontSize: 14, baseURL: nil, documentID: buffer)
    XCTAssertFalse(
      PreviewDocument.make(body: body, css: "", fontSize: 14, baseURL: nil).html
        .contains(PreviewWebView.documentAttributeName),
      "a page rendered for no buffer, such as an export, names none")
    webView.loadHTMLString(page.html, baseURL: nil)

    func click(_ index: Int) async throws -> Any? {
      try await webView.evaluateJavaScript(
        "(function(){var b=document.querySelector('[data-vc-task=\"\(index)\"]');"
          + "if(!b)return 'missing';b.click();return b.checked;})()")
    }
    // The page may still be loading; retry until the checkbox exists.
    var first: Any? = "missing"
    for _ in 0..<100 where (first as? String) == "missing" {
      try await Task.sleep(for: .milliseconds(50))
      first = try? await click(0)
    }
    XCTAssertEqual(first as? Bool, true, "the click ticks the box at once")
    let second = try await click(1)
    let third = try await click(2)
    XCTAssertEqual(second as? Bool, false)
    XCTAssertEqual(third as? Bool, true)
    for _ in 0..<100 where sink.bodies.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertEqual(sink.bodies.map { $0["index"] as? Int }, [0, 1, 2])
    XCTAssertEqual(sink.bodies.map { $0["was"] as? String }, ["open", "done", "inProgress"])
    XCTAssertEqual(
      sink.bodies.map { $0["label"] as? String }, ["open “it” & go", "done", "wip"],
      "the page must hand back the decoded name, the same string the emitter labelled it with")
    XCTAssertEqual(
      sink.bodies.map { $0["document"] as? String },
      Array(repeating: buffer.uuidString, count: 3),
      "every click names the buffer its page was rendered from")
    configuration.userContentController.removeScriptMessageHandler(
      forName: PreviewWebView.taskMessageName)
  }
}
