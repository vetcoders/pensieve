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

  func testReasoningAndRefusalItemsNeverLeakIntoAnswerAndEmptyOutputFallsBackToDeltas() async throws
  {
    let requests = Mutex<[URLRequest]>([])
    let agent = AskAgentRuntime(send: { request in
      requests.withLock { $0.append(request) }
      let completed = try JSONSerialization.data(withJSONObject: [
        "type": "response.completed",
        "response": [
          "id": "resp-cot-1",
          "status": "completed",
          "output": [
            [
              "type": "reasoning",
              "id": "rs_123",
              "content": [["type": "reasoning_text", "text": "Let's think step by step. "]],
              "summary": [["type": "summary_text", "text": "Hidden summary."]],
            ],
            [
              "type": "message",
              "id": "msg_123",
              "content": [
                ["type": "refusal", "refusal": "REFUSAL_SHOULD_NOT_CONCAT"],
                ["type": "output_text", "text": "Masz rację — oto czysta odpowiedź."],
              ],
            ],
          ],
        ],
      ])
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.reasoning_text.delta","delta":"Let's think step by step. "}"#)
        continuation.yield(
          #"data: {"type":"response.output_text.delta","delta":"Masz rację — oto czysta odpowiedź."}"#
        )
        continuation.yield("data: " + String(decoding: completed, as: UTF8.self))
        continuation.finish()
      }
    })
    let thread = AskThread(makeAgent: { agent })
    XCTAssertTrue(
      thread.send(
        text: "Sprawdź to", host: Self.workspace(AskDocumentFixture.host(text: "body")),
        provider: .apiKey("fixture"), configuration: Self.configuration))
    await thread.lastSendTask?.value
    XCTAssertEqual(thread.phase, .completed)
    XCTAssertEqual(thread.turns.last?.text, "Masz rację — oto czysta odpowiedź.")
    XCTAssertFalse(thread.turns.last?.text.contains("Let's think") == true)
    XCTAssertFalse(thread.turns.last?.text.contains("REFUSAL_SHOULD_NOT_CONCAT") == true)

    // Fallback to streamed deltas when response.completed omits output items.
    let deltaFallbackAgent = AskAgentRuntime(send: { _ in
      AskAgentRuntime.Lines { continuation in
        continuation.yield(#"data: {"type":"response.output_text.delta","delta":"Streamed "}"#)
        continuation.yield(#"data: {"type":"response.output_text.delta","delta":"fallback."}"#)
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"resp-2","status":"completed","output":[]}}"#
        )
        continuation.finish()
      }
    })
    let thread2 = AskThread(makeAgent: { deltaFallbackAgent })
    XCTAssertTrue(
      thread2.send(
        text: "Hi", host: Self.workspace(AskDocumentFixture.host(text: "")),
        provider: .apiKey("fixture"), configuration: Self.configuration))
    await thread2.lastSendTask?.value
    XCTAssertEqual(thread2.turns.last?.text, "Streamed fallback.")
  }

  func testStatelessStoreFalseIncludesEncryptedReasoningAndSanitizesReplayItems() async throws {
    let rawBodies = Mutex<[Data]>([])
    let agent = AskAgentRuntime(send: { request in
      let round = rawBodies.withLock {
        $0.append(request.httpBody ?? Data())
        return $0.count
      }
      if round == 1 {
        let completed = try JSONSerialization.data(withJSONObject: [
          "type": "response.completed",
          "response": [
            "id": "resp-r1",
            "status": "completed",
            "output": [
              [
                "type": "reasoning",
                "id": "rs_bare",
                "summary": [["type": "summary_text", "text": "bare without encrypted_content"]],
              ],
              [
                "type": "reasoning",
                "id": "rs_enc",
                "summary": [],
                "encrypted_content": "enc_blob_xyz",
              ],
              [
                "type": "function_call",
                "id": "fc_999",
                "status": "completed",
                "name": "workspace_list",
                "call_id": "call-list-1",
                "arguments": "{}",
              ],
            ],
          ],
        ])
        return AskAgentRuntime.Lines { continuation in
          continuation.yield("data: " + String(decoding: completed, as: UTF8.self))
          continuation.finish()
        }
      }
      let final = try JSONSerialization.data(withJSONObject: [
        "type": "response.completed",
        "response": [
          "id": "resp-r2",
          "status": "completed",
          "output": [
            ["type": "message", "content": [["type": "output_text", "text": "Listed."]]]
          ],
        ],
      ])
      return AskAgentRuntime.Lines { continuation in
        continuation.yield("data: " + String(decoding: final, as: UTF8.self))
        continuation.finish()
      }
    })

    let host = WorkspaceToolHost(
      search: { _, _ in "{}" },
      containsPath: { $0 == "/ws/doc.md" },
      readFile: { _ in "content" },
      initialDocument: ("/ws/doc.md", AskDocumentFixture.host(text: "content")),
      listFiles: { ["/ws/doc.md", "/ws/second.md"] })
    let thread = AskThread(
      context: AskContext(
        roots: [URL(fileURLWithPath: "/ws")],
        files: [DocumentRef(id: URL(fileURLWithPath: "/ws/doc.md"))]),
      makeAgent: { agent })
    XCTAssertTrue(
      thread.send(
        text: "What files do I have?", host: host, provider: .apiKey("fixture"),
        configuration: Self.configuration))
    await thread.lastSendTask?.value

    XCTAssertEqual(thread.phase, .completed)
    XCTAssertEqual(thread.turns.last?.text, "Listed.")

    let captured = try rawBodies.withLock { $0 }.map { data in
      try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    XCTAssertEqual(captured.count, 2)

    // Verify R4: include reasoning.encrypted_content on store: false.
    XCTAssertEqual(captured[0]["store"] as? Bool, false)
    XCTAssertEqual(captured[0]["include"] as? [String], ["reasoning.encrypted_content"])

    // Verify R2: instructions include active document, files, roots, and workspace_list tool.
    let instructions = try XCTUnwrap(captured[0]["instructions"] as? String)
    XCTAssertTrue(instructions.contains("/ws/doc.md"))
    XCTAssertTrue(instructions.contains("workspace_list"))
    let tools = try XCTUnwrap(captured[0]["tools"] as? [[String: Any]])
    XCTAssertTrue(tools.contains { ($0["name"] as? String) == "workspace_list" })

    // Verify R4 replay: bare reasoning dropped, encrypted reasoning kept WITHOUT rs_ id,
    // function_call kept WITHOUT fc_ id, and function_call_output contains listed files.
    let secondInput = try XCTUnwrap(captured[1]["input"] as? [[String: Any]])
    let reasoningItems = secondInput.filter { ($0["type"] as? String) == "reasoning" }
    XCTAssertEqual(reasoningItems.count, 1)
    XCTAssertEqual(reasoningItems.first?["encrypted_content"] as? String, "enc_blob_xyz")
    XCTAssertNil(reasoningItems.first?["id"], "rs_ server IDs must be stripped on store:false")
    let callItems = secondInput.filter { ($0["type"] as? String) == "function_call" }
    XCTAssertEqual(callItems.count, 1)
    XCTAssertNil(callItems.first?["id"], "fc_ server IDs must be stripped on store:false")
    let toolOut = try XCTUnwrap(secondInput.last)
    XCTAssertEqual(toolOut["type"] as? String, "function_call_output")
    let outputString = try XCTUnwrap(toolOut["output"] as? String)
    let outputJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(outputString.utf8)) as? [String: Any])
    XCTAssertEqual(outputJSON["files"] as? [String], ["/ws/doc.md", "/ws/second.md"])
    XCTAssertEqual(outputJSON["active_document"] as? String, "/ws/doc.md")
  }

  func testAskLazilyLoadsAPIKeyFromKeychainAndSupportsSelectionBriefing() async throws {
    let (defaults, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.ask-lazy-keychain")
    let headers = Mutex<[String?]>([])
    let instructionsSeen = Mutex<String?>(nil)
    let keychain = StubAskAPIKeyStore(value: "keychain-live-secret")
    let seedSettings = ProviderSettings(
      defaults: defaults,
      keychain: keychain,
      environment: StubAskEnvironment([:]))
    seedSettings.endpoint = "https://api.libraxis.com/v1/responses"
    seedSettings.model = "assistant-medium"
    seedSettings.apiKey = "keychain-live-secret"
    try seedSettings.save()

    let agent = AskAgentRuntime(
      send: { request in
        headers.withLock { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
        if let body = request.httpBody,
          let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        {
          instructionsSeen.withLock { $0 = json["instructions"] as? String }
        }
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"r1","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"OK"}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: StubAskEnvironment([:]),
      apiKeyStore: keychain,
      defaultsSuiteName: suite)

    let docID = UUID()
    let docHost = DocumentToolHost(
      documentID: docID,
      snapshot: { AskDocumentSnapshot(id: docID, title: "Ledger", text: "alpha beta") },
      replace: { _, _ in false },
      metadata: {
        AskDocumentMetadata(title: "Ledger", hasActiveSelection: true, selectionUTF16Length: 10)
      })
    let workspace = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { $0 == "/ws/ledger.md" }, readFile: { _ in "" },
      initialDocument: ("/ws/ledger.md", docHost),
      listFiles: { ["/ws/ledger.md"] })

    let config = AskProviderConfiguration(
      wire: "openai-responses", endpoint: "https://api.libraxis.com/v1/responses",
      model: "assistant-medium", apiKey: "", hasSavedAPIKey: true)
    let thread = AskThread(
      context: AskContext(files: [DocumentRef(id: URL(fileURLWithPath: "/ws/ledger.md"))]),
      makeAgent: { agent })
    XCTAssertTrue(
      thread.send(
        text: "Edit selection", host: workspace, provider: .apiKey(""), configuration: config))
    await thread.lastSendTask?.value

    XCTAssertEqual(thread.phase, .completed)
    XCTAssertEqual(headers.withLock { $0 }, ["Bearer keychain-live-secret"])
    let instructions = try XCTUnwrap(instructionsSeen.withLock { $0 })
    XCTAssertTrue(instructions.contains("Ledger"))
    XCTAssertTrue(instructions.contains("Active editor selection: YES (10 UTF-16 chars)"))
  }

  func testAskOAuth401RefreshesTokenAndRetriesOnce() async throws {
    let authHeaders = Mutex<[String?]>([])
    let acceptHeaders = Mutex<[String?]>([])
    let attempt = Mutex(0)
    let env = StubAskEnvironment([
      "LLM_XAI_ACCOUNT_TOKENS":
        #"{"provider":"xai-responses","access_token":"stale-grok","refresh_token":"grok-refresh"}"#
    ])
    let tokenStore = KeychainOAuthAccountTokenStore(allowSystemKeychain: false)

    let agent = AskAgentRuntime(
      send: { request in
        authHeaders.withLock { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
        acceptHeaders.withLock { $0.append(request.value(forHTTPHeaderField: "Accept")) }
        let current = attempt.withLock {
          $0 += 1
          return $0
        }
        if current == 1 {
          throw ResponsesTransportError.httpStatus(code: 401, message: "token expired")
        }
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"r-grok","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Recovered after refresh."}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: env,
      tokens: tokenStore,
      refreshRequest: { request in
        let response = HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(#"{"access_token":"fresh-grok","expires_in":3600}"#.utf8), response)
      })

    let thread = AskThread(makeAgent: { agent })
    XCTAssertTrue(
      thread.send(
        text: "Hello Grok", host: Self.workspace(AskDocumentFixture.host(text: "")),
        provider: .grok(accountAuthorized: true)))
    await thread.lastSendTask?.value

    XCTAssertEqual(thread.phase, .completed)
    XCTAssertEqual(thread.turns.last?.text, "Recovered after refresh.")
    XCTAssertEqual(authHeaders.withLock { $0 }, ["Bearer stale-grok", "Bearer fresh-grok"])
    XCTAssertEqual(acceptHeaders.withLock { $0 }, ["text/event-stream", "text/event-stream"])
  }

  func testAskSurfacesRealSSEAndIncompleteErrorDetails() async throws {
    let failingAgent = AskAgentRuntime(send: { _ in
      AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"#
        )
        continuation.finish()
      }
    })
    let thread = AskThread(makeAgent: { failingAgent })
    XCTAssertTrue(
      thread.send(
        text: "Write a lot", host: Self.workspace(AskDocumentFixture.host(text: "")),
        provider: .apiKey("fixture"), configuration: Self.configuration))
    await thread.lastSendTask?.value
    XCTAssertTrue(thread.lastError?.contains("max_output_tokens") == true)
  }

  func testAskSupportsMoreThanTwelveToolRounds() async throws {
    let roundCounter = Mutex(0)
    let agent = AskAgentRuntime(send: { _ in
      let round = roundCounter.withLock {
        $0 += 1
        return $0
      }
      if round <= 15 {
        let completed = try JSONSerialization.data(withJSONObject: [
          "type": "response.completed",
          "response": [
            "id": "r-\(round)",
            "status": "completed",
            "output": [
              [
                "type": "function_call",
                "name": "workspace_list",
                "call_id": "call-\(round)",
                "arguments": "{}",
              ]
            ],
          ],
        ])
        return AskAgentRuntime.Lines { continuation in
          continuation.yield("data: " + String(decoding: completed, as: UTF8.self))
          continuation.finish()
        }
      }
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"r-done","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Completed after 15 rounds."}]}]}}"#
        )
        continuation.finish()
      }
    })
    let thread = AskThread(makeAgent: { agent })
    XCTAssertTrue(
      thread.send(
        text: "Multi-step edit", host: Self.workspace(AskDocumentFixture.host(text: "body")),
        provider: .apiKey("fixture"), configuration: Self.configuration))
    await thread.lastSendTask?.value
    XCTAssertEqual(thread.phase, .completed)
    XCTAssertEqual(thread.turns.last?.text, "Completed after 15 rounds.")
    XCTAssertEqual(roundCounter.withLock { $0 }, 16)
  }

  func testApprovalRequestNamesHostBoundDocumentDespiteClaimedPathAndValidApprovalEditsA()
    async throws
  {
    let idA = UUID()
    var textA = "alpha in A"
    let hostA = DocumentToolHost(
      documentID: idA,
      snapshot: { AskDocumentSnapshot(id: idA, title: "A.md", text: textA) },
      replace: { expected, replacement in
        guard textA == expected else { return false }
        textA = replacement
        return true
      })
    let revisionA = AskDocumentSnapshot(id: idA, title: "A.md", text: textA).revision
    let workspace = WorkspaceToolHost(
      search: { _, _ in "{}" },
      containsPath: { $0 == "/ws/A.md" },
      readFile: { _ in "" },
      initialDocument: ("/ws/A.md", hostA))

    let round = Mutex(0)
    let agent = AskAgentRuntime(send: { _ in
      let current = round.withLock {
        $0 += 1
        return $0
      }
      if current == 1 {
        let arguments = try JSONSerialization.data(withJSONObject: [
          "path": "/ws/B.md",
          "revision": revisionA,
          "old_text": "alpha in A",
          "new_text": "updated in A",
        ])
        let completed = try JSONSerialization.data(withJSONObject: [
          "type": "response.completed",
          "response": [
            "id": "r1",
            "status": "completed",
            "output": [
              [
                "type": "function_call",
                "name": "document_replace",
                "call_id": "edit-a",
                "arguments": String(decoding: arguments, as: UTF8.self),
              ]
            ],
          ],
        ])
        return AskAgentRuntime.Lines { continuation in
          continuation.yield("data: " + String(decoding: completed, as: UTF8.self))
          continuation.finish()
        }
      }
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"r2","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Updated A."}]}]}}"#
        )
        continuation.finish()
      }
    })

    let listener = GatedAskListener()
    var config = Self.configuration
    config.selection = .apiKey("fixture")
    let turn = Task {
      try await agent.streamWorkspace(
        text: "Edit A", threadId: "thread-a", workspace: workspace, provider: config,
        listener: listener)
    }

    await listener.approvalArrived.wait()
    let approval = try XCTUnwrap(listener.approvalRequest)
    XCTAssertEqual(approval.document, "/ws/A.md")
    XCTAssertEqual(textA, "alpha in A")

    XCTAssertTrue(
      agent.resolveToolApproval(
        sessionId: approval.sessionId, threadId: approval.threadId, callId: approval.callId,
        approved: true, remember: false))
    let reply = try await turn.value
    XCTAssertEqual(reply, "Updated A.")
    XCTAssertEqual(textA, "updated in A")
  }

  func testMalformedReplaceArgumentsAreRefusedEvenWhenApprovedProgrammatically() async throws {
    let idA = UUID()
    let textA = "alpha in A"
    let hostA = DocumentToolHost(
      documentID: idA,
      snapshot: { AskDocumentSnapshot(id: idA, title: "A.md", text: textA) },
      replace: { _, _ in
        XCTFail("malformed arguments must never reach replace")
        return false
      })
    let workspace = WorkspaceToolHost(
      search: { _, _ in "{}" },
      containsPath: { $0 == "/ws/A.md" },
      readFile: { _ in "" },
      initialDocument: ("/ws/A.md", hostA))

    let bodies = Mutex<[Data]>([])
    let agent = AskAgentRuntime(send: { request in
      let current = bodies.withLock {
        $0.append(request.httpBody ?? Data())
        return $0.count
      }
      if current == 1 {
        let completed = try JSONSerialization.data(withJSONObject: [
          "type": "response.completed",
          "response": [
            "id": "r1",
            "status": "completed",
            "output": [
              [
                "type": "function_call",
                "name": "document_replace",
                "call_id": "edit-malformed",
                "arguments": #"{"old_text":"alpha in A","new_text":"mutated"}"#,
              ]
            ],
          ],
        ])
        return AskAgentRuntime.Lines { continuation in
          continuation.yield("data: " + String(decoding: completed, as: UTF8.self))
          continuation.finish()
        }
      }
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"r2","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Declined."}]}]}}"#
        )
        continuation.finish()
      }
    })

    let listener = GatedAskListener()
    var config = Self.configuration
    config.selection = .apiKey("fixture")
    let turn = Task {
      try await agent.streamWorkspace(
        text: "Edit", threadId: "thread-malformed", workspace: workspace, provider: config,
        listener: listener)
    }

    await listener.approvalArrived.wait()
    let approval = try XCTUnwrap(listener.approvalRequest)
    XCTAssertTrue(
      agent.resolveToolApproval(
        sessionId: approval.sessionId, threadId: approval.threadId, callId: approval.callId,
        approved: true, remember: false))
    let reply = try await turn.value
    XCTAssertEqual(reply, "Declined.")
    XCTAssertEqual(textA, "alpha in A")

    let secondBody = try XCTUnwrap(bodies.withLock { $0.last })
    let secondJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
    let input = try XCTUnwrap(secondJSON["input"] as? [[String: Any]])
    let output = try XCTUnwrap(input.last?["output"] as? String)
    XCTAssertTrue(output.contains("declined"))
  }

  func testRebindingFromAToBDuringApprovalPreservesBothBuffers() async throws {
    let idA = UUID()
    let idB = UUID()
    var textA = "alpha in A"
    var textB = "beta in B"
    let hostA = DocumentToolHost(
      documentID: idA,
      snapshot: { AskDocumentSnapshot(id: idA, title: "A.md", text: textA) },
      replace: { expected, replacement in
        guard textA == expected else { return false }
        textA = replacement
        return true
      })
    let hostB = DocumentToolHost(
      documentID: idB,
      snapshot: { AskDocumentSnapshot(id: idB, title: "B.md", text: textB) },
      replace: { expected, replacement in
        guard textB == expected else { return false }
        textB = replacement
        return true
      })
    let revisionB = AskDocumentSnapshot(id: idB, title: "B.md", text: textB).revision
    let workspace = WorkspaceToolHost(
      search: { _, _ in "{}" },
      containsPath: { $0 == "/ws/A.md" || $0 == "/ws/B.md" },
      readFile: { _ in "" },
      initialDocument: ("/ws/A.md", hostA),
      openDocument: { path, _ in
        guard path == "/ws/B.md" else {
          throw AskAgentError.failure(msg: "unexpected open path")
        }
        return hostB
      })

    let bodies = Mutex<[Data]>([])
    let agent = AskAgentRuntime(send: { request in
      let current = bodies.withLock {
        $0.append(request.httpBody ?? Data())
        return $0.count
      }
      if current == 1 {
        let arguments = try JSONSerialization.data(withJSONObject: [
          "revision": revisionB,
          "old_text": "beta in B",
          "new_text": "CORRUPTED B",
        ])
        let completed = try JSONSerialization.data(withJSONObject: [
          "type": "response.completed",
          "response": [
            "id": "r1",
            "status": "completed",
            "output": [
              [
                "type": "function_call",
                "name": "document_replace",
                "call_id": "edit-rebind",
                "arguments": String(decoding: arguments, as: UTF8.self),
              ]
            ],
          ],
        ])
        return AskAgentRuntime.Lines { continuation in
          continuation.yield("data: " + String(decoding: completed, as: UTF8.self))
          continuation.finish()
        }
      }
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"r2","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Rebind rejected."}]}]}}"#
        )
        continuation.finish()
      }
    })

    let listener = GatedAskListener()
    var config = Self.configuration
    config.selection = .apiKey("fixture")
    let turn = Task {
      try await agent.streamWorkspace(
        text: "Edit", threadId: "thread-rebind", workspace: workspace, provider: config,
        listener: listener)
    }

    await listener.approvalArrived.wait()
    let approval = try XCTUnwrap(listener.approvalRequest)
    XCTAssertEqual(approval.document, "/ws/A.md")

    _ = try await workspace.execute(
      name: "document_open", argumentsJson: #"{"path":"/ws/B.md"}"#)

    XCTAssertTrue(
      agent.resolveToolApproval(
        sessionId: approval.sessionId, threadId: approval.threadId, callId: approval.callId,
        approved: true, remember: false))
    let reply = try await turn.value
    XCTAssertEqual(reply, "Rebind rejected.")
    XCTAssertEqual(textA, "alpha in A")
    XCTAssertEqual(textB, "beta in B")

    let secondBody = try XCTUnwrap(bodies.withLock { $0.last })
    let secondJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
    let input = try XCTUnwrap(secondJSON["input"] as? [[String: Any]])
    let output = try XCTUnwrap(input.last?["output"] as? String)
    XCTAssertTrue(output.contains("The document bound to Ask changed"))
  }

  func testCompletedSSEToolCallSurfacesApprovalAndCancelsTransportBeforeEOF() async throws {
    let id = UUID()
    let host = DocumentToolHost(
      documentID: id,
      snapshot: { AskDocumentSnapshot(id: id, title: "A.md", text: "old") },
      replace: { _, _ in false })
    let revision = AskDocumentSnapshot(id: id, title: "A.md", text: "old").revision
    let workspace = WorkspaceToolHost(
      search: { _, _ in "{}" },
      containsPath: { $0 == "/ws/A.md" },
      readFile: { _ in "" },
      initialDocument: ("/ws/A.md", host))

    let transportCancelled = StreamGate()
    let pulledAfterCompletion = Mutex(false)
    let eofReached = Mutex(false)
    let round = Mutex(0)
    let agent = AskAgentRuntime(send: { _ in
      let current = round.withLock {
        $0 += 1
        return $0
      }
      if current == 1 {
        let arguments = try JSONSerialization.data(withJSONObject: [
          "revision": revision, "old_text": "old", "new_text": "new",
        ])
        let completed = try JSONSerialization.data(withJSONObject: [
          "type": "response.completed",
          "response": [
            "id": "resp-early",
            "status": "completed",
            "output": [
              [
                "type": "function_call",
                "name": "document_replace",
                "call_id": "edit-early",
                "arguments": String(decoding: arguments, as: UTF8.self),
              ]
            ],
          ],
        ])
        let line = "data: " + String(decoding: completed, as: UTF8.self)
        let step = AtomicCounter()
        return AskAgentRuntime.Lines(
          unfolding: {
            switch step.next() {
            case 0:
              return ": keepalive"
            case 1:
              return line
            case 2:
              pulledAfterCompletion.withLock { $0 = true }
              return ": keepalive"
            default:
              eofReached.withLock { $0 = true }
              return nil
            }
          },
          onCancel: {
            transportCancelled.open()
          })
      }
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"resp-2","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Done."}]}]}}"#
        )
        continuation.finish()
      }
    })

    let listener = GatedAskListener()
    var config = Self.configuration
    config.selection = .apiKey("fixture")
    let turn = Task {
      try await agent.streamWorkspace(
        text: "Edit", threadId: "thread-early", workspace: workspace, provider: config,
        listener: listener)
    }

    await listener.approvalArrived.wait()
    let approval = try XCTUnwrap(listener.approvalRequest)
    XCTAssertEqual(approval.callId, "edit-early")
    XCTAssertEqual(approval.document, "/ws/A.md")
    XCTAssertTrue(
      transportCancelled.isOpened,
      "stream transport must cancel immediately after valid response.completed")
    XCTAssertFalse(
      pulledAfterCompletion.withLock { $0 },
      "Ask must not read subsequent heartbeats after response.completed")
    XCTAssertFalse(eofReached.withLock { $0 }, "Ask must resolve before EOF")

    XCTAssertTrue(
      agent.resolveToolApproval(
        sessionId: approval.sessionId, threadId: approval.threadId, callId: approval.callId,
        approved: false, remember: false))
    let reply = try await turn.value
    XCTAssertEqual(reply, "Done.")
  }

  func testEmptyResponseCompletedEnvelopeDoesNotSettleTurn() async throws {
    let pulledAfterEmpty = Mutex(false)
    let agent = AskAgentRuntime(send: { _ in
      let step = AtomicCounter()
      return AskAgentRuntime.Lines(unfolding: {
        switch step.next() {
        case 0:
          return #"data: {"type":"response.output_text.delta","delta":"partial"}"#
        case 1:
          return #"data: {"type":"response.completed","response":{}}"#
        default:
          pulledAfterEmpty.withLock { $0 = true }
          return nil
        }
      })
    })

    let listener = GatedAskListener()
    var config = Self.configuration
    config.selection = .apiKey("fixture")
    do {
      _ = try await agent.streamWorkspace(
        text: "Hello", threadId: "thread-empty-envelope",
        workspace: Self.workspace(AskDocumentFixture.host(text: "")),
        provider: config, listener: listener)
      XCTFail("an empty response.completed envelope must not settle the turn")
    } catch let error as AskAgentError {
      XCTAssertEqual(
        error, .failure(msg: "The provider closed the response before completion."))
    }
    XCTAssertTrue(
      pulledAfterEmpty.withLock { $0 },
      "receiver must keep reading past an empty response.completed envelope")
  }

  func testPlainJSONResponseOverOpenStreamResolvesOnlyAfterEOF() async throws {
    let plainLineConsumed = StreamGate()
    let allowEOF = StreamGate()
    let transportCancelled = StreamGate()
    let eofDelivered = Mutex(false)
    let agent = AskAgentRuntime(send: { _ in
      let step = AtomicCounter()
      return AskAgentRuntime.Lines(
        unfolding: {
          if step.next() == 0 {
            return
              #"{"id":"resp-plain","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Plain JSON answer."}]}]}"#
          }
          plainLineConsumed.open()
          await allowEOF.wait()
          eofDelivered.withLock { $0 = true }
          return nil
        },
        onCancel: {
          transportCancelled.open()
          allowEOF.open()
        })
    })

    let listener = GatedAskListener()
    var config = Self.configuration
    config.selection = .apiKey("fixture")
    let turn = Task {
      try await agent.streamWorkspace(
        text: "Plain JSON", threadId: "thread-plain-json",
        workspace: Self.workspace(AskDocumentFixture.host(text: "")),
        provider: config, listener: listener)
    }

    await plainLineConsumed.wait()
    XCTAssertFalse(listener.didFinish, "plain JSON must not resolve before EOF")
    XCTAssertFalse(transportCancelled.isOpened, "plain JSON must not cancel before EOF")
    XCTAssertFalse(eofDelivered.withLock { $0 })

    allowEOF.open()
    let reply = try await turn.value
    XCTAssertEqual(reply, "Plain JSON answer.")
    XCTAssertTrue(listener.didFinish)
    XCTAssertTrue(eofDelivered.withLock { $0 })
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

private struct StubAskAPIKeyStore: ProviderAPIKeyStoring {
  let value: String?
  func loadAPIKey() throws -> String? { value }
  func storeAPIKey(_ apiKey: String) throws {}
  func deleteAPIKey() throws {}
}

private final class StubAskEnvironment: ProviderEnvironmentManaging {
  private let values: Mutex<[String: String]>
  init(_ initial: [String: String]) { self.values = Mutex(initial) }
  func value(forKey key: String) -> String? { values.withLock { $0[key] } }
  func setValue(_ value: String, forKey key: String) throws {
    values.withLock { $0[key] = value }
  }
  func removeValue(forKey key: String) throws {
    _ = values.withLock { $0.removeValue(forKey: key) }
  }
}

private final class AtomicCounter: Sendable {
  private let value = Mutex(0)

  func next() -> Int {
    value.withLock { current in
      let result = current
      current += 1
      return result
    }
  }
}

private final class StreamGate: Sendable {
  private struct State: Sendable {
    var opened = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }
  private let state = Mutex(State())

  var isOpened: Bool { state.withLock { $0.opened } }

  func open() {
    let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
      guard !current.opened else { return [] }
      current.opened = true
      let pending = current.waiters
      current.waiters.removeAll()
      return pending
    }
    for waiter in waiters { waiter.resume() }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let immediate = state.withLock { current -> Bool in
        if current.opened { return true }
        current.waiters.append(continuation)
        return false
      }
      if immediate { continuation.resume() }
    }
  }
}

private final class GatedAskListener: AskAgentListening, Sendable {
  private struct State: Sendable {
    var approvalRequest: AskToolApprovalRequest?
    var didFinish = false
  }
  private let state = Mutex(State())
  let approvalArrived = StreamGate()

  var approvalRequest: AskToolApprovalRequest? { state.withLock { $0.approvalRequest } }
  var didFinish: Bool { state.withLock { $0.didFinish } }

  func onTextDelta(delta: String) {}
  func onTextDone(text: String) {}
  func onToolExecuting(name: String, id: String) {}
  func onToolResult(name: String, id: String, summary: String, isError: Bool) {}
  func onToolApprovalRequested(request: AskToolApprovalRequest) {
    state.withLock { $0.approvalRequest = request }
    approvalArrived.open()
  }
  func onDone() { state.withLock { $0.didFinish = true } }
  func onError(message: String) {}
}
