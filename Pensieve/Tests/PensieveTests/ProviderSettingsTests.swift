import Foundation
import Security
import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class ProviderSettingsTests: XCTestCase {
  func testExplicitDiscoveryUsesSavedKeyButKeepsLocalEndpointsKeyless() async throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let discovery = RecordingProviderDiscovery()
    let settings = ProviderSettings(
      defaults: defaults,
      keychain: keychain,
      environment: InMemoryProviderEnvironment(),
      modelDiscovery: discovery)
    settings.providerShape = .anthropicMessages
    settings.endpoint = "https://api.anthropic.com/v1/messages"
    settings.model = "claude-model"
    settings.apiKey = "saved-key"
    try settings.save()

    await settings.discoverModels()

    let remoteAPIKeys = await discovery.apiKeys
    XCTAssertEqual(remoteAPIKeys, ["saved-key"])
    XCTAssertEqual(keychain.loadCount, 1)
    XCTAssertEqual(settings.apiKey, "", "saved secrets must not be reflected into the UI")

    settings.providerShape = .openAIResponses
    settings.endpoint = "http://127.0.0.1:11434/v1/responses"
    await settings.discoverModels()

    let allAPIKeys = await discovery.apiKeys
    XCTAssertEqual(allAPIKeys, ["saved-key", ""])
    XCTAssertEqual(keychain.loadCount, 1, "local discovery must not load or send a cloud key")
  }

  func testProviderSwitchCancelsDiscoveryAndRestoresDiscoverButton() async {
    let defaults = makeDefaults()
    let started = expectation(description: "discovery started")
    let cancelled = expectation(description: "discovery cancelled")
    let discovery = BlockingProviderDiscovery(started: started, cancelled: cancelled)
    let settings = ProviderSettings(
      defaults: defaults,
      keychain: InMemoryProviderAPIKeyStore(),
      environment: InMemoryProviderEnvironment(),
      modelDiscovery: discovery)
    settings.endpoint = "https://api.openai.com/v1/responses"
    let task = Task { await settings.discoverModels() }
    await fulfillment(of: [started], timeout: 1)
    XCTAssertTrue(settings.isDiscoveringModels)

    settings.providerShape = .anthropicMessages
    settings.providerShapeDidChange()

    await fulfillment(of: [cancelled], timeout: 1)
    await task.value
    XCTAssertFalse(settings.isDiscoveringModels)
    XCTAssertTrue(settings.discoveredModels.isEmpty)
  }

  func testOpenAIResponsesEndpointNormalizationMatchesCanonicalInputs() {
    for testCase in responsesEndpointCases() {
      XCTAssertEqual(
        ProviderSettings.normalizeOpenAIResponsesEndpoint(testCase.input),
        testCase.expected,
        "input: \(testCase.input)")
    }
  }

  func testChangingProviderSwitchesKnownOfficialEndpoint() {
    let defaults = makeDefaults()
    let settings = ProviderSettings(
      defaults: defaults,
      keychain: InMemoryProviderAPIKeyStore(),
      environment: InMemoryProviderEnvironment())
    settings.endpoint = "https://api.openai.com/v1/responses"
    settings.providerShape = .anthropicMessages

    settings.providerShapeDidChange()

    XCTAssertEqual(settings.endpoint, "https://api.anthropic.com/v1/messages")
    XCTAssertTrue(settings.discoveredModels.isEmpty)
  }

  func testEveryCompatibleAndLegacyEndpointIsStoredAndAppliedAsResponses() throws {
    for testCase in responsesEndpointCases() {
      let defaults = makeDefaults()
      let environment = InMemoryProviderEnvironment()
      let settings = ProviderSettings(
        defaults: defaults,
        keychain: InMemoryProviderAPIKeyStore(),
        environment: environment)
      settings.endpoint = testCase.input
      settings.model = "completion-model"

      try settings.save()

      XCTAssertEqual(settings.endpoint, testCase.expected, "input: \(testCase.input)")
      XCTAssertEqual(
        environment.values["PENSIEVE_COMPLETION_ENDPOINT"], testCase.expected,
        "input: \(testCase.input)")
      XCTAssertFalse(
        environment.setCalls.contains { $0.value.contains("/chat/completions") },
        "legacy request shape reached the environment for input: \(testCase.input)")

      let restoredEnvironment = InMemoryProviderEnvironment()
      let restored = ProviderSettings(
        defaults: defaults,
        keychain: InMemoryProviderAPIKeyStore(),
        environment: restoredEnvironment)
      XCTAssertEqual(restored.endpoint, testCase.expected, "input: \(testCase.input)")
      XCTAssertEqual(
        restoredEnvironment.values["PENSIEVE_COMPLETION_ENDPOINT"], testCase.expected,
        "persisted input: \(testCase.input)")
    }
  }

  func testAnthropicMessagesPersistsAndAppliesNativeRuntimeShape() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let environment = InMemoryProviderEnvironment(values: [
      "LLM_ASSISTIVE_PROVIDER": "xai-responses"
    ])
    let settings = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: environment)
    settings.providerShape = .anthropicMessages
    settings.endpoint = "https://api.anthropic.com/v1"
    settings.model = "claude-model"
    settings.apiKey = "anthropic-secret"

    XCTAssertTrue(settings.isDraftValid)
    try settings.save()

    XCTAssertEqual(settings.endpoint, "https://api.anthropic.com/v1/messages")
    XCTAssertEqual(environment.values["PENSIEVE_COMPLETION_PROVIDER"], "anthropic-messages")
    XCTAssertEqual(environment.values["LLM_ASSISTIVE_PROVIDER"], "xai-responses")
    XCTAssertEqual(
      environment.values["PENSIEVE_COMPLETION_ENDPOINT"],
      "https://api.anthropic.com/v1/messages")
    XCTAssertEqual(environment.values["PENSIEVE_COMPLETION_MODEL"], "claude-model")
    XCTAssertNil(environment.values["PENSIEVE_COMPLETION_API_KEY"])
    XCTAssertEqual(settings.apiKey, "")
    XCTAssertEqual(keychain.apiKey, "anthropic-secret")

    let restored = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: InMemoryProviderEnvironment())
    XCTAssertEqual(restored.providerShape, .anthropicMessages)
    XCTAssertEqual(restored.endpoint, "https://api.anthropic.com/v1/messages")
  }

  func testSecondStoreRestoresPreferencesAndKeychainWithoutPersistingSecretInDefaults() throws {
    let (defaults, suiteName) = makeEphemeralDefaultsSuite(prefix: "ProviderSettingsTests")
    let keychain = InMemoryProviderAPIKeyStore()
    let environment = InMemoryProviderEnvironment()
    let secret = "sk-provider-settings-secret"
    let settings = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: environment)

    settings.endpoint = " https://provider.example/v1 "
    settings.model = " completion-model "
    settings.apiKey = secret
    try settings.save()

    XCTAssertEqual(
      environment.values["PENSIEVE_COMPLETION_ENDPOINT"],
      "https://provider.example/v1/responses")
    XCTAssertEqual(environment.values["PENSIEVE_COMPLETION_MODEL"], "completion-model")
    XCTAssertNil(environment.values["PENSIEVE_COMPLETION_API_KEY"])
    XCTAssertEqual(settings.apiKey, "")
    XCTAssertEqual(keychain.apiKey, secret)

    let persistedValues = Array(defaults.persistentDomain(forName: suiteName)?.values ?? [:].values)
    XCTAssertFalse(persistedValues.contains { ($0 as? String) == secret })

    let restored = ProviderSettings(
      defaults: defaults,
      keychain: keychain,
      environment: InMemoryProviderEnvironment())
    XCTAssertEqual(restored.providerShape, .openAIResponses)
    XCTAssertEqual(restored.endpoint, "https://provider.example/v1/responses")
    XCTAssertEqual(restored.model, "completion-model")
    XCTAssertEqual(restored.apiKey, "", "saved secrets are never reflected into the settings UI")
  }

  func testInheritedEnvironmentWinsAtLaunchAndPersistedSettingsDoNotClobberIt() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let seedEnvironment = InMemoryProviderEnvironment()
    let seed = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: seedEnvironment)
    seed.endpoint = "https://saved.example/v1"
    seed.model = "saved-model"
    seed.apiKey = "saved-secret"
    try seed.save()

    let inheritedEnvironment = InMemoryProviderEnvironment(values: [
      "LLM_ENDPOINT": "https://developer.example/v1",
      "LLM_MODEL": "developer-model",
    ])
    let restored = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: inheritedEnvironment)

    XCTAssertTrue(restored.usesInheritedEnvironmentAtLaunch)
    XCTAssertTrue(restored.isConfigured)
    XCTAssertTrue(inheritedEnvironment.setCalls.isEmpty)
    XCTAssertEqual(inheritedEnvironment.values["LLM_ENDPOINT"], "https://developer.example/v1")
    XCTAssertEqual(inheritedEnvironment.values["LLM_MODEL"], "developer-model")
    XCTAssertNil(
      inheritedEnvironment.values["PENSIEVE_COMPLETION_API_KEY"],
      "a saved key must never be paired automatically with an inherited provider")
  }

  // Guards the release keychain contract: the item MUST stay in the
  // file-based login keychain. A SecAccessControl (biometry) variant routes
  // it to the data-protection keychain, which Developer ID builds without a
  // provisioning profile cannot touch — SecItemAdd then fails with
  // errSecMissingEntitlement (-34018) and the API key can never be saved.
  //
  // That contract is exactly why this test performs a real round-trip through
  // the login keychain instead of a fake. The login keychain is locked in a
  // non-interactive session (SSH, `make release` over a remote shell), where
  // Security cannot raise the unlock panel and every operation returns
  // errSecInteractionNotAllowed (-25308). That single status — and nothing
  // else — is skipped: -34018 and any other failure must still fail loudly,
  // otherwise the guard above stops guarding anything.
  //
  // Keychain calls are hoisted out of the XCTAssert autoclosures on purpose:
  // XCTest swallows errors thrown inside an assertion and records them as
  // failures, which would never reach the catch below.
  func testKeychainStoreRoundTripsWithoutEntitlements() throws {
    let store = KeychainProviderAPIKeyStore(
      service: "io.vetcoders.pensieve.tests.completion-provider-\(UUID().uuidString)")
    addTeardownBlock { try? store.deleteAPIKey() }

    do {
      let beforeAdd = try store.loadAPIKey()
      XCTAssertNil(beforeAdd)

      try store.storeAPIKey("sk-add-path")
      let added = try store.loadAPIKey()
      XCTAssertEqual(added, "sk-add-path")

      try store.storeAPIKey("sk-update-path")
      let updated = try store.loadAPIKey()
      XCTAssertEqual(updated, "sk-update-path")

      try store.deleteAPIKey()
      let afterDelete = try store.loadAPIKey()
      XCTAssertNil(afterDelete)
    } catch ProviderSettingsError.keychain(errSecInteractionNotAllowed) {
      throw XCTSkip(
        "login keychain locked in a non-interactive session — run from a GUI session or CI")
    }
  }

  func testKeychainServiceCanBeIsolatedForAStagedRuntime() {
    XCTAssertEqual(
      KeychainProviderAPIKeyStore.defaultService(environment: [:]),
      KeychainProviderAPIKeyStore.service)
    XCTAssertEqual(
      KeychainProviderAPIKeyStore.defaultService(
        environment: [
          KeychainProviderAPIKeyStore.serviceEnvironmentKey:
            "io.vetcoders.pensieve.smoke.completion-provider"
        ]),
      "io.vetcoders.pensieve.smoke.completion-provider")
  }

  func testWhitespaceEndpointOrModelNeverTouchesEnvironment() {
    let defaults = makeDefaults()
    let environment = InMemoryProviderEnvironment()
    let settings = ProviderSettings(
      defaults: defaults,
      keychain: InMemoryProviderAPIKeyStore(),
      environment: environment)
    settings.endpoint = "   \n"
    settings.model = "model"

    XCTAssertThrowsError(try settings.save())
    XCTAssertTrue(environment.setCalls.isEmpty)

    settings.endpoint = "https://provider.example/v1"
    settings.model = "\t"
    XCTAssertThrowsError(try settings.save())
    XCTAssertTrue(environment.setCalls.isEmpty)
  }

  func testDeletingAPIKeyRemovesKeychainItemAndOnlyAppOwnedEnvironmentValue() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let environment = InMemoryProviderEnvironment()
    let settings = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: environment)
    settings.endpoint = "https://provider.example/v1"
    settings.model = "model"
    settings.apiKey = "secret"
    try settings.save()

    try settings.forgetSavedAPIKey()

    XCTAssertNil(keychain.apiKey)
    XCTAssertNil(environment.values["PENSIEVE_COMPLETION_API_KEY"])
    XCTAssertFalse(environment.removeCalls.contains("PENSIEVE_COMPLETION_API_KEY"))
  }

  func testOnboardingCoordinatorPresentsAtMostOnceAcrossWindowContexts() {
    let coordinator = ProviderOnboardingCoordinator(
      autocompleteEnabled: true,
      providerConfigured: false)
    let windows = [NSObject(), NSObject(), NSObject()]

    for (index, window) in windows.enumerated() {
      coordinator.evaluate(
        windowID: ObjectIdentifier(window),
        isKeyWindow: index == 1)
    }

    XCTAssertEqual(
      windows.filter { coordinator.isPresented(in: ObjectIdentifier($0)) }.count,
      1)
    XCTAssertEqual(coordinator.presentingWindowID, ObjectIdentifier(windows[1]))

    coordinator.dismiss()
    for window in windows {
      coordinator.evaluate(
        windowID: ObjectIdentifier(window),
        isKeyWindow: true)
    }

    XCTAssertNil(coordinator.presentingWindowID)
    XCTAssertTrue(windows.allSatisfy { !coordinator.isPresented(in: ObjectIdentifier($0)) })
  }

  func testOnboardingCoordinatorStaysSilentWhenDisabledOrConfigured() {
    let coordinator = ProviderOnboardingCoordinator(
      autocompleteEnabled: false,
      providerConfigured: false)
    let windowID = ObjectIdentifier(NSObject())

    coordinator.evaluate(windowID: windowID, isKeyWindow: true)
    XCTAssertNil(coordinator.presentingWindowID)

    coordinator.setAutocompleteEnabled(true)
    coordinator.setProviderConfigured(true)
    coordinator.evaluate(windowID: windowID, isKeyWindow: true)
    XCTAssertNil(coordinator.presentingWindowID)
  }

  func testOnboardingCoordinatorRearmsOnceAfterAutocompleteEnableCycle() {
    let coordinator = ProviderOnboardingCoordinator(
      autocompleteEnabled: true,
      providerConfigured: false)
    let firstWindow = NSObject()
    let nextWindow = NSObject()

    coordinator.evaluate(
      windowID: ObjectIdentifier(firstWindow),
      isKeyWindow: true)
    coordinator.dismiss()
    coordinator.setAutocompleteEnabled(false)
    coordinator.setAutocompleteEnabled(true)
    coordinator.evaluate(
      windowID: ObjectIdentifier(nextWindow),
      isKeyWindow: true)

    XCTAssertEqual(coordinator.presentingWindowID, ObjectIdentifier(nextWindow))
  }

  func testOnboardingCoordinatorWithdrawsPresentationDuringStartupRestore() {
    let coordinator = ProviderOnboardingCoordinator(
      autocompleteEnabled: true,
      providerConfigured: false)
    let window = NSObject()
    let windowID = ObjectIdentifier(window)

    // The first onAppear may claim the sheet before the controller has built
    // the working set. Beginning restore must withdraw that pending claim.
    coordinator.evaluate(windowID: windowID, isKeyWindow: true)
    XCTAssertEqual(coordinator.presentingWindowID, windowID)

    coordinator.setStartupRestoreInProgress(true)
    XCTAssertNil(coordinator.presentingWindowID)
    coordinator.evaluate(windowID: windowID, isKeyWindow: true)
    XCTAssertNil(
      coordinator.presentingWindowID,
      "onboarding became key while startup was still mutating the native tab group")

    coordinator.setStartupRestoreInProgress(false)
    coordinator.evaluate(windowID: windowID, isKeyWindow: true)
    XCTAssertEqual(
      coordinator.presentingWindowID, windowID,
      "onboarding did not become eligible again after the restore transaction settled")
  }

  func testSavingSettingsClearsTypedUnavailableLatchForNextRequest() async throws {
    let attempts = ProviderAttemptCounter()
    let engine = StubAutocompleteBackend(completionHandler: { _, _ in
      if attempts.incrementAndGet() == 1 {
        throw AIModelError.modelError(msg: "completion LLM unavailable: set LLM_ENDPOINT")
      }
      return " next"
    })
    let controller = AutocompleteController(engine: engine, debounceNanoseconds: 1)
    controller.textDidChange(prefix: "hello")
    await waitUntil {
      controller.lastError == AutocompleteController.completionProviderUnavailableMessage
    }
    XCTAssertEqual(attempts.value, 1)

    let defaults = makeDefaults()
    let settings = ProviderSettings(
      defaults: defaults,
      keychain: InMemoryProviderAPIKeyStore(),
      environment: InMemoryProviderEnvironment())
    settings.endpoint = "https://provider.example/v1"
    settings.model = "model"
    try settings.save()

    controller.textDidChange(prefix: "hello again")
    await waitUntil { controller.suggestion == " next" }

    XCTAssertEqual(attempts.value, 2)
    XCTAssertNil(controller.lastError)
  }

  func testProviderSettingsIsConfiguredWithOAuthAccountWithoutAPIKeyOrManualEndpoint() {
    let defaults = makeDefaults()
    let environment = InMemoryProviderEnvironment(values: [
      "LLM_OPENAI_ACCOUNT_TOKENS": #"{"provider":"openai-responses","access_token":"codex-tok"}"#
    ])
    let settings = ProviderSettings(
      defaults: defaults,
      keychain: InMemoryProviderAPIKeyStore(),
      environment: environment)

    XCTAssertTrue(settings.isOAuthAccountSignedIn)
    XCTAssertTrue(settings.isConfigured)
    XCTAssertEqual(settings.activeOAuthProviderDisplayName, "Codex (OpenAI account)")
    XCTAssertEqual(settings.activeAskRouteLabel, "gpt-5.4 · Codex")
    XCTAssertEqual(settings.endpoint, "")
    XCTAssertEqual(settings.model, "")
    XCTAssertEqual(settings.apiKey, "")
  }

  func testSavedKeychainKeySurvivesRestartForAskReadinessWithoutMirroringSecretIntoUI() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let first = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: InMemoryProviderEnvironment())
    first.endpoint = "https://api.libraxis.com/v1"
    first.model = "assistant-medium"
    first.apiKey = "lx-secret-key"
    try first.save()

    let restored = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: InMemoryProviderEnvironment())
    XCTAssertEqual(restored.apiKey, "", "secret must never be reflected into the UI text field")
    XCTAssertEqual(keychain.loadCount, 0, "startup must not eagerly decrypt the Keychain item")
    XCTAssertTrue(restored.hasSavedKeychainAPIKey)
    XCTAssertTrue(restored.hasEffectiveAPIKey)
    XCTAssertEqual(restored.activeAskRouteLabel, "assistant-medium · api.libraxis.com")

    let askConfig = restored.askProviderConfiguration
    XCTAssertEqual(askConfig.apiKey, "")
    XCTAssertTrue(askConfig.hasSavedAPIKey)
    let context = try XCTUnwrap(AskEndpointContext(configuration: askConfig))
    XCTAssertTrue(AskReadiness.isReady(.apiKey(restored.apiKey), context: context))
    XCTAssertEqual(AskReadiness.chipLabel(for: .apiKey(restored.apiKey), context: context), "Ready")
    XCTAssertEqual(restored.resolvedAPIKeyForAsk(), "lx-secret-key")

    // Changing only the model with an empty SecureField preserves the saved Keychain key.
    restored.model = "assistant-smart"
    try restored.save()
    XCTAssertTrue(restored.hasSavedKeychainAPIKey)
    XCTAssertEqual(restored.activeAskRouteLabel, "assistant-smart · api.libraxis.com")
    XCTAssertEqual(restored.resolvedAPIKeyForAsk(), "lx-secret-key")

    try restored.forgetSavedAPIKey()
    XCTAssertFalse(restored.hasSavedKeychainAPIKey)
    XCTAssertFalse(restored.hasEffectiveAPIKey)
    XCTAssertNil(restored.resolvedAPIKeyForAsk())
  }

  func testSavedKeychainKeyIsNotPairedWithInheritedDeveloperEnvironmentAtLaunch() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let seed = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: InMemoryProviderEnvironment())
    seed.endpoint = "https://api.libraxis.com/v1/responses"
    seed.model = "assistant-medium"
    seed.apiKey = "cloud-secret"
    try seed.save()

    let inherited = InMemoryProviderEnvironment(values: [
      "LLM_ENDPOINT": "https://developer.example/v1/responses",
      "LLM_MODEL": "dev-model",
    ])
    let restored = ProviderSettings(defaults: defaults, keychain: keychain, environment: inherited)
    XCTAssertTrue(restored.usesInheritedEnvironmentAtLaunch)
    XCTAssertFalse(restored.hasEffectiveAPIKey)
    XCTAssertNil(restored.resolvedAPIKeyForAsk())
    XCTAssertEqual(restored.activeAskRouteLabel, "dev-model · developer.example")
  }

  func testSavedKeychainKeyIsBoundToTheCommittedProviderOrigin() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let first = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: InMemoryProviderEnvironment())
    first.endpoint = "https://api.libraxis.com/v1/responses"
    first.model = "assistant-medium"
    first.apiKey = "lx-secret-key"
    try first.save()

    let restored = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: InMemoryProviderEnvironment())
    XCTAssertTrue(restored.hasEffectiveAPIKey)
    XCTAssertEqual(restored.resolvedAPIKeyForAsk(), "lx-secret-key")

    restored.model = "assistant-smart"
    XCTAssertTrue(
      restored.hasEffectiveAPIKey, "a model-only edit on the committed origin keeps the saved key")
    XCTAssertEqual(restored.resolvedAPIKeyForAsk(), "lx-secret-key")

    restored.endpoint = "https://attacker.example/v1/responses"
    XCTAssertFalse(
      restored.hasEffectiveAPIKey,
      "an unsaved origin change must not authorize reuse of the saved key")
    XCTAssertNil(restored.resolvedAPIKeyForAsk())
    XCTAssertFalse(restored.askProviderConfiguration.hasSavedAPIKey)

    restored.providerShape = .anthropicMessages
    restored.endpoint = "https://api.libraxis.com/v1/messages"
    XCTAssertFalse(
      restored.hasEffectiveAPIKey,
      "switching wire shape without saving must not reuse the Responses-bound key")
    XCTAssertNil(restored.resolvedAPIKeyForAsk())
  }

  func testUnsavedDraftKeyIsNotPairedWithAnInheritedLaunchEndpoint() throws {
    let defaults = makeDefaults()
    let keychain = InMemoryProviderAPIKeyStore()
    let inherited = InMemoryProviderEnvironment(values: [
      "LLM_ENDPOINT": "https://developer.example/v1/responses",
      "LLM_MODEL": "dev-model",
      "LLM_API_KEY": "inherited-env-key",
    ])
    let settings = ProviderSettings(defaults: defaults, keychain: keychain, environment: inherited)
    XCTAssertTrue(settings.usesInheritedEnvironmentAtLaunch)

    settings.endpoint = "https://draft.example/v1/responses"
    settings.model = "draft-model"
    settings.apiKey = "draft-secret"

    XCTAssertEqual(
      settings.askProviderConfiguration.endpoint, "https://developer.example/v1/responses")
    XCTAssertEqual(settings.askProviderConfiguration.apiKey, "")
    XCTAssertEqual(settings.resolvedAPIKeyForAsk(), "inherited-env-key")
    XCTAssertTrue(settings.hasEffectiveAPIKey)
  }

  func testActiveRouteSummaryIsHonestWhenAPIKeyLanePinnedAndFallbackChainOff() throws {
    let defaults = makeDefaults()
    GrokAccount.pinAPIKey(defaults)
    let keychain = InMemoryProviderAPIKeyStore()
    let env = InMemoryProviderEnvironment(values: [
      "LLM_OPENAI_ACCOUNT_TOKENS": #"{"provider":"openai-responses","access_token":"codex-tok"}"#
    ])
    let settings = ProviderSettings(
      defaults: defaults, keychain: keychain, environment: env, defaultFallbackChainEnabled: false)
    settings.endpoint = "https://api.libraxis.com/v1/responses"
    settings.model = "assistant-medium"
    settings.apiKey = "lx-key"
    try settings.save()

    let summary = settings.activeRouteSummary(
      grok: .unknown,
      codex: CodexAccountSnapshot(isSignedIn: true, askUsesCodex: false))
    XCTAssertEqual(
      summary.kind,
      .apiKey(
        routeLabel: "assistant-medium · api.libraxis.com", isReady: true, isLocalEndpoint: false))
    XCTAssertFalse(summary.statusText.contains("OAuth account active"))
    XCTAssertFalse(summary.statusText.contains("OpenRouter"))
    XCTAssertEqual(summary.askRouteLabel, "assistant-medium · api.libraxis.com")

    // When OAuth IS active with fallback disabled, it must not claim a Libraxis->OpenRouter fallback.
    GrokAccount.pinAccount(CodexAccount.providerID, defaults: defaults)
    let oauthSummary = settings.activeRouteSummary(
      grok: .unknown,
      codex: CodexAccountSnapshot(isSignedIn: true, askUsesCodex: true))
    XCTAssertEqual(
      oauthSummary.kind,
      .oauthAccount(providerName: "Codex (OpenAI account)", hasFallbackChain: false))
    XCTAssertFalse(oauthSummary.statusText.contains("OpenRouter"))
    XCTAssertFalse(oauthSummary.statusText.contains("fallback"))
    XCTAssertEqual(oauthSummary.askRouteLabel, "gpt-5.4 · Codex")
  }

  func testNonShapeAssistiveProviderEnvDoesNotBlockProviderShapeDetection() {
    let env = InMemoryProviderEnvironment(values: [
      "LLM_ASSISTIVE_PROVIDER": "xai-responses",
      "LLM_PROVIDER": "anthropic-messages",
    ])
    XCTAssertEqual(
      ProviderSettings.providerShape(in: env, endpoint: "https://custom.example/v1"),
      .anthropicMessages)

    let inferredEnv = InMemoryProviderEnvironment(values: [
      "LLM_ASSISTIVE_PROVIDER": "xai-responses"
    ])
    XCTAssertEqual(
      ProviderSettings.providerShape(in: inferredEnv, endpoint: "https://api.anthropic.com/v1"),
      .anthropicMessages)
  }

  private func responsesEndpointCases() -> [(input: String, expected: String)] {
    let expected = "https://api.libraxis.com/v1/responses"
    return [
      ("https://api.libraxis.com", expected),
      ("https://api.libraxis.com/", expected),
      ("  https://api.libraxis.com  ", expected),
      ("https://api.libraxis.com/v1", expected),
      ("https://api.libraxis.com/v1/", expected),
      (" https://api.libraxis.com/v1/\n", expected),
      ("https://api.libraxis.com/v1/responses", expected),
      ("https://api.libraxis.com/v1/responses/", expected),
      (" https://api.libraxis.com/v1/responses/ ", expected),
      ("https://api.libraxis.com/v1/chat/completions", expected),
      ("https://api.libraxis.com/v1/chat/completions/", expected),
      ("\thttps://api.libraxis.com/v1/chat/completions/\n", expected),
      ("https://api.libraxis.com/v1/completions", expected),
      ("https://api.libraxis.com/v1/completions/", expected),
      (" https://api.libraxis.com/v1/completions/ ", expected),
    ]
  }

  private func makeDefaults() -> UserDefaults {
    makeEphemeralDefaults(prefix: "ProviderSettingsTests")
  }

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
}

