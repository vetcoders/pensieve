import Foundation
import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class ProviderAPIKeyBindingTests: XCTestCase {
  private static let originalEndpoint = "https://a.example/v1/responses"
  private static let savedKey = "key-A"

  func testSavedKeySendsOnlyToOriginalRouteAndNeverToChangedHostSchemePortOrShape() async throws {
    let (defaults, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.key-binding-new")
    let keychain = BindingAwareKeychainStore()
    let environment = MutableBindingEnvironment()
    let discoveryRecorder = CapturedRequests()
    let discovery = ProviderModelDiscovery(defaults: defaults) { request in
      discoveryRecorder.record(request)
      return (
        Data(#"{"data":[{"id":"model-a"}]}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }

    let settings = ProviderSettings(
      defaults: defaults,
      keychain: keychain,
      environment: environment,
      modelDiscovery: discovery)
    settings.providerShape = .openAIResponses
    settings.endpoint = Self.originalEndpoint
    settings.model = "model-a"
    settings.apiKey = Self.savedKey
    try settings.save()

    XCTAssertEqual(settings.apiKey, "", "Save must clear the draft secret field")
    XCTAssertNil(
      environment.value(forKey: "PENSIEVE_COMPLETION_API_KEY"),
      "Save must not copy the saved key into the process environment")
    XCTAssertEqual(
      keychain.storedBinding,
      ProviderSettings.savedAPIKeyBinding(shape: .openAIResponses, endpoint: Self.originalEndpoint))

    // Original route must send key-A across all four features.
    try await assertOriginalRouteReceivesKey(
      settings: settings,
      defaultsSuite: suite,
      keychain: keychain,
      environment: environment,
      discoveryRecorder: discoveryRecorder,
      expectedKey: Self.savedKey)

    // Changed host, scheme, port, and API shape must never receive key-A,
    // both before Save and after saving with a blank key field.
    let mutatedRoutes: [(label: String, shape: CompletionProviderShape, endpoint: String)] = [
      ("host change", .openAIResponses, "https://b.example/v1/responses"),
      ("scheme change", .openAIResponses, "http://a.example/v1/responses"),
      ("port change", .openAIResponses, "https://a.example:8443/v1/responses"),
      ("API shape change", .anthropicMessages, "https://a.example/v1/messages"),
    ]

    for route in mutatedRoutes {
      settings.providerShape = route.shape
      settings.endpoint = route.endpoint
      settings.apiKey = ""
      try await assertRouteNeverReceivesSavedKey(
        label: "\(route.label) (unsaved)",
        shape: route.shape,
        endpoint: route.endpoint,
        settings: settings,
        defaultsSuite: suite,
        keychain: keychain,
        environment: environment,
        discoveryRecorder: discoveryRecorder,
        forbiddenKey: Self.savedKey)

      try settings.save()
      XCTAssertNil(environment.value(forKey: "PENSIEVE_COMPLETION_API_KEY"))
      try await assertRouteNeverReceivesSavedKey(
        label: "\(route.label) (after blank-key Save)",
        shape: route.shape,
        endpoint: route.endpoint,
        settings: settings,
        defaultsSuite: suite,
        keychain: keychain,
        environment: environment,
        discoveryRecorder: discoveryRecorder,
        forbiddenKey: Self.savedKey)
    }
  }

  func testLegacyKeyFreezesPersistedOriginAcrossBlankKeySaveAndRelaunch() async throws {
    let (defaults, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.key-binding-legacy")
    // Legacy state: Keychain item has no binding metadata, and defaults only have
    // the old endpoint, model, shape, and hasSavedAPIKey flag (no savedAPIKeyBinding).
    defaults.set(Self.originalEndpoint, forKey: "Pensieve.completionProvider.endpoint")
    defaults.set("model-a", forKey: "Pensieve.completionProvider.model")
    defaults.set(
      CompletionProviderShape.openAIResponses.rawValue,
      forKey: "Pensieve.completionProvider.shape")
    defaults.set(true, forKey: "Pensieve.completionProvider.hasSavedAPIKey")

    let keychain = BindingAwareKeychainStore(legacyAPIKey: Self.savedKey)
    let firstEnv = MutableBindingEnvironment()
    let firstDiscoveryRecorder = CapturedRequests()
    let firstDiscovery = ProviderModelDiscovery(defaults: defaults) { request in
      firstDiscoveryRecorder.record(request)
      return (
        Data(#"{"data":[{"id":"model-a"}]}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }

    let settings = ProviderSettings(
      defaults: defaults,
      keychain: keychain,
      environment: firstEnv,
      modelDiscovery: firstDiscovery)
    XCTAssertTrue(settings.hasSavedKeychainAPIKey)
    XCTAssertEqual(settings.resolvedAPIKeyForAsk(), Self.savedKey)

    try await assertOriginalRouteReceivesKey(
      settings: settings,
      defaultsSuite: suite,
      keychain: keychain,
      environment: firstEnv,
      discoveryRecorder: firstDiscoveryRecorder,
      expectedKey: Self.savedKey)

    // Change endpoint and save with the key field blank: freezes the legacy binding
    // to a.example before persisting b.example.
    settings.endpoint = "https://b.example/v1/responses"
    settings.apiKey = ""
    try settings.save()

    // Simulate relaunch with fresh ProviderSettings and fresh process environment.
    let relaunchEnv = MutableBindingEnvironment()
    let relaunchDiscoveryRecorder = CapturedRequests()
    let relaunchDiscovery = ProviderModelDiscovery(defaults: defaults) { request in
      relaunchDiscoveryRecorder.record(request)
      return (
        Data(#"{"data":[{"id":"model-a"}]}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }
    let relaunched = ProviderSettings(
      defaults: defaults,
      keychain: keychain,
      environment: relaunchEnv,
      modelDiscovery: relaunchDiscovery)

    XCTAssertEqual(relaunched.endpoint, "https://b.example/v1/responses")
    XCTAssertNil(relaunched.resolvedAPIKeyForAsk())
    XCTAssertFalse(relaunched.hasEffectiveAPIKey)

    try await assertRouteNeverReceivesSavedKey(
      label: "legacy key after blank-key Save and relaunch",
      shape: .openAIResponses,
      endpoint: "https://b.example/v1/responses",
      settings: relaunched,
      defaultsSuite: suite,
      keychain: keychain,
      environment: relaunchEnv,
      discoveryRecorder: relaunchDiscoveryRecorder,
      forbiddenKey: Self.savedKey)
  }

  func testExplicitEnvironmentCredentialsRetainPrecedenceOverSavedKey() async throws {
    let (defaults, suite) = makeEphemeralDefaultsSuite(prefix: "pensieve.tests.key-env-precedence")
    let keychain = BindingAwareKeychainStore()
    let seed = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: MutableBindingEnvironment())
    seed.endpoint = Self.originalEndpoint
    seed.model = "model-a"
    seed.apiKey = Self.savedKey
    try seed.save()

    let env = MutableBindingEnvironment([
      "LLM_ASSISTIVE_ENDPOINT": "https://b.example/v1/responses",
      "LLM_ASSISTIVE_MODEL": "env-model",
      "LLM_API_KEY": "explicit-env-key",
    ])
    let autocompleteRecorder = CapturedRequests()
    let runtime = AIProviderRuntime(
      environment: env, keychain: keychain, laneChoiceSuiteName: suite
    ) { request in
      autocompleteRecorder.record(request)
      return (
        Data(#"{"status":"completed","output_text":" ok"}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }
    _ = try await runtime.complete(
      context: AutocompleteContext(beforeCursor: "Hi", afterCursor: ""), maxTokens: 16)
    XCTAssertEqual(
      autocompleteRecorder.last?.value(forHTTPHeaderField: "Authorization"),
      "Bearer explicit-env-key")

    let askRecorder = CapturedRequests()
    let askRuntime = AskAgentRuntime(
      send: { request in
        askRecorder.record(request)
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"r1","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: env,
      apiKeyStore: keychain,
      defaultsSuiteName: suite)
    let config = AskProviderConfiguration(
      wire: CompletionProviderShape.openAIResponses.rawValue,
      endpoint: "https://b.example/v1/responses",
      model: "env-model",
      apiKey: "",
      selection: .apiKey(""),
      hasSavedAPIKey: true)
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { _ in false }, readFile: { _ in "" })
    _ = try await askRuntime.streamWorkspace(
      text: "Hi", threadId: "env-prec", workspace: host, provider: config,
      listener: NullAskListener())
    XCTAssertEqual(
      askRecorder.last?.value(forHTTPHeaderField: "Authorization"),
      "Bearer explicit-env-key")
  }

  func testRedirectGuardBlocksCrossOriginSchemePortPathAndMethodRedirectsWithAPIKey() async throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }

    let originalURL = try XCTUnwrap(URL(string: "https://a.example/v1/responses"))
    let original = ResponsesTransport.makeAPIKeyRequest(
      endpoint: originalURL, apiKey: Self.savedKey, stream: true, timeoutInterval: 30)
    let task = session.dataTask(with: original)

    let blockedCases: [(label: String, destination: String, method: String)] = [
      ("cross-origin host", "https://evil.example/v1/responses", "POST"),
      ("scheme downgrade", "http://a.example/v1/responses", "POST"),
      ("port change", "https://a.example:8443/v1/responses", "POST"),
      ("path change", "https://a.example/v1/other", "POST"),
      ("method change", "https://a.example/v1/responses", "GET"),
    ]
    for blocked in blockedCases {
      let destURL = try XCTUnwrap(URL(string: blocked.destination))
      var redirected = URLRequest(url: destURL)
      redirected.httpMethod = blocked.method
      let response = try XCTUnwrap(
        HTTPURLResponse(
          url: originalURL, statusCode: 307, httpVersion: "HTTP/1.1",
          headerFields: ["Location": blocked.destination]))
      let decision = await evaluateRedirect(
        session: session, task: task, response: response, newRequest: redirected)
      XCTAssertNil(decision, "redirect guard must block \(blocked.label)")
    }

    let sameOriginURL = try XCTUnwrap(URL(string: "https://a.example:443/v1/responses?retry=1"))
    var allowedRedirect = URLRequest(url: sameOriginURL)
    allowedRedirect.httpMethod = "POST"
    let sameOriginResponse = try XCTUnwrap(
      HTTPURLResponse(
        url: originalURL, statusCode: 307, httpVersion: "HTTP/1.1",
        headerFields: ["Location": sameOriginURL.absoluteString]))
    let allowedDecision = await evaluateRedirect(
      session: session, task: task, response: sameOriginResponse, newRequest: allowedRedirect)
    XCTAssertEqual(allowedDecision?.url, sameOriginURL)

    // A request without x-api-key is not blocked by the API-key redirect guard.
    var keyless = URLRequest(url: originalURL)
    keyless.httpMethod = "GET"
    let keylessTask = session.dataTask(with: keyless)
    let crossOrigin = try XCTUnwrap(URL(string: "https://other.example/models"))
    var keylessRedirect = URLRequest(url: crossOrigin)
    keylessRedirect.httpMethod = "GET"
    let keylessResponse = try XCTUnwrap(
      HTTPURLResponse(
        url: originalURL, statusCode: 302, httpVersion: "HTTP/1.1",
        headerFields: ["Location": crossOrigin.absoluteString]))
    let keylessDecision = await evaluateRedirect(
      session: session, task: keylessTask, response: keylessResponse, newRequest: keylessRedirect)
    XCTAssertEqual(keylessDecision?.url, crossOrigin)
  }

  func testSavingAPIKeyWithInvalidEndpointThrowsInvalidEndpoint() {
    let defaults = makeEphemeralDefaults(prefix: "pensieve.tests.invalid-endpoint")
    let keychain = BindingAwareKeychainStore()
    let settings = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: MutableBindingEnvironment())
    settings.endpoint = "ftp://a.example/v1/responses"
    settings.model = "model-a"
    settings.apiKey = Self.savedKey

    XCTAssertThrowsError(try settings.save()) { error in
      guard case ProviderSettingsError.invalidEndpoint = error else {
        return XCTFail("expected invalidEndpoint, got \(error)")
      }
    }
    XCTAssertNil(keychain.apiKey)
  }

  // MARK: - Helpers

  private func assertOriginalRouteReceivesKey(
    settings: ProviderSettings,
    defaultsSuite: String,
    keychain: BindingAwareKeychainStore,
    environment: MutableBindingEnvironment,
    discoveryRecorder: CapturedRequests,
    expectedKey: String
  ) async throws {
    // 1. Discovery
    discoveryRecorder.clear()
    await settings.discoverModels()
    let discoveryReq = try XCTUnwrap(discoveryRecorder.last)
    XCTAssertEqual(discoveryReq.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedKey)")
    XCTAssertEqual(discoveryReq.value(forHTTPHeaderField: "x-api-key"), expectedKey)

    // 2. Autocomplete
    let autocompleteRecorder = CapturedRequests()
    let runtime = AIProviderRuntime(
      environment: environment,
      keychain: keychain,
      rewritePromptStore: RewritePromptStore(baseDirectory: FileManager.default.temporaryDirectory),
      laneChoiceSuiteName: defaultsSuite
    ) { request in
      autocompleteRecorder.record(request)
      return (
        Data(#"{"status":"completed","output_text":" ok"}"#.utf8),
        Self.httpResponse(for: request, statusCode: 200)
      )
    }
    _ = try await runtime.complete(
      context: AutocompleteContext(beforeCursor: "Hello", afterCursor: ""), maxTokens: 16)
    let autoReq = try XCTUnwrap(autocompleteRecorder.last)
    XCTAssertEqual(autoReq.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedKey)")
    XCTAssertEqual(autoReq.value(forHTTPHeaderField: "x-api-key"), expectedKey)

    // 3. Rewrite
    autocompleteRecorder.clear()
    _ = try await runtime.rewrite(
      context: RewriteContext(
        text: "Rough.", rangeLocation: 0, rangeLength: 6, documentRevision: 1),
      intent: .improve,
      session: DocumentAISession(documentID: "doc"))
    let rewriteReq = try XCTUnwrap(autocompleteRecorder.last)
    XCTAssertEqual(rewriteReq.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedKey)")
    XCTAssertEqual(rewriteReq.value(forHTTPHeaderField: "x-api-key"), expectedKey)

    // 4. Ask
    let askRecorder = CapturedRequests()
    let askRuntime = AskAgentRuntime(
      send: { request in
        askRecorder.record(request)
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"r1","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Answer."}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: environment,
      apiKeyStore: keychain,
      defaultsSuiteName: defaultsSuite)
    var askConfig = settings.askProviderConfiguration
    askConfig.selection = .apiKey("")
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { _ in false }, readFile: { _ in "" })
    _ = try await askRuntime.streamWorkspace(
      text: "Hello", threadId: "orig-route", workspace: host, provider: askConfig,
      listener: NullAskListener())
    let askReq = try XCTUnwrap(askRecorder.last)
    XCTAssertEqual(askReq.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedKey)")
    XCTAssertEqual(askReq.value(forHTTPHeaderField: "x-api-key"), expectedKey)
  }

  private func assertRouteNeverReceivesSavedKey(
    label: String,
    shape: CompletionProviderShape,
    endpoint: String,
    settings: ProviderSettings,
    defaultsSuite: String,
    keychain: BindingAwareKeychainStore,
    environment: MutableBindingEnvironment,
    discoveryRecorder: CapturedRequests,
    forbiddenKey: String
  ) async throws {
    // 1. Discovery
    discoveryRecorder.clear()
    await settings.discoverModels()
    assertNoRequestCarriesKey(
      discoveryRecorder.all, forbiddenKey: forbiddenKey, context: "\(label) discovery")

    // Build an isolated environment pointing autocomplete/rewrite at the mutated route
    // with no explicit API key in the environment.
    let routeEnv = MutableBindingEnvironment([
      "PENSIEVE_COMPLETION_PROVIDER": shape.rawValue,
      "PENSIEVE_COMPLETION_ENDPOINT": endpoint,
      "PENSIEVE_COMPLETION_MODEL": "model-a",
    ])
    let completionRecorder = CapturedRequests()
    let runtime = AIProviderRuntime(
      environment: routeEnv,
      keychain: keychain,
      rewritePromptStore: RewritePromptStore(baseDirectory: FileManager.default.temporaryDirectory),
      laneChoiceSuiteName: defaultsSuite
    ) { request in
      completionRecorder.record(request)
      let body: String =
        shape == .anthropicMessages
        ? #"{"content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"}"#
        : #"{"status":"completed","output_text":"ok"}"#
      return (Data(body.utf8), Self.httpResponse(for: request, statusCode: 200))
    }

    // 2. Autocomplete
    _ = try? await runtime.complete(
      context: AutocompleteContext(beforeCursor: "Hello", afterCursor: ""), maxTokens: 16)
    assertNoRequestCarriesKey(
      completionRecorder.all, forbiddenKey: forbiddenKey, context: "\(label) autocomplete")

    // 3. Rewrite
    completionRecorder.clear()
    _ = try? await runtime.rewrite(
      context: RewriteContext(
        text: "Rough.", rangeLocation: 0, rangeLength: 6, documentRevision: 1),
      intent: .improve,
      session: DocumentAISession(documentID: "doc"))
    assertNoRequestCarriesKey(
      completionRecorder.all, forbiddenKey: forbiddenKey, context: "\(label) rewrite")

    // 4. Ask (explicitly pass hasSavedAPIKey: true to prove runtime itself enforces binding)
    let askRecorder = CapturedRequests()
    let askRuntime = AskAgentRuntime(
      send: { request in
        askRecorder.record(request)
        return AskAgentRuntime.Lines { continuation in
          continuation.yield(
            #"data: {"type":"response.completed","response":{"id":"r1","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}}"#
          )
          continuation.finish()
        }
      },
      environment: routeEnv,
      apiKeyStore: keychain,
      defaultsSuiteName: defaultsSuite)
    let askConfig = AskProviderConfiguration(
      wire: shape.rawValue,
      endpoint: endpoint,
      model: "model-a",
      apiKey: "",
      selection: .apiKey(""),
      hasSavedAPIKey: true)
    let host = WorkspaceToolHost(
      search: { _, _ in "{}" }, containsPath: { _ in false }, readFile: { _ in "" })
    _ = try? await askRuntime.streamWorkspace(
      text: "Hello", threadId: "mutated-\(UUID().uuidString)", workspace: host,
      provider: askConfig, listener: NullAskListener())
    assertNoRequestCarriesKey(askRecorder.all, forbiddenKey: forbiddenKey, context: "\(label) Ask")
  }

  private func assertNoRequestCarriesKey(
    _ requests: [URLRequest], forbiddenKey: String, context: String
  ) {
    for request in requests {
      let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
      let apiKeyHeader = request.value(forHTTPHeaderField: "x-api-key") ?? ""
      XCTAssertFalse(
        auth.contains(forbiddenKey),
        "\(context) leaked saved key in Authorization header to \(request.url?.absoluteString ?? "")"
      )
      XCTAssertFalse(
        apiKeyHeader.contains(forbiddenKey),
        "\(context) leaked saved key in x-api-key header to \(request.url?.absoluteString ?? "")")
    }
  }

  private func evaluateRedirect(
    session: URLSession,
    task: URLSessionTask,
    response: HTTPURLResponse,
    newRequest: URLRequest
  ) async -> URLRequest? {
    await withCheckedContinuation { continuation in
      ProviderAPIKeyRedirectGuard.shared.urlSession(
        session, task: task, willPerformHTTPRedirection: response, newRequest: newRequest
      ) { result in
        continuation.resume(returning: result)
      }
    }
  }

  private nonisolated static func httpResponse(for request: URLRequest, statusCode: Int)
    -> HTTPURLResponse
  {
    HTTPURLResponse(
      url: request.url!, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
  }
}

private final class BindingAwareKeychainStore: ProviderAPIKeyStoring, Sendable {
  private struct State: Sendable {
    var apiKey: String?
    var binding: String?
  }
  private let state: Mutex<State>

  init(legacyAPIKey: String? = nil) {
    state = Mutex(State(apiKey: legacyAPIKey, binding: nil))
  }

  var apiKey: String? { state.withLock { $0.apiKey } }
  var storedBinding: String? { state.withLock { $0.binding } }

  func loadAPIKey() throws -> String? { state.withLock { $0.apiKey } }

  func loadAPIKey(matching binding: String) throws -> String? {
    state.withLock { current in
      guard let key = current.apiKey else { return nil }
      if let stored = current.binding, stored != binding { return nil }
      return key
    }
  }

  func storeAPIKey(_ apiKey: String) throws {
    state.withLock { $0.apiKey = apiKey }
  }

  func storeAPIKey(_ apiKey: String, binding: String) throws {
    state.withLock {
      $0.apiKey = apiKey
      $0.binding = binding
    }
  }

  func deleteAPIKey() throws {
    state.withLock {
      $0.apiKey = nil
      $0.binding = nil
    }
  }

  func hasStoredAPIKey() -> Bool { state.withLock { $0.apiKey != nil } }
}

private final class MutableBindingEnvironment: ProviderEnvironmentManaging, Sendable {
  private let values: Mutex<[String: String]>
  init(_ initial: [String: String] = [:]) { values = Mutex(initial) }
  func value(forKey key: String) -> String? { values.withLock { $0[key] } }
  func setValue(_ value: String, forKey key: String) throws {
    values.withLock { $0[key] = value }
  }
  func removeValue(forKey key: String) throws {
    _ = values.withLock { $0.removeValue(forKey: key) }
  }
}

private final class CapturedRequests: Sendable {
  private let stored = Mutex<[URLRequest]>([])
  func record(_ request: URLRequest) { stored.withLock { $0.append(request) } }
  func clear() { stored.withLock { $0.removeAll() } }
  var all: [URLRequest] { stored.withLock { $0 } }
  var last: URLRequest? { stored.withLock { $0.last } }
}

private final class NullAskListener: AskAgentListening, Sendable {
  func onTextDelta(delta: String) {}
  func onTextDone(text: String) {}
  func onToolExecuting(name: String, id: String) {}
  func onToolResult(name: String, id: String, summary: String, isError: Bool) {}
  func onToolApprovalRequested(request: AskToolApprovalRequest) {}
  func onDone() {}
  func onError(message: String) {}
}
