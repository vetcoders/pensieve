import AppKit
import XCTest

@testable import Pensieve

@MainActor
enum AskDocumentFixture {
  static func host(text: String) -> DocumentToolHost {
    let id = UUID()
    return DocumentToolHost(
      documentID: id,
      snapshot: { AskDocumentSnapshot(id: id, title: "Test", text: text) },
      replace: { _, _ in false })
  }
}

@MainActor
final class DocumentToolHostTests: XCTestCase {
  @MainActor
  private final class Buffer {
    var id = UUID()
    var text = "Unsaved 🧠 decision"
    var edits = 0
    func host() -> DocumentToolHost {
      DocumentToolHost(
        documentID: id,
        snapshot: { [self] in AskDocumentSnapshot(id: id, title: "Draft", text: text) },
        replace: { [self] expected, replacement in
          guard text == expected else { return false }
          text = replacement
          edits += 1
          return true
        })
    }
  }

  private func invoke(_ host: DocumentToolHost, _ name: String, _ args: [String: Any]) async throws
    -> [String: Any]
  {
    let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
    let output = try await host.execute(name: name, argumentsJson: json)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
  }

  func testReadsLiveUnsavedTextAndUnicodeOffsets() async throws {
    let buffer = Buffer()
    let host = buffer.host()
    buffer.text = "🧠 Now changed"
    let first = try await invoke(host, "document_read", ["offset": 0, "limit": 2])
    XCTAssertEqual(first["text"] as? String, "🧠 ")
    XCTAssertEqual(first["next_offset"] as? Int, 2)
    let tail = try await invoke(host, "document_read", ["offset": 2, "limit": 8000])
    XCTAssertEqual(tail["text"] as? String, "Now changed")
    XCTAssertTrue(tail["next_offset"] is NSNull)
  }

  func testReadReportsTheEditorSelectionInDocumentToolUnits() async throws {
    let id = UUID()
    let text = "Unsaved 🧠 decision"
    // The editor reports UTF-16 units; the emoji is two of them, so the word
    // "decision" starts at UTF-16 offset 11 but Character offset 10.
    func read(_ selection: NSRange) async throws -> [String: Any] {
      let host = DocumentToolHost(
        documentID: id,
        snapshot: {
          AskDocumentSnapshot(id: id, title: "Draft", text: text, selectionUTF16: selection)
        },
        replace: { _, _ in false })
      return try await invoke(host, "document_read", ["offset": 0, "limit": 100])
    }
    let selected = try await read(NSRange(location: 11, length: 8))
    let reported = try XCTUnwrap(selected["user_selection"] as? [String: Any])
    XCTAssertEqual(reported["text"] as? String, "decision")
    XCTAssertEqual(reported["offset"] as? Int, 10)
    XCTAssertEqual(reported["characters"] as? Int, 8)
    XCTAssertEqual(reported["truncated"] as? Bool, false)
    let caret = try await read(NSRange(location: 11, length: 0))
    let invalid = try await read(NSRange(location: 400, length: 5))
    XCTAssertTrue(caret["user_selection"] is NSNull, "a bare caret is not a selection")
    XCTAssertTrue(invalid["user_selection"] is NSNull, "an out-of-range selection is dropped")
  }

  func testRevisionCheckedEditAndStaleOrAmbiguousEditsAreRejected() async throws {
    let buffer = Buffer()
    let host = buffer.host()
    let read = try await invoke(host, "document_read", ["offset": 0, "limit": 8000])
    let revision = try XCTUnwrap(read["revision"] as? String)
    let args: [String: Any] = ["revision": revision, "old_text": "decision", "new_text": "result"]
    let receipt = try await invoke(host, "document_replace", args)
    XCTAssertEqual(buffer.text, "Unsaved 🧠 result")
    XCTAssertEqual(receipt["direct_file_write"] as? Bool, false)
    await assertAsyncThrows(try await invoke(host, "document_replace", args))
    XCTAssertEqual(buffer.edits, 1)
    buffer.text = "same same"
    let current = try await invoke(host, "document_read", ["offset": 0, "limit": 8000])
    await assertAsyncThrows(
      try await invoke(
        host, "document_replace",
        [
          "revision": try XCTUnwrap(current["revision"]), "old_text": "same", "new_text": "changed",
        ]))
    XCTAssertEqual(buffer.edits, 1)
  }

  func testCancellationAndDifferentDocumentRefuseAccess() async throws {
    let buffer = Buffer()
    let host = buffer.host()
    buffer.id = UUID()
    await assertAsyncThrows(try await invoke(host, "document_read", ["offset": 0, "limit": 20]))
    let current = buffer.host()
    current.invalidate()
    await assertAsyncThrows(try await invoke(current, "document_search", ["query": "decision"]))
  }