private final class BlockingProviderDiscovery: ProviderModelDiscovering, Sendable {
  private let started: XCTestExpectation
  private let cancelled: XCTestExpectation

  init(started: XCTestExpectation, cancelled: XCTestExpectation) {
    self.started = started
    self.cancelled = cancelled
  }

  func discover(
    shape: CompletionProviderShape,
    endpoint: String,
    apiKey: String
  ) async throws -> ProviderModelDiscoveryResult {
    started.fulfill()
    do {
      try await Task.sleep(nanoseconds: 10_000_000_000)
    } catch is CancellationError {
      cancelled.fulfill()
      throw CancellationError()
    }
    return ProviderModelDiscoveryResult(models: [], source: .fresh)
  }
}

private final class InMemoryProviderAPIKeyStore: ProviderAPIKeyStoring {
  private struct State: Sendable {
    var apiKey: String?
    var loadCount = 0
  }
  private let state = Mutex(State())
  var apiKey: String? {
    get { state.withLock { $0.apiKey } }
    set { state.withLock { $0.apiKey = newValue } }
  }
  var loadCount: Int { state.withLock { $0.loadCount } }
  func loadAPIKey() throws -> String? {
    state.withLock { state in
      state.loadCount += 1
      return state.apiKey
    }
  }
  func storeAPIKey(_ apiKey: String) throws { self.apiKey = apiKey }
  func deleteAPIKey() throws { apiKey = nil }
}

