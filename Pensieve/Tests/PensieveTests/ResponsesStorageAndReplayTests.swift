import CoreFoundation
import Foundation
import Synchronization
import XCTest

@testable import Pensieve

final class ResponsesStorageAndReplayTests: XCTestCase {
  func testAPIKeyAutocompleteReplaysAcceptedLedgerIgnoresLegacyIDAndSetsStoreFalse() async throws {
    let (_, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.responses-autocomplete")
    let env = ReplayEnvironment([
      "LLM_ASSISTIVE_PROVIDER": "openai-responses",
      "LLM_ASSISTIVE_ENDPOINT": "https://api.openai.com/v1/responses",
      "LLM_ASSISTIVE_MODEL": "gpt-test",
      "LLM_ASSISTIVE_API_KEY": "test-key",
    ])
    let bodies = BodyRecorder()
    let runtime = AIProviderRuntime(environment: env, laneChoiceSuiteName: suite) { request in
      bodies.record(request)
      return (
        Data(#"{"id":"resp-new","status":"completed","output_text":" next"}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }

    let fingerprint = ProviderFingerprint(
      shape: .openAIResponses,
      endpoint: "https://api.openai.com/v1/responses",
      model: "gpt-test")
    let session = DocumentAISession(
      documentID: "doc-auto",
      providerFingerprint: fingerprint,
      acceptedTurns: [AcceptedAITurn(input: "accepted-in-1", output: "accepted-out-1")],
      continuation: .openAI(previousResponseID: "resp-legacy-id"))

    let candidate = try await runtime.complete(
      context: AutocompleteContext(beforeCursor: "Current", afterCursor: ""),
      maxTokens: 24,
      session: session,
      documentRevision: 2,
      replacementRange: NSRange(location: 7, length: 0))

    XCTAssertEqual(candidate.text, " next")
    XCTAssertEqual(candidate.pendingContinuation, .none)
    XCTAssertTrue(candidate.invalidatedOpaqueContinuation)

    let captured = try bodies.jsonObjects()
    XCTAssertEqual(captured.count, 1)
    let body = try XCTUnwrap(captured.first)
    try assertStoreIsJSONFalseAndNoPreviousResponseID(body)

    let input = try XCTUnwrap(body["input"] as? [[String: Any]])
    XCTAssertEqual(input.count, 3)
    XCTAssertEqual(input[0]["role"] as? String, "user")
    XCTAssertEqual(
      (input[0]["content"] as? [[String: Any]])?.first?["text"] as? String, "accepted-in-1")
    XCTAssertEqual(input[1]["role"] as? String, "assistant")
    XCTAssertEqual(
      (input[1]["content"] as? [[String: Any]])?.first?["text"] as? String, "accepted-out-1")
    XCTAssertEqual(input[2]["role"] as? String, "user")
  }

  func testAPIKeyRewriteReplaysAcceptedLedgerIgnoresLegacyIDAndSetsStoreFalse() async throws {
    let (_, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.responses-rewrite")
    let env = ReplayEnvironment([
      "LLM_ASSISTIVE_PROVIDER": "openai-responses",
      "LLM_ASSISTIVE_ENDPOINT": "https://api.openai.com/v1/responses",
      "LLM_ASSISTIVE_MODEL": "gpt-test",
      "LLM_ASSISTIVE_API_KEY": "test-key",
    ])
    let bodies = BodyRecorder()
    let runtime = AIProviderRuntime(
      environment: env,
      rewritePromptStore: RewritePromptStore(baseDirectory: FileManager.default.temporaryDirectory),
      laneChoiceSuiteName: suite
    ) { request in
      bodies.record(request)
      return (
        Data(#"{"id":"resp-rw","status":"completed","output_text":"Polished."}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }

    let fingerprint = ProviderFingerprint(
      shape: .openAIResponses,
      endpoint: "https://api.openai.com/v1/responses",
      model: "gpt-test")
    let session = DocumentAISession(
      documentID: "doc-rw",
      providerFingerprint: fingerprint,
      acceptedTurns: [AcceptedAITurn(input: "prev-rw-in", output: "prev-rw-out")],
      continuation: .openAI(previousResponseID: "resp-old-rw"))

    let candidate = try await runtime.rewrite(
      context: RewriteContext(
        text: "Rough.", rangeLocation: 0, rangeLength: 6, documentRevision: 3),
      intent: .improve,
      session: session)

    XCTAssertEqual(candidate.text, "Polished.")
    XCTAssertEqual(candidate.pendingContinuation, .none)
    XCTAssertTrue(candidate.invalidatedOpaqueContinuation)

    let captured = try bodies.jsonObjects()
    XCTAssertEqual(captured.count, 1)
    let body = try XCTUnwrap(captured.first)
    try assertStoreIsJSONFalseAndNoPreviousResponseID(body)
    let input = try XCTUnwrap(body["input"] as? [[String: Any]])
    XCTAssertEqual(input.count, 3)
    XCTAssertEqual(
      (input[0]["content"] as? [[String: Any]])?.first?["text"] as? String, "prev-rw-in")
    XCTAssertEqual(
      (input[1]["content"] as? [[String: Any]])?.first?["text"] as? String, "prev-rw-out")
  }

  func testAPIKeyAskSetsStoreFalseAndOmitsPreviousResponseID() async throws {
    let bodies = BodyRecorder()
    let agent = AskAgentRuntime(send: { request in
      bodies.record(request)
      return AskAgentRuntime.Lines { continuation in
        continuation.yield(
          #"data: {"type":"response.completed","response":{"id":"resp-ask","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Reply."}]}]}}"#
        )
        continuation.finish()
      }
    })
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { _ in false }, readFile: { _ in "" })
    let config = AskProviderConfiguration(
      wire: CompletionProviderShape.openAIResponses.rawValue,
      endpoint: "https://api.openai.com/v1/responses",
      model: "gpt-test",
      apiKey: "test-key",
      selection: .apiKey("test-key"))

    let reply = try await agent.streamWorkspace(
      text: "Hello", threadId: "ask-apikey", workspace: host, provider: config,
      listener: ReplayAskListener())
    XCTAssertEqual(reply, "Reply.")

    let captured = try bodies.jsonObjects()
    XCTAssertEqual(captured.count, 1)
    try assertStoreIsJSONFalseAndNoPreviousResponseID(try XCTUnwrap(captured.first))
  }

  func testCodexOAuthCompletionAndRetryAfterRefreshSetStoreFalseAndOmitPreviousResponseID()
    async throws
  {
    let (_, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.codex-completion-store")
    let env = ReplayEnvironment([
      "LLM_OPENAI_ACCOUNT_TOKENS":
        #"{"provider":"openai-responses","access_token":"stale-codex","refresh_token":"codex-refresh"}"#
    ])
    let responsesBodies = BodyRecorder()
    let codexAttempts = Mutex(0)
    let runtime = AIProviderRuntime(environment: env, laneChoiceSuiteName: suite) { request in
      if request.url?.path.contains("oauth/token") == true {
        return (
          Data(#"{"access_token":"fresh-codex","expires_in":3600}"#.utf8),
          Self.httpResponse(for: request, statusCode: 200)
        )
      }
      responsesBodies.record(request)
      let attempt = codexAttempts.withLock {
        $0 += 1
        return $0
      }
      if attempt == 1 {
        return (
          Data(#"{"error":{"message":"expired"}}"#.utf8),
          Self.httpResponse(for: request, statusCode: 401)
        )
      }
      let sse = """
        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp-codex","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":" codex ok"}]}]}}

        """
      return (Data(sse.utf8), Self.httpResponse(for: request, statusCode: 200))
    }

    let completion = try await runtime.complete(
      context: AutocompleteContext(beforeCursor: "Hello", afterCursor: ""), maxTokens: 16)
    XCTAssertEqual(completion, " codex ok")

    let captured = try responsesBodies.jsonObjects()
    XCTAssertEqual(captured.count, 2, "must capture both initial attempt and retry after refresh")
    for body in captured {
      try assertStoreIsJSONFalseAndNoPreviousResponseID(body)
    }
  }

  func testGrokOAuthCompletionAndRetryAfterRefreshSetStoreFalseAndOmitPreviousResponseID()
    async throws
  {
    let (_, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.grok-completion-store")
    let env = ReplayEnvironment([
      "LLM_XAI_ACCOUNT_TOKENS":
        #"{"provider":"xai-responses","access_token":"stale-grok","refresh_token":"grok-refresh"}"#
    ])
    let responsesBodies = BodyRecorder()
    let grokAttempts = Mutex(0)
    let runtime = AIProviderRuntime(environment: env, laneChoiceSuiteName: suite) { request in
      if request.url?.path.contains("oauth2/token") == true {
        return (
          Data(#"{"access_token":"fresh-grok","expires_in":3600}"#.utf8),
          Self.httpResponse(for: request, statusCode: 200)
        )
      }
      responsesBodies.record(request)
      let attempt = grokAttempts.withLock {
        $0 += 1
        return $0
      }
      if attempt == 1 {
        return (
          Data(#"{"error":{"message":"expired"}}"#.utf8),
          Self.httpResponse(for: request, statusCode: 401)
        )
      }
      return (
        Data(#"{"id":"resp-grok","status":"completed","output_text":" grok ok"}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }

    let completion = try await runtime.complete(
      context: AutocompleteContext(beforeCursor: "Hello", afterCursor: ""), maxTokens: 16)
    XCTAssertEqual(completion, " grok ok")

    let captured = try responsesBodies.jsonObjects()
    XCTAssertEqual(captured.count, 2, "must capture both initial attempt and retry after refresh")
    for body in captured {
      try assertStoreIsJSONFalseAndNoPreviousResponseID(body)
    }
  }

  func testCodexOAuthAskAndRetryAfterRefreshSetStoreFalseAndOmitPreviousResponseID() async throws {
    let env = ReplayEnvironment([
      "LLM_OPENAI_ACCOUNT_TOKENS":
        #"{"provider":"openai-responses","access_token":"stale-codex","refresh_token":"codex-refresh"}"#
    ])
    let bodies = BodyRecorder()
    let attempt = Mutex(0)
    let agent = AskAgentRuntime(
      send: { request in
        bodies.record(request)
        let current = attempt.withLock {
          $0 += 1
          return $0
        }
        if current == 1 {
          throw ResponsesTransportError.httpStatus(code: 401, message: "expired")
        }
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"r-codex","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Codex reply."}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: env,
      tokens: KeychainOAuthAccountTokenStore(allowSystemKeychain: false),
      refreshRequest: { request in
        (
          Data(#"{"access_token":"fresh-codex","expires_in":3600}"#.utf8),
          Self.httpResponse(for: request, statusCode: 200)
        )
      })
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { _ in false }, readFile: { _ in "" })
    let config = AskProviderConfiguration(
      wire: "", endpoint: "", model: "", apiKey: "", selection: .codex(accountAuthorized: true))

    let reply = try await agent.streamWorkspace(
      text: "Hello Codex", threadId: "ask-codex", workspace: host, provider: config,
      listener: ReplayAskListener())
    XCTAssertEqual(reply, "Codex reply.")

    let captured = try bodies.jsonObjects()
    XCTAssertEqual(captured.count, 2, "must capture both initial attempt and retry after refresh")
    for body in captured {
      try assertStoreIsJSONFalseAndNoPreviousResponseID(body)
    }
  }

  func testGrokOAuthAskRetriesAfterRefreshAndReplaysFunctionCallAndOutputLocallyWithStoreFalse()
    async throws
  {
    let env = ReplayEnvironment([
      "LLM_XAI_ACCOUNT_TOKENS":
        #"{"provider":"xai-responses","access_token":"stale-grok","refresh_token":"grok-refresh"}"#
    ])
    let bodies = BodyRecorder()
    let callCount = Mutex(0)
    let agent = AskAgentRuntime(
      send: { request in
        bodies.record(request)
        let current = callCount.withLock {
          $0 += 1
          return $0
        }
        if current == 1 {
          throw ResponsesTransportError.httpStatus(code: 401, message: "expired")
        }
        if current == 2 {
          let round1 = try JSONSerialization.data(withJSONObject: [
            "type": "response.completed",
            "response": [
              "id": "resp-grok-tool",
              "status": "completed",
              "output": [
                [
                  "type": "function_call",
                  "id": "fc_grok_server",
                  "status": "completed",
                  "call_id": "grok-call-1",
                  "name": "workspace_list",
                  "arguments": "{}",
                ]
              ],
            ],
          ])
          return AskAgentRuntime.Lines { continuation in
            continuation.yield("data: " + String(decoding: round1, as: UTF8.self))
            continuation.finish()
          }
        }
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"resp-grok-final","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Grok done."}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: env,
      tokens: KeychainOAuthAccountTokenStore(allowSystemKeychain: false),
      refreshRequest: { request in
        (
          Data(#"{"access_token":"fresh-grok","expires_in":3600}"#.utf8),
          Self.httpResponse(for: request, statusCode: 200)
        )
      })
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" },
      containsPath: { $0 == "/ws/notes.md" },
      readFile: { _ in "note text" },
      listFiles: { ["/ws/notes.md"] },
      initialAllowedFileCount: 1)
    let config = AskProviderConfiguration(
      wire: "", endpoint: "", model: "", apiKey: "", selection: .grok(accountAuthorized: true))

    let reply = try await agent.streamWorkspace(
      text: "List files", threadId: "ask-grok-tool", workspace: host, provider: config,
      listener: ReplayAskListener())
    XCTAssertEqual(reply, "Grok done.")

    let captured = try bodies.jsonObjects()
    XCTAssertEqual(captured.count, 3, "attempt 1 (401) + retry after refresh + tool-output round")
    for body in captured {
      try assertStoreIsJSONFalseAndNoPreviousResponseID(body)
    }

    let toolRoundInput = try XCTUnwrap(captured[2]["input"] as? [[String: Any]])
    let replayedCall = try XCTUnwrap(
      toolRoundInput.first { ($0["type"] as? String) == "function_call" })
    XCTAssertEqual(replayedCall["call_id"] as? String, "grok-call-1")
    XCTAssertEqual(replayedCall["name"] as? String, "workspace_list")
    XCTAssertEqual(replayedCall["arguments"] as? String, "{}")
    XCTAssertNil(
      replayedCall["id"], "server function_call id must be stripped for stateless replay")

    let toolOutput = try XCTUnwrap(
      toolRoundInput.first { ($0["type"] as? String) == "function_call_output" })
    XCTAssertEqual(toolOutput["call_id"] as? String, "grok-call-1")
    XCTAssertTrue((toolOutput["output"] as? String)?.contains("/ws/notes.md") == true)
  }

  func testNonResponsesProvidersPreserveNativeRequestFormatsWithoutStoreField() async throws {
    let (_, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.non-responses-format")
    let anthropicEnv = ReplayEnvironment([
      "PENSIEVE_COMPLETION_PROVIDER": "anthropic-messages",
      "LLM_ASSISTIVE_ENDPOINT": "https://api.anthropic.com/v1/messages",
      "LLM_ASSISTIVE_MODEL": "claude-test",
      "LLM_ANTHROPIC_API_KEY": "ant-key",
    ])
    let anthropicBodies = BodyRecorder()
    let anthropicRuntime = AIProviderRuntime(
      environment: anthropicEnv, laneChoiceSuiteName: suite
    ) { request in
      anthropicBodies.record(request)
      return (
        Data(#"{"content":[{"type":"text","text":" ok"}],"stop_reason":"end_turn"}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }
    _ = try await anthropicRuntime.complete(
      context: AutocompleteContext(beforeCursor: "Hello", afterCursor: ""), maxTokens: 16)
    let anthropicBody = try XCTUnwrap(try anthropicBodies.jsonObjects().first)
    XCTAssertNil(anthropicBody["store"])
    XCTAssertNil(anthropicBody["previous_response_id"])
    XCTAssertNotNil(anthropicBody["messages"])
  }

  private func assertStoreIsJSONFalseAndNoPreviousResponseID(
    _ body: [String: Any], file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let rawStore = try XCTUnwrap(
      body["store"], "Responses body must include store: false", file: file, line: line)
    let number = try XCTUnwrap(
      rawStore as? NSNumber, "store must decode as NSNumber boolean", file: file, line: line)
    XCTAssertEqual(
      CFGetTypeID(number), CFBooleanGetTypeID(),
      "store must be JSON boolean false, not numeric 0", file: file, line: line)
    XCTAssertFalse(number.boolValue, "store must be false", file: file, line: line)
    XCTAssertNil(
      body["previous_response_id"], "previous_response_id must be omitted", file: file, line: line)
  }

  private static func httpResponse(for request: URLRequest, statusCode: Int) -> HTTPURLResponse {
    HTTPURLResponse(
      url: request.url!, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
  }
}

private final class ReplayEnvironment: ProviderEnvironmentManaging, Sendable {
  private let values: Mutex<[String: String]>
  init(_ initial: [String: String]) { values = Mutex(initial) }
  func value(forKey key: String) -> String? { values.withLock { $0[key] } }
  func setValue(_ value: String, forKey key: String) throws {
    values.withLock { $0[key] = value }
  }
  func removeValue(forKey key: String) throws {
    _ = values.withLock { $0.removeValue(forKey: key) }
  }
}

private final class BodyRecorder: Sendable {
  private let stored = Mutex<[Data]>([])
  func record(_ request: URLRequest) { stored.withLock { $0.append(request.httpBody ?? Data()) } }
  func jsonObjects() throws -> [[String: Any]] {
    try stored.withLock { $0 }.map { data in
      try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
  }
}

private final class ReplayAskListener: AskAgentListening, Sendable {
  func onTextDelta(delta: String) {}
  func onTextDone(text: String) {}
  func onToolExecuting(name: String, id: String) {}
  func onToolResult(name: String, id: String, summary: String, isError: Bool) {}
  func onToolApprovalRequested(request: AskToolApprovalRequest) {}
  func onDone() {}
  func onError(message: String) {}
}
