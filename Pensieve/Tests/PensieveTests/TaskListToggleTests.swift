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

  func testToggleFlipsExactlyTheNamedMarker() {
    let source = "# Plan\n\n- [ ] one\n  - [x] nested\n1. [ ] numbered\n- [~] wip\n"
    XCTAssertEqual(
      TaskListToggle.toggling(task: 0, shownAs: .open, in: source),
      "# Plan\n\n- [x] one\n  - [x] nested\n1. [ ] numbered\n- [~] wip\n")
    XCTAssertEqual(
      TaskListToggle.toggling(task: 1, shownAs: .done, in: source),
      "# Plan\n\n- [ ] one\n  - [ ] nested\n1. [ ] numbered\n- [~] wip\n")
    XCTAssertEqual(
      TaskListToggle.toggling(task: 2, shownAs: .open, in: source),
      "# Plan\n\n- [ ] one\n  - [x] nested\n1. [x] numbered\n- [~] wip\n")
    XCTAssertEqual(
      TaskListToggle.toggling(task: 3, shownAs: .inProgress, in: source),
      "# Plan\n\n- [ ] one\n  - [x] nested\n1. [ ] numbered\n- [x] wip\n")
  }

  func testToggleSkipsLookalikesTheRendererDoesNotDrawAsTasks() {
    // Escaped, fenced and quoted markers render as text, so they take no number.
    let source =
      "- \\[ ] escaped\n\n```\n- [ ] in code\n```\n\n> - [ ] quoted\n\n- [ ] real, zażółć 🧠\n"
    XCTAssertEqual(
      TaskListToggle.toggling(task: 0, shownAs: .open, in: source),
      "- \\[ ] escaped\n\n```\n- [ ] in code\n```\n\n> - [ ] quoted\n\n- [x] real, zażółć 🧠\n")
    XCTAssertNil(TaskListToggle.toggling(task: 1, shownAs: .open, in: source))
  }

  func testToggleKeepsFrontmatterAndWindowsLineEndings() {
    let source = "---\ntitle: t\n---\n\n- [ ] a\r\n- [ ] b\r\n"
    XCTAssertEqual(
      TaskListToggle.toggling(task: 1, shownAs: .open, in: source),
      "---\ntitle: t\n---\n\n- [ ] a\r\n- [x] b\r\n")
  }

  func testAStaleClickChangesNothing() {
    let source = "- [x] already done\n"
    XCTAssertNil(TaskListToggle.toggling(task: 0, shownAs: .open, in: source))
    XCTAssertNil(TaskListToggle.toggling(task: 4, shownAs: .open, in: source))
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
    controller.togglePreviewTask(index: 1, shownAs: .inProgress)
    undo.endUndoGrouping()
    XCTAssertEqual(state.documentSession.text, "- [ ] ship\n- [x] review\n")
    XCTAssertTrue(state.documentSession.isDirty)
    XCTAssertEqual(undo.undoActionName, "Toggle Task")
    undo.undo()
    XCTAssertEqual(state.documentSession.text, "- [ ] ship\n- [~] review\n")

    let token = state.previewRefreshToken
    controller.togglePreviewTask(index: 0, shownAs: .done)
    XCTAssertEqual(
      state.documentSession.text, "- [ ] ship\n- [~] review\n",
      "a click made on an outdated render must not edit")
    XCTAssertNotEqual(state.previewRefreshToken, token, "the outdated page is repainted")
  }

  @MainActor
  func testPreviewMessageReachesTheOwnerAndMalformedOnesDoNot() {
    let view = PreviewWebView(frame: .zero, createsWebContent: false)
    var received: [(Int, TaskListToggle.State)] = []
    view.onTaskToggle = { received.append(($0, $1)) }
    view.handleTaskMessage(["index": 2, "was": "inProgress"])
    view.handleTaskMessage(["index": -1, "was": "open"])
    view.handleTaskMessage(["index": 1, "was": "half"])
    view.handleTaskMessage("index=1")
    XCTAssertEqual(received.map(\.0), [2])
    XCTAssertEqual(received.first?.1, .inProgress)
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
    let body = MarkdownRenderer().render("- [ ] open\n- [x] done\n- [~] wip\n").body
    webView.loadHTMLString("<html><body>\(body)</body></html>", baseURL: nil)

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
    configuration.userContentController.removeScriptMessageHandler(
      forName: PreviewWebView.taskMessageName)
  }
}