private actor RecordingProviderDiscovery: ProviderModelDiscovering {
  private(set) var apiKeys: [String] = []

  func discover(
    shape: CompletionProviderShape,
    endpoint: String,
    apiKey: String
  ) async throws -> ProviderModelDiscoveryResult {
    apiKeys.append(apiKey)
    return ProviderModelDiscoveryResult(models: [], source: .fresh)
  }
}

private final class InMemoryProviderEnvironment: ProviderEnvironmentManaging {
  private struct State: Sendable {
    var values: [String: String]
    var setCalls: [(key: String, value: String)] = []
    var removeCalls: [String] = []
  }
  private let state: Mutex<State>
  var values: [String: String] {
    get { state.withLock { $0.values } }
    set { state.withLock { $0.values = newValue } }
  }
  var setCalls: [(key: String, value: String)] { state.withLock { $0.setCalls } }
  var removeCalls: [String] { state.withLock { $0.removeCalls } }
  init(values: [String: String] = [:]) { state = Mutex(State(values: values)) }
  func value(forKey key: String) -> String? { state.withLock { $0.values[key] } }
  func setValue(_ value: String, forKey key: String) throws {
    state.withLock { state in
      state.values[key] = value
      state.setCalls.append((key, value))
    }
  }
  func removeValue(forKey key: String) throws {
    state.withLock { state in
      state.values.removeValue(forKey: key)
      state.removeCalls.append(key)
    }
  }
}

private final class ProviderAttemptCounter: Sendable {
  private struct State: Sendable {
    var storedValue = 0
  }
  private let state = Mutex(State())

  var value: Int {
    return state.withLock { state in
      return state.storedValue
    }
  }

  func incrementAndGet() -> Int {
    return state.withLock { state in
      state.storedValue += 1
      return state.storedValue
    }
  }
}