  func testEmptyDocumentCanBeWrittenAndSearchFindsTail() async throws {
    let buffer = Buffer()
    buffer.text = ""
    let host = buffer.host()
    let read = try await invoke(host, "document_read", ["offset": 0, "limit": 8000])
    _ = try await invoke(
      host, "document_replace",
      [
        "revision": try XCTUnwrap(read["revision"]), "old_text": "",
        "new_text": String(repeating: "a", count: 20_000) + "needle",
      ])
    let result = try await invoke(host, "document_search", ["query": "needle"])
    let matches = try XCTUnwrap(result["matches"] as? [[String: Any]])
    XCTAssertEqual(matches.first?["offset"] as? Int, 20_000)
  }

  func testBackgroundCallbackReadsTheMainActorBuffer() async throws {
    let buffer = Buffer()
    let host = buffer.host()
    let result = try await Task.detached {
      try await host.execute(name: "document_read", argumentsJson: "{\"offset\":0,\"limit\":8000}")
    }.value
    XCTAssertTrue(result.contains("Unsaved"))
  }

  func testPagedSearchReachesLaterMatchesAndTailReadIsBounded() async throws {
    let buffer = Buffer()
    buffer.text = String(repeating: "common line\n", count: 191_000) + "FINAL_SENTINEL 🧠"
    let host = buffer.host()
    let first = try await Task.detached {
      try await host.execute(
        name: "document_search", argumentsJson: #"{"query":"common","limit":2}"#)
    }.value
    let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
    let next = try XCTUnwrap(page["next_offset"] as? Int)
    let second = try await Task.detached {
      try await host.execute(
        name: "document_search",
        argumentsJson: "{\"query\":\"common\",\"offset\":\(next),\"limit\":2}")
    }.value
    let later = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(second.utf8)) as? [String: Any])
    let matches = try XCTUnwrap(later["matches"] as? [[String: Any]])
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(matches.first?["offset"] as? Int), next)
    let tail = try await Task.detached {
      try await host.execute(
        name: "document_read", argumentsJson: #"{"offset":20,"limit":20,"from_end":true}"#)
    }.value
    let excerpt = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(tail.utf8)) as? [String: Any])
    XCTAssertTrue((excerpt["text"] as? String)?.contains("FINAL_SENTINEL 🧠") == true)
    XCTAssertLessThanOrEqual((excerpt["text"] as? String)?.count ?? 21, 20)
    XCTAssertTrue(excerpt["next_offset"] is NSNull)
  }

  func testControllerEditIsDirtyUndoableAndBoundToDocument() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let state = AppState()
    state.documentSession = .untitled()
    state.documentSession.text = "original"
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
    let id = state.documentSession.askThreadID
    undo.beginUndoGrouping()
    XCTAssertTrue(
      controller.applyAgentDocumentEdit(id: id, expected: "original", replacement: "edited"))
    undo.endUndoGrouping()
    XCTAssertEqual(state.documentSession.text, "edited")
    XCTAssertTrue(state.documentSession.isDirty)
    XCTAssertTrue(undo.canUndo)
    undo.undo()
    XCTAssertEqual(state.documentSession.text, "original")
    undo.redo()
    XCTAssertEqual(state.documentSession.text, "edited")
    state.documentSession = .untitled()
    XCTAssertFalse(
      controller.applyAgentDocumentEdit(id: id, expected: "", replacement: "wrong document"))
    XCTAssertEqual(state.documentSession.text, "")
  }

  func testEngineIdentityUsesPensieveAndHonorsIsolatedProfile() {
    let production = PensieveEngineHost.identity(environment: [:], isTestProcess: false)
    XCTAssertTrue(production.directory.path.hasSuffix("Pensieve/Agent"))
    XCTAssertEqual(production.keychainService, "io.vetcoders.pensieve.completion-provider")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let isolated = PensieveEngineHost.identity(environment: [
      "PENSIEVE_SUPPORT_DIR": root.path, "PENSIEVE_KEYCHAIN_SERVICE": "test.agent.service",
    ])
    XCTAssertEqual(isolated.directory, root.appendingPathComponent("Agent", isDirectory: true))
    XCTAssertEqual(isolated.keychainService, "test.agent.service")
    let testHost = PensieveEngineHost.identity(environment: [:], isTestProcess: true)
    XCTAssertNotEqual(testHost.keychainService, production.keychainService)
  }
}

@MainActor
func assertAsyncThrows<Value>(
  _ operation: @autoclosure () async throws -> Value,
  file: StaticString = #filePath, line: UInt = #line,
  _ verify: (any Error) -> Void = { _ in }
) async {
  do {
    _ = try await operation()
    XCTFail("Expected failure", file: file, line: line)
  } catch {
    verify(error)
  }
}
