import Foundation
import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class AskAgentRuntimeTests: XCTestCase {
  func testApprovedEditReplaysExactToolResultAndStreamsAnswer() async throws {
    let source = ResponsesFixture()
    let agent = AskAgentRuntime(send: { try source.send($0) })
    let thread = AskThread(makeAgent: { agent })
    let id = UUID()
    var text = "old body"
    let host = DocumentToolHost(
      documentID: id,
      snapshot: { AskDocumentSnapshot(id: id, title: "Test", text: text) },
      replace: { expected, replacement in
        guard text == expected else { return false }
        text = replacement
        return true
      })
    let revision = AskDocumentSnapshot(id: id, title: "Test", text: text).revision
    source.revision.withLock { $0 = revision }

    XCTAssertTrue(
      thread.send(
        text: "Change old to new", host: Self.workspace(host), provider: .apiKey("fixture"),
        configuration: Self.configuration))
    let expiry = ContinuousClock.now.advanced(by: .seconds(2))
    while thread.pendingApproval == nil, thread.isStreaming, ContinuousClock.now < expiry {
      try await Task.sleep(for: .milliseconds(5))
    }
    guard let approval = thread.pendingApproval else {
      thread.cancel()
      return XCTFail("No edit approval was presented")
    }
    XCTAssertEqual(text, "old body")
    XCTAssertEqual(source.bodies.withLock { $0.count }, 1)
    thread.resolveApproval(approval, approved: true)
    await thread.lastSendTask?.value

    XCTAssertEqual(text, "new body")
    XCTAssertEqual(thread.turns.last?.text, "Edited.")
    XCTAssertEqual(thread.phase, .completed)
    let request = try XCTUnwrap(source.bodies.withLock { $0.last })
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
    let input = try XCTUnwrap(payload["input"] as? [[String: Any]])
    let tool = try XCTUnwrap(input.last)
    XCTAssertEqual(tool["type"] as? String, "function_call_output")
    XCTAssertEqual(tool["call_id"] as? String, "edit-1")
    XCTAssertTrue((tool["output"] as? String)?.contains("\"edited\":true") == true)
  }

  func testStopWhileAwaitingApprovalCannotApplyEditOrContinueProviderTurn() async throws {
    let source = ResponsesFixture()
    let agent = AskAgentRuntime(send: { try source.send($0) })
    let thread = AskThread(makeAgent: { agent })
    let id = UUID()
    let snapshot = AskDocumentSnapshot(id: id, title: "Test", text: "old body")
    let host = DocumentToolHost(
      documentID: id, snapshot: { snapshot },
      replace: { _, _ in
        XCTFail("A cancelled edit reached the buffer")
        return false
      })
    source.revision.withLock { $0 = snapshot.revision }
    XCTAssertTrue(
      thread.send(
        text: "Change old to new", host: Self.workspace(host), provider: .apiKey("fixture"),
        configuration: Self.configuration))
    let expiry = ContinuousClock.now.advanced(by: .seconds(2))
    while thread.pendingApproval == nil, thread.isStreaming, ContinuousClock.now < expiry {
      try await Task.sleep(for: .milliseconds(5))
    }
    guard let approval = thread.pendingApproval else {
      thread.cancel()
      return XCTFail("No edit approval was presented")
    }
    let task = thread.lastSendTask
    thread.cancel()
    thread.resolveApproval(approval, approved: true)
    await task?.value
    XCTAssertEqual(source.bodies.withLock { $0.count }, 1)
    XCTAssertEqual(thread.draft, "Change old to new")
    XCTAssertFalse(host.isActive())
  }

  func testAnthropicMessagesStillStreamsThroughTheNativeRuntime() async throws {
    let calls = Mutex<[URLRequest]>([])
    let agent = AskAgentRuntime(send: { request in
      calls.withLock { $0.append(request) }
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#
        )
        continuation.yield(
          #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello."}}"#
        )
        continuation.yield(#"data: {"type":"content_block_stop","index":0}"#)
        continuation.yield(#"data: {"type":"message_stop"}"#)
        continuation.finish()
      }
    })
    let thread = AskThread(makeAgent: { agent })
    let configuration = AskProviderConfiguration(
      wire: "anthropic-messages", endpoint: "https://example.test/v1/messages",
      model: "fixture", apiKey: "fixture")
    XCTAssertTrue(
      thread.send(
        text: "Hello", host: Self.workspace(AskDocumentFixture.host(text: "")),
        provider: .apiKey("fixture"), configuration: configuration))
    await thread.lastSendTask?.value
    XCTAssertEqual(thread.turns.last?.text, "Hello.")
    XCTAssertEqual(thread.phase, .completed)
    let request = try XCTUnwrap(calls.withLock { $0.first })
    XCTAssertEqual(request.url?.path, "/v1/messages")
    XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fixture")
  }

  private static let configuration = AskProviderConfiguration(
    wire: "openai-responses", endpoint: "https://example.test/v1/responses", model: "fixture",
    apiKey: "fixture")

  private static func workspace(_ host: DocumentToolHost) -> WorkspaceToolHost {
    WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { _ in false }, readFile: { _ in "" },
      initialDocument: ("draft", host))
  }
}

private final class ResponsesFixture: Sendable {
  let bodies = Mutex<[Data]>([])
  let revision = Mutex("")

  func send(_ request: URLRequest) throws -> AskAgentRuntime.Lines {
    let index = bodies.withLock {
      $0.append(request.httpBody ?? Data())
      return $0.count
    }
    let output: [[String: Any]]
    if index == 1 {
      let revision = revision.withLock { $0 }
      let arguments = try JSONSerialization.data(withJSONObject: [
        "revision": revision, "old_text": "old", "new_text": "new",
      ])
      output = [
        [
          "type": "function_call", "name": "document_replace", "call_id": "edit-1",
          "arguments": String(decoding: arguments, as: UTF8.self),
        ]
      ]
    } else {
      output = [["type": "message", "content": [["type": "output_text", "text": "Edited."]]]]
    }

    let response = try JSONSerialization.data(withJSONObject: [
      "type": "response.completed", "response": ["id": "fixture-\(index)", "output": output],
    ])
    return AskAgentRuntime.Lines { continuation in
      if index == 2 {
        continuation.yield(#"data: {"type":"response.output_text.delta","delta":"Edited."}"#)
      }
      continuation.yield("data: " + String(decoding: response, as: UTF8.self))
      continuation.finish()
    }
  }
}
