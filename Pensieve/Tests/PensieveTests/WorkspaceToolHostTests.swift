import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class WorkspaceToolHostTests: XCTestCase {
  private struct CallState: Sendable {
    var searches = 0
    var reads = 0
    var lastQuery = ""
    var lastLimit = 0
  }

  private final class Calls: Sendable {
    private let state = Mutex(CallState())

    func recordSearch(query: String, limit: Int) {
      state.withLock {
        $0.searches += 1
        $0.lastQuery = query
        $0.lastLimit = limit
      }
    }

    func recordRead() { state.withLock { $0.reads += 1 } }

    var searches: Int { state.withLock { $0.searches } }
    var reads: Int { state.withLock { $0.reads } }
    var lastQuery: String { state.withLock { $0.lastQuery } }
    var lastLimit: Int { state.withLock { $0.lastLimit } }
  }

  private func host(
    calls: Calls,
    allowed: Set<String> = ["notes/a.md"],
    fileText: @escaping @Sendable (String) -> String = { _ in "body" }
  ) -> WorkspaceToolHost {
    WorkspaceToolHost(
      search: { query, limit in
        calls.recordSearch(query: query, limit: limit)
        return #"{"query":"\#(query)","count":1}"#
      },
      containsPath: { allowed.contains($0) },
      readFile: { path in
        calls.recordRead()
        return fileText(path)
      })
  }

  private func invoke(_ host: WorkspaceToolHost, _ name: String, _ args: [String: Any]) async throws
    -> [String: Any]
  {
    let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
    let output = try await host.execute(name: name, argumentsJson: json)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
  }

  private func agentMessage(_ error: any Error) -> String? {
    guard case .failure(let message) = error as? AskAgentError else { return nil }
    return message
  }

  func testSearchCallsTheInjectedClosureAndReturnsItsJSON() async throws {
    let calls = Calls()
    let toolHost = host(calls: calls)
    let output = try await toolHost.execute(
      name: "workspace_search", argumentsJson: #"{"query":"alpha beta","limit":7}"#)
    XCTAssertEqual(output, #"{"query":"alpha beta","count":1}"#)
    XCTAssertEqual(calls.searches, 1)
    XCTAssertEqual(calls.lastQuery, "alpha beta")
    XCTAssertEqual(calls.lastLimit, 7)
    XCTAssertEqual(calls.reads, 0)
  }

  func testOmittedSearchLimitIsFiveAndOutOfRangeDoesNotSearch() async throws {
    let calls = Calls()
    let toolHost = host(calls: calls)
    _ = try await toolHost.execute(name: "workspace_search", argumentsJson: #"{"query":"alpha"}"#)
    XCTAssertEqual(calls.lastLimit, 5)
    await assertAsyncThrows(
      try await toolHost.execute(
        name: "workspace_search", argumentsJson: #"{"query":"alpha","limit":21}"#)
    ) { error in
      XCTAssertEqual(agentMessage(error), "Limit must be from 1 to 20.")
    }
    XCTAssertEqual(calls.searches, 1)
  }

  func testEmptyQueryIsRejectedBeforeSearch() async throws {
    let calls = Calls()
    let toolHost = host(calls: calls)
    for arguments in [#"{"query":""}"#, #"{"query":"  "}"#] {
      await assertAsyncThrows(
        try await toolHost.execute(name: "workspace_search", argumentsJson: arguments)
      ) { error in
        XCTAssertEqual(agentMessage(error), "Missing required non-empty string field 'query'")
      }
    }
    XCTAssertEqual(calls.searches, 0)
  }

  func testReadOutsideWorkspaceDoesNotReadTheFile() async throws {
    let calls = Calls()
    let toolHost = host(calls: calls)
    await assertAsyncThrows(
      try await toolHost.execute(name: "workspace_read", argumentsJson: #"{"path":"../secret.md"}"#)
    ) { error in
      XCTAssertEqual(agentMessage(error), "Path is outside this workspace.")
    }
    XCTAssertEqual(calls.reads, 0)
    XCTAssertEqual(calls.searches, 0)
  }

  func testAllowedReadReturnsAtMostEightThousandCharacters() async throws {
    let calls = Calls()
    let toolHost = host(calls: calls, fileText: { _ in String(repeating: "a", count: 9_000) })
    let result = try await invoke(toolHost, "workspace_read", ["path": "notes/a.md"])
    let text = try XCTUnwrap(result["text"] as? String)
    XCTAssertEqual(text.count, 8_000)
    XCTAssertEqual(result["total_characters"] as? Int, 9_000)
    XCTAssertEqual(result["next_offset"] as? Int, 8_000)
    XCTAssertEqual(calls.reads, 1)
    let window = try await invoke(
      toolHost, "workspace_read", ["path": "notes/a.md", "offset": 8_900, "limit": 8_000])
    XCTAssertEqual((window["text"] as? String)?.count, 100)
  }

  func testDocumentReplaceRequiresAnExplicitOpen() async throws {
    let calls = Calls()
    let toolHost = host(calls: calls)
    await assertAsyncThrows(
      try await toolHost.execute(
        name: "document_replace",
        argumentsJson: #"{"revision":"x","old_text":"a","new_text":"b"}"#)
    ) { error in
      XCTAssertEqual(agentMessage(error), "Open a workspace document with document_open first.")
    }
    XCTAssertEqual(calls.searches, 0)
    XCTAssertEqual(calls.reads, 0)
  }

  func testCancellationDuringOpenRevokesTheLateDocumentHost() async throws {
    let document = AskDocumentFixture.host(text: "live")
    let owner = Mutex<WorkspaceToolHost?>(nil)
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { $0 == "inside.md" }, readFile: { _ in "disk" },
      openDocument: { _, _ in
        owner.withLock { $0 }?.invalidate()
        return document
      })
    owner.withLock { $0 = host }
    await assertAsyncThrows(try await invoke(host, "document_open", ["path": "inside.md"]))
    XCTAssertFalse(document.isActive())
    XCTAssertFalse(host.isActive())
    owner.withLock { $0 = nil }
  }

  func testDocumentHostRejectsWorkspaceSearch() async throws {
    let document = AskDocumentFixture.host(text: "open buffer")
    await assertAsyncThrows(
      try await document.execute(name: "workspace_search", argumentsJson: #"{"query":"open"}"#)
    ) { error in
      XCTAssertEqual(error as? AskAgentError, .failure(msg: "Unknown document tool."))
    }
  }
}
