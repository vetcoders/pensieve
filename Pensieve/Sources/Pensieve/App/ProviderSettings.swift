import Combine
import Darwin
import Foundation
import Security
import Synchronization

extension Notification.Name {
  /// Posted after provider settings have been persisted and applied to the
  /// process environment. Autocomplete controllers use it to clear the
  /// typed-unavailable latch before the next request.
  static let completionProviderSettingsDidChange = Notification.Name(
    "io.vetcoders.pensieve.completion-provider-settings-did-change")
}

protocol ProviderAPIKeyStoring: Sendable {
  func loadAPIKey() throws -> String?
  func loadAPIKey(matching binding: String) throws -> String?
  func storeAPIKey(_ apiKey: String) throws
  func storeAPIKey(_ apiKey: String, binding: String) throws
  func deleteAPIKey() throws
  func hasStoredAPIKey() -> Bool
}

extension ProviderAPIKeyStoring {
  func loadAPIKey(matching binding: String) throws -> String? { try loadAPIKey() }
  func storeAPIKey(_ apiKey: String, binding: String) throws { try storeAPIKey(apiKey) }
  func hasStoredAPIKey() -> Bool { false }
}

protocol ProviderEnvironmentManaging: Sendable {
  func value(forKey key: String) -> String?
  func setValue(_ value: String, forKey key: String) throws
  func removeValue(forKey key: String) throws
}

enum CompletionProviderShape: String, Codable, CaseIterable, Identifiable, Sendable {
  case openAIResponses = "openai-responses"
  case anthropicMessages = "anthropic-messages"

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .openAIResponses:
      return "OpenAI Responses"
    case .anthropicMessages:
      return "Anthropic Messages"
    }
  }

  var endpointPrompt: String {
    switch self {
    case .openAIResponses:
      return "https://api.openai.com/v1/responses"
    case .anthropicMessages:
      return "https://api.anthropic.com/v1/messages"
    }
  }

  func normalizeEndpoint(_ endpoint: String) -> String {
    switch self {
    case .openAIResponses:
      return ProviderSettings.normalizeOpenAIResponsesEndpoint(endpoint)
    case .anthropicMessages:
      return ProviderSettings.normalizeAnthropicMessagesEndpoint(endpoint)
    }
  }

}

enum ProviderSettingsError: LocalizedError {
  case endpointRequired
  case invalidEndpoint
  case modelRequired
  case invalidKeychainData
  case keychain(OSStatus)
  case environment(operation: String, key: String, code: Int32)

  var errorDescription: String? {
    switch self {
    case .endpointRequired:
      return "Enter a provider endpoint."
    case .invalidEndpoint:
      return "Enter a valid HTTP or HTTPS provider endpoint."
    case .modelRequired:
      return "Enter a provider model."
    case .invalidKeychainData:
      return "The saved provider API key could not be read."
    case .keychain(let status):
      let detail = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
      return "The provider API key could not be accessed in Keychain (\(detail))."
    case .environment(let operation, let key, let code):
      return "Could not \(operation) the live provider setting \(key) (errno \(code))."
    }
  }
}

struct KeychainProviderAPIKeyStore: ProviderAPIKeyStoring {
  static let service = "io.vetcoders.pensieve.completion-provider"
  static let serviceEnvironmentKey = "PENSIEVE_KEYCHAIN_SERVICE"
  static let account = "api-key"

  let service: String
  let account: String

  init(service: String? = nil, account: String = Self.account) {
    self.service = service ?? Self.defaultService()
    self.account = account
  }

  static func defaultService(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> String {
    guard let override = environment[serviceEnvironmentKey], !override.isEmpty else {
      return service
    }
    return override
  }

  func loadAPIKey() throws -> String? { try loadAPIKey(expectedBinding: nil) }

  func loadAPIKey(matching binding: String) throws -> String? {
    try loadAPIKey(expectedBinding: binding)
  }

  private func loadAPIKey(expectedBinding: String?) throws -> String? {
    var query = baseQuery
    query[kSecReturnData as String] = true
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw ProviderSettingsError.keychain(status) }
    guard let item = result as? [String: Any],
      let data = item[kSecValueData as String] as? Data,
      let apiKey = String(data: data, encoding: .utf8)
    else {
      throw ProviderSettingsError.invalidKeychainData
    }
    if let expectedBinding, let storedBinding = item[kSecAttrGeneric as String] {
      guard (storedBinding as? Data) == Data(expectedBinding.utf8) else { return nil }
    }
    return apiKey
  }

  // The item lives in the file-based login keychain on purpose. Attaching a
  // SecAccessControl (e.g. .biometryCurrentSet) routes the item to the
  // data-protection keychain, which on macOS requires keychain entitlements
  // backed by a provisioning profile — the Developer ID release signature
  // carries none, so every store failed with errSecMissingEntitlement
  // (-34018) and cloud autocomplete could never save its key. Silent access
  // to the login-keychain item is still bound to this app's code signature.
  func storeAPIKey(_ apiKey: String) throws { try store(apiKey, binding: nil) }

  func storeAPIKey(_ apiKey: String, binding: String) throws {
    try store(apiKey, binding: binding)
  }

  private func store(_ apiKey: String, binding: String?) throws {
    var attributes: [String: Any] = [kSecValueData as String: Data(apiKey.utf8)]
    if let binding {
      // The key and its binding change in one Keychain operation. Stale
      // defaults from an interrupted Save cannot authorize the new key.
      attributes[kSecAttrGeneric as String] = Data(binding.utf8)
    }
    let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
    if updateStatus == errSecSuccess { return }
    guard updateStatus == errSecItemNotFound else {
      throw ProviderSettingsError.keychain(updateStatus)
    }

    let item = baseQuery.merging(attributes) { _, value in value }
    let addStatus = SecItemAdd(item as CFDictionary, nil)
    guard addStatus == errSecSuccess else { throw ProviderSettingsError.keychain(addStatus) }
  }

  func deleteAPIKey() throws {
    let status = SecItemDelete(baseQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw ProviderSettingsError.keychain(status)
    }
  }

  /// Checks for the saved Keychain item using metadata only (`kSecReturnAttributes`,
  /// never `kSecReturnData`), so startup presence detection never decrypts or mirrors
  /// the secret into UI state.
  func hasStoredAPIKey() -> Bool {
    if AppSupportLocation.isRunningTests(), service == Self.service {
      return false
    }
    var query = baseQuery
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
  }

  private var baseQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }

}

struct ProcessProviderEnvironment: ProviderEnvironmentManaging {
  // getenv exposes a borrowed C pointer. Serialize our reads through the copy
  // and our writes so another provider task cannot invalidate that pointer.
  private static let access = Mutex(())

  func value(forKey key: String) -> String? {
    Self.access.withLock { _ in
      guard let value = getenv(key) else { return nil }
      return String(cString: value)
    }
  }

  func setValue(_ value: String, forKey key: String) throws {
    try Self.access.withLock { _ in
      guard setenv(key, value, 1) == 0 else {
        throw ProviderSettingsError.environment(operation: "apply", key: key, code: errno)
      }
    }
  }

  func removeValue(forKey key: String) throws {
    try Self.access.withLock { _ in
      guard unsetenv(key) == 0 else {
        throw ProviderSettingsError.environment(operation: "remove", key: key, code: errno)
      }
    }
  }
}

@MainActor
final class ProviderSettings: ObservableObject {
  static let shared = ProviderSettings()

  nonisolated static let endpointEnvironmentKeys = [
    "PENSIEVE_COMPLETION_ENDPOINT", "LLM_ASSISTIVE_ENDPOINT", "LLM_FORMATTING_ENDPOINT",
    "LLM_ENDPOINT",
  ]
  nonisolated static let modelEnvironmentKeys = [
    "PENSIEVE_COMPLETION_MODEL", "LLM_ASSISTIVE_MODEL", "LLM_FORMATTING_MODEL", "LLM_MODEL",
  ]
  nonisolated static let apiKeyEnvironmentKeys = [
    "PENSIEVE_COMPLETION_API_KEY", "LLM_ASSISTIVE_API_KEY", "LLM_FORMATTING_API_KEY", "LLM_API_KEY",
  ]
  nonisolated static let anthropicAPIKeyEnvironmentKeys = ["LLM_ANTHROPIC_API_KEY"]
  nonisolated static let providerShapeEnvironmentKeys = [
    "PENSIEVE_COMPLETION_PROVIDER", "LLM_ASSISTIVE_PROVIDER", "LLM_FORMATTING_PROVIDER",
    "LLM_PROVIDER",
  ]

  struct ActiveRouteSummary: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
      case oauthAccount(providerName: String, hasFallbackChain: Bool)
      case apiKey(routeLabel: String, isReady: Bool, isLocalEndpoint: Bool)
      case inheritedEnvironment(routeLabel: String)
      case unconfigured
    }

    let kind: Kind
    let askRouteLabel: String
    let statusText: String
    let systemImage: String
    let accessibilityIdentifier: String
  }

  private nonisolated static let endpointDefaultsKey = "Pensieve.completionProvider.endpoint"
  private static let modelDefaultsKey = "Pensieve.completionProvider.model"
  private nonisolated static let providerShapeDefaultsKey = "Pensieve.completionProvider.shape"
  private static let hasSavedAPIKeyDefaultsKey = "Pensieve.completionProvider.hasSavedAPIKey"
  private nonisolated static let savedAPIKeyBindingDefaultsKey =
    "Pensieve.completionProvider.savedAPIKeyBinding"
  private nonisolated static let savedAPIKeyAccess = Mutex(())
  private static let completionEndpointKey = "PENSIEVE_COMPLETION_ENDPOINT"
  private static let completionModelKey = "PENSIEVE_COMPLETION_MODEL"
  private static let completionProviderKey = "PENSIEVE_COMPLETION_PROVIDER"

  @Published var providerShape: CompletionProviderShape
  @Published var endpoint: String
  @Published var model: String
  @Published var apiKey: String
  @Published private(set) var hasSavedKeychainAPIKey: Bool
  @Published private(set) var saveStatus: String?
  @Published private(set) var lastError: String?
  @Published private(set) var discoveredModels: [DiscoveredProviderModel] = []
  @Published private(set) var modelDiscoveryStatus: String?
  @Published private(set) var isDiscoveringModels = false

  private let defaults: UserDefaults
  private let keychain: ProviderAPIKeyStoring
  private let environment: ProviderEnvironmentManaging
  private let oauthTokenStore: any OAuthAccountTokenStoring
  private let defaultFallbackChainEnabled: Bool
  private let allowSharedAccountFallback: Bool
  private let modelDiscovery: ProviderModelDiscovering
  private var discoveryGeneration: UInt64 = 0
  private var discoveryTask: Task<Void, Never>?
  private let launchHadEndpointEnvironment: Bool
  private let launchHadModelEnvironment: Bool
  private var didSaveExplicitConfiguration = false

  init(
    defaults: UserDefaults = .standard,
    keychain: ProviderAPIKeyStoring = KeychainProviderAPIKeyStore(),
    environment: ProviderEnvironmentManaging = ProcessProviderEnvironment(),
    oauthTokenStore: (any OAuthAccountTokenStoring)? = nil,
    defaultFallbackChainEnabled: Bool = false,
    allowSharedAccountFallback: Bool = !AppSupportLocation.isRunningTests(),
    modelDiscovery: ProviderModelDiscovering? = nil
  ) {
    self.defaults = defaults
    self.keychain = keychain
    self.environment = environment
    self.oauthTokenStore = oauthTokenStore ?? KeychainOAuthAccountTokenStore()
    self.defaultFallbackChainEnabled = defaultFallbackChainEnabled
    self.allowSharedAccountFallback = allowSharedAccountFallback
    self.modelDiscovery = modelDiscovery ?? ProviderModelDiscovery(defaults: defaults)
    let persistedShape =
      CompletionProviderShape(
        rawValue: defaults.string(forKey: Self.providerShapeDefaultsKey) ?? ""
      ) ?? .openAIResponses
    self.providerShape = persistedShape
    self.endpoint = persistedShape.normalizeEndpoint(
      defaults.string(forKey: Self.endpointDefaultsKey) ?? "")
    self.model = defaults.string(forKey: Self.modelDefaultsKey) ?? ""
    self.apiKey = ""
    let keychainHasItem = keychain.hasStoredAPIKey()
    let defaultsHint = defaults.bool(forKey: Self.hasSavedAPIKeyDefaultsKey)
    if keychain is KeychainProviderAPIKeyStore && !AppSupportLocation.isRunningTests() {
      self.hasSavedKeychainAPIKey = keychainHasItem
    } else {
      self.hasSavedKeychainAPIKey = keychainHasItem || defaultsHint
    }
    self.saveStatus = nil
    self.lastError = nil
    self.launchHadEndpointEnvironment = Self.hasNonEmptyValue(
      in: Self.endpointEnvironmentKeys, environment: environment)
    self.launchHadModelEnvironment = Self.hasNonEmptyValue(
      in: Self.modelEnvironmentKeys, environment: environment)

    do {
      try applyPersistedConfigurationAtLaunch()
    } catch {
      self.lastError = error.localizedDescription
    }
  }

  var isAPIKeyLanePinned: Bool {
    GrokAccount.apiKeyLaneIsPinned(defaults)
  }

  var hasFallbackChainActive: Bool {
    defaultFallbackChainEnabled || AIProviderRuntime.hasFallbackChainEnvironment(in: environment)
  }

  /// True when an API key is available for the active remote endpoint (typed in UI,
  /// provided via environment, or saved in Keychain for a user-owned endpoint).
  /// Respects the launch safety rule: never pairs a saved Keychain key with an
  /// inherited developer environment endpoint/model.
  var hasEffectiveAPIKey: Bool {
    if canUseDraftAPIKey, !trimmed(apiKey).isEmpty { return true }
    let keySearch =
      activeAPIKeyShape == .anthropicMessages
      ? Self.anthropicAPIKeyEnvironmentKeys + Self.apiKeyEnvironmentKeys
      : Self.apiKeyEnvironmentKeys
    if Self.hasNonEmptyValue(in: keySearch, environment: environment) { return true }
    return canReuseSavedKeychainAPIKey
  }

  /// Resolves the API key for an Ask request without ever reflecting the secret into
  /// `self.apiKey`. Respects the launch boundary against pairing a saved Keychain
  /// secret with an inherited developer environment endpoint/model.
  func resolvedAPIKeyForAsk() -> String? {
    if canUseDraftAPIKey {
      let typed = trimmed(apiKey)
      if !typed.isEmpty { return typed }
    }
    let keySearch =
      activeAPIKeyShape == .anthropicMessages
      ? Self.anthropicAPIKeyEnvironmentKeys + Self.apiKeyEnvironmentKeys
      : Self.apiKeyEnvironmentKeys
    if let envKey = Self.firstNonEmptyValue(for: keySearch, in: environment) {
      return envKey
    }
    guard canReuseSavedKeychainAPIKey else { return nil }
    guard
      let stored = try? Self.loadSavedAPIKey(
        shape: activeAPIKeyShape,
        endpoint: activeAPIKeyShape.normalizeEndpoint(activeAPIKeyEndpoint),
        defaults: defaults, keychain: keychain)
    else { return nil }
    let cleaned = trimmed(stored)
    return cleaned.isEmpty ? nil : cleaned
  }

  /// Canonical Ask provider configuration carrying `hasSavedAPIKey` so readiness survives
  /// app restarts without mirroring the raw Keychain secret into SwiftUI view state.
  var askProviderConfiguration: AskProviderConfiguration {
    let shape = activeAPIKeyShape
    return AskProviderConfiguration(
      wire: shape.rawValue,
      endpoint: shape.normalizeEndpoint(activeAPIKeyEndpoint),
      model: activeAPIKeyModel,
      apiKey: canUseDraftAPIKey ? apiKey : "",
      hasSavedAPIKey: hasEffectiveAPIKey)
  }

  /// Human-readable active Ask route label (e.g. `"assistant-medium · api.libraxis.com"`
  /// or `"gpt-5.4 · Codex"`), ready for display in the Ask header and Settings.
  var activeAskRouteLabel: String {
    activeRouteSummary().askRouteLabel
  }

  func activeAskRouteLabel(
    grok: GrokAccountSnapshot? = nil,
    codex: CodexAccountSnapshot? = nil
  ) -> String {
    activeRouteSummary(grok: grok, codex: codex).askRouteLabel
  }

  /// Honest routing summary reflecting the actual active lane (OAuth vs API key vs
  /// inherited environment) and whether a fallback chain is genuinely enabled.
  func activeRouteSummary(
    grok: GrokAccountSnapshot? = nil,
    codex: CodexAccountSnapshot? = nil
  ) -> ActiveRouteSummary {
    if let oauth = activeOAuthProvider(grok: grok, codex: codex) {
      let oauthModel = oauth.resolveModel(environment: environment)
      let shortName: String
      switch oauth {
      case .openAIResponses: shortName = "Codex"
      case .xAIResponses: shortName = "Grok"
      case .googleGemini: shortName = "Gemini"
      }
      let routeLabel = "\(oauthModel) · \(shortName)"
      let fallback = hasFallbackChainActive
      let status =
        fallback
        ? "Ask and autocomplete use \(oauth.displayName) (fallback chain enabled)."
        : "Ask and autocomplete use \(oauth.displayName)."
      return ActiveRouteSummary(
        kind: .oauthAccount(providerName: oauth.displayName, hasFallbackChain: fallback),
        askRouteLabel: routeLabel,
        statusText: status,
        systemImage: "checkmark.seal.fill",
        accessibilityIdentifier: "pensieve.provider.oauthActive")
    }

    let apiRouteLabel = Self.formatRouteLabel(
      model: activeAPIKeyModel,
      endpoint: activeAPIKeyShape.normalizeEndpoint(activeAPIKeyEndpoint),
      fallbackName: activeAPIKeyShape.displayName)

    let hasExplicitDraft = !trimmed(endpoint).isEmpty && !trimmed(model).isEmpty
    if hasExplicitDraft && (!usesInheritedEnvironmentAtLaunch || didSaveExplicitConfiguration) {
      let normalized = providerShape.normalizeEndpoint(endpoint)
      let isLocal = Self.isLocalProviderEndpoint(normalized)
      let isReady = isLocal || hasEffectiveAPIKey
      let status: String
      if isLocal {
        status = "Active route: \(apiRouteLabel) (local endpoint, no API key required)."
      } else if isReady {
        status = "Active route: \(apiRouteLabel) (API key ready)."
      } else {
        status = "Active route: \(apiRouteLabel) — add an API key to use Ask."
      }
      return ActiveRouteSummary(
        kind: .apiKey(routeLabel: apiRouteLabel, isReady: isReady, isLocalEndpoint: isLocal),
        askRouteLabel: apiRouteLabel,
        statusText: status,
        systemImage: isReady ? "checkmark.circle.fill" : "key.fill",
        accessibilityIdentifier: "pensieve.provider.routeActive")
    }

    if usesInheritedEnvironmentAtLaunch {
      return ActiveRouteSummary(
        kind: .inheritedEnvironment(routeLabel: apiRouteLabel),
        askRouteLabel: apiRouteLabel,
        statusText: "Provider configured by environment: \(apiRouteLabel).",
        systemImage: "terminal",
        accessibilityIdentifier: "pensieve.provider.envActive")
    }

    return ActiveRouteSummary(
      kind: .unconfigured,
      askRouteLabel: apiRouteLabel,
      statusText: "",
      systemImage: "questionmark.circle",
      accessibilityIdentifier: "pensieve.provider.unconfigured")
  }

  var isOAuthAccountSignedIn: Bool {
    if OAuthAccountRuntime.hasSignedInAccount(in: environment, tokenStore: oauthTokenStore) {
      return true
    }
    if allowSharedAccountFallback {
      return GrokAccount.shared.snapshot.isSignedIn || CodexAccount.shared.snapshot.isSignedIn
    }
    return false
  }

  var activeOAuthProviderDisplayName: String? {
    activeOAuthProvider()?.displayName
  }

  private func activeOAuthProvider(
    grok: GrokAccountSnapshot? = nil,
    codex: CodexAccountSnapshot? = nil
  ) -> OAuthAccountProvider? {
    guard !isAPIKeyLanePinned else { return nil }
    let resolvedGrok = grok ?? (allowSharedAccountFallback ? GrokAccount.shared.snapshot : nil)
    let resolvedCodex = codex ?? (allowSharedAccountFallback ? CodexAccount.shared.snapshot : nil)
    if resolvedGrok?.askUsesGrok == true {
      return .xAIResponses
    }
    if resolvedCodex?.askUsesCodex == true {
      return .openAIResponses
    }
    for provider in OAuthAccountRuntime.orderedProviders(in: environment, defaults: defaults) {
      if let tokens = oauthTokenStore.loadTokens(for: provider, environment: environment),
        tokens.hasUsableCredentials
      {
        return provider
      }
    }
    if resolvedGrok?.isSignedIn == true {
      return .xAIResponses
    }
    if resolvedCodex?.isSignedIn == true {
      return .openAIResponses
    }
    return nil
  }

  /// Draft keys stay local until Save. An inherited launch keeps Ask on the
  /// inherited endpoint and inherited credentials together.
  private var canUseDraftAPIKey: Bool {
    !usesInheritedEnvironmentAtLaunch || didSaveExplicitConfiguration
  }

  /// Saved Keychain keys authorize reuse only for the origin and wire shape
  /// committed with that key. A model-only edit on the same origin still works.
  private var canReuseSavedKeychainAPIKey: Bool {
    guard hasSavedKeychainAPIKey else { return false }
    guard canUseDraftAPIKey else { return false }
    return Self.matchesSavedAPIKey(
      shape: activeAPIKeyShape, endpoint: activeAPIKeyShape.normalizeEndpoint(activeAPIKeyEndpoint),
      defaults: defaults)
  }

  private nonisolated static func committedSavedKeyBinding(in defaults: UserDefaults) -> String? {
    if let stored = defaults.string(forKey: Self.savedAPIKeyBindingDefaultsKey) {
      return stored
    }
    // Older versions saved the key alongside these defaults without a binding.
    // Only the persisted route can establish its origin and shape.
    let persistedShape =
      CompletionProviderShape(
        rawValue: defaults.string(forKey: Self.providerShapeDefaultsKey) ?? ""
      ) ?? .openAIResponses
    let persistedEndpoint = persistedShape.normalizeEndpoint(
      defaults.string(forKey: Self.endpointDefaultsKey) ?? "")
    return Self.savedAPIKeyBinding(shape: persistedShape, endpoint: persistedEndpoint)
  }

  private nonisolated static func matchesSavedAPIKey(
    shape: CompletionProviderShape, endpoint: String, defaults: UserDefaults
  ) -> Bool {
    guard let candidate = savedAPIKeyBinding(shape: shape, endpoint: endpoint) else { return false }
    return candidate == committedSavedKeyBinding(in: defaults)
  }

  nonisolated static func loadSavedAPIKey(
    shape: CompletionProviderShape, endpoint: String, defaults: UserDefaults,
    keychain: any ProviderAPIKeyStoring
  ) throws -> String? {
    try savedAPIKeyAccess.withLock { _ in
      guard let binding = savedAPIKeyBinding(shape: shape, endpoint: endpoint),
        binding == committedSavedKeyBinding(in: defaults)
      else { return nil }
      return try keychain.loadAPIKey(matching: binding)
    }
  }

  nonisolated static func savedAPIKeyBinding(
    shape: CompletionProviderShape, endpoint: String
  ) -> String? {
    guard let origin = providerOrigin(for: endpoint) else { return nil }
    return "\(shape.rawValue)|\(origin)"
  }

  nonisolated static func providerOrigin(for endpoint: String) -> String? {
    guard let url = URL(string: endpoint),
      let scheme = url.scheme?.lowercased(),
      let host = url.host?.lowercased(),
      scheme == "https" || scheme == "http", !host.isEmpty
    else { return nil }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(host):\(port)"
  }

  private var activeAPIKeyEndpoint: String {
    if usesInheritedEnvironmentAtLaunch && !didSaveExplicitConfiguration,
      let envEndpoint = Self.firstNonEmptyValue(
        for: Self.endpointEnvironmentKeys, in: environment)
    {
      return envEndpoint
    }
    let current = trimmed(endpoint)
    if !current.isEmpty { return current }
    return Self.firstNonEmptyValue(for: Self.endpointEnvironmentKeys, in: environment) ?? ""
  }

  private var activeAPIKeyModel: String {
    if usesInheritedEnvironmentAtLaunch && !didSaveExplicitConfiguration,
      let envModel = Self.firstNonEmptyValue(for: Self.modelEnvironmentKeys, in: environment)
    {
      return envModel
    }
    let current = trimmed(model)
    if !current.isEmpty { return current }
    return Self.firstNonEmptyValue(for: Self.modelEnvironmentKeys, in: environment) ?? ""
  }

  private var activeAPIKeyShape: CompletionProviderShape {
    if usesInheritedEnvironmentAtLaunch && !didSaveExplicitConfiguration {
      return Self.providerShape(in: environment, endpoint: activeAPIKeyEndpoint)
    }
    return providerShape
  }

  nonisolated static func formatRouteLabel(
    model: String,
    endpoint: String,
    fallbackName: String
  ) -> String {
    let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let hostLabel: String? = {
      guard let url = URL(string: endpoint), let host = url.host, !host.isEmpty else {
        return nil
      }
      if let port = url.port {
        return "\(host):\(port)"
      }
      return host
    }()
    switch (trimmedModel.isEmpty ? nil : trimmedModel, hostLabel) {
    case (let m?, let h?):
      return "\(m) · \(h)"
    case (let m?, nil):
      return m
    case (nil, let h?):
      return "\(fallbackName) · \(h)"
    case (nil, nil):
      return fallbackName
    }
  }

  /// Autocomplete is configured when an explicit endpoint + model are set,
  /// when an OAuth account is signed in (Tier 1), or when the Libraxis/OpenRouter
  /// fallback chain (Tier 2/3) is explicitly opted in.
  var isConfigured: Bool {
    (Self.hasNonEmptyValue(in: Self.endpointEnvironmentKeys, environment: environment)
      && Self.hasNonEmptyValue(in: Self.modelEnvironmentKeys, environment: environment))
      || isOAuthAccountSignedIn
      || AIProviderRuntime.hasFallbackChainEnvironment(in: environment)
      || defaultFallbackChainEnabled
  }

  var isDraftValid: Bool {
    !trimmed(endpoint).isEmpty && !trimmed(model).isEmpty
  }

  var usesInheritedEnvironmentAtLaunch: Bool {
    launchHadEndpointEnvironment && launchHadModelEnvironment
  }

  @MainActor
  func providerShapeDidChange() {
    cancelModelDiscovery(clearModels: true)
    let lowercasedEndpoint = endpoint.lowercased()
    if lowercasedEndpoint.contains("api.openai.com")
      || lowercasedEndpoint.contains("api.anthropic.com")
      || trimmed(endpoint).isEmpty
    {
      endpoint = providerShape.endpointPrompt
    } else {
      endpoint = providerShape.normalizeEndpoint(endpoint)
    }
    let normalizedModel = trimmed(model).lowercased()
    if providerShape == .anthropicMessages, normalizedModel.hasPrefix("gpt-") {
      model = ""
    } else if providerShape == .openAIResponses, normalizedModel.hasPrefix("claude-") {
      model = ""
    }
  }

  @MainActor
  func providerDiscoveryInputDidChange() {
    cancelModelDiscovery(clearModels: true)
  }

  @MainActor
  func discoverModels() async {
    discoveryTask?.cancel()
    discoveryGeneration &+= 1
    let generation = discoveryGeneration
    let shape = providerShape
    let endpoint = shape.normalizeEndpoint(endpoint)
    let enteredAPIKey = trimmed(apiKey)
    isDiscoveringModels = true
    modelDiscoveryStatus = nil
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.discoveryGeneration == generation {
          self.isDiscoveringModels = false
          self.discoveryTask = nil
        }
      }
      do {
        let apiKey: String
        if enteredAPIKey.isEmpty {
          apiKey =
            try Self.loadSavedAPIKey(
              shape: shape, endpoint: endpoint, defaults: self.defaults, keychain: self.keychain)
            ?? ""
        } else {
          apiKey = enteredAPIKey
        }
        let result = try await self.modelDiscovery.discover(
          shape: shape, endpoint: endpoint, apiKey: apiKey)
        try Task.checkCancellation()
        guard self.discoveryGeneration == generation,
          self.providerShape == shape,
          shape.normalizeEndpoint(self.endpoint) == endpoint
        else { return }
        self.discoveredModels = result.models
        switch result.source {
        case .fresh:
          self.modelDiscoveryStatus = "Found \(result.models.count) models."
        case .cache:
          self.modelDiscoveryStatus =
            "Provider unavailable — showing the last known model list."
        }
      } catch is CancellationError {
        return
      } catch {
        guard self.discoveryGeneration == generation else { return }
        self.discoveredModels = []
        self.modelDiscoveryStatus = error.localizedDescription
      }
    }
    discoveryTask = task
    await task.value
  }

  @MainActor
  private func cancelModelDiscovery(clearModels: Bool) {
    discoveryGeneration &+= 1
    discoveryTask?.cancel()
    discoveryTask = nil
    isDiscoveringModels = false
    if clearModels { discoveredModels = [] }
    modelDiscoveryStatus = nil
  }

  /// Explicit Save is the user override: it writes the highest-priority
  /// autocomplete variables, separate from the engine's Ask lane. At launch, any inherited provider
  /// variable wins and persisted UI values only fill missing fields. This keeps
  /// terminal/developer workflows intact while making Finder launches work.
  func save() throws {
    do {
      let rawEndpoint = trimmed(endpoint)
      let model = trimmed(model)
      let apiKey = trimmed(apiKey)
      guard !rawEndpoint.isEmpty else { throw ProviderSettingsError.endpointRequired }
      guard !model.isEmpty else { throw ProviderSettingsError.modelRequired }
      let endpoint = providerShape.normalizeEndpoint(rawEndpoint)

      try Self.savedAPIKeyAccess.withLock { _ in
        if !apiKey.isEmpty {
          guard let binding = Self.savedAPIKeyBinding(shape: providerShape, endpoint: endpoint)
          else { throw ProviderSettingsError.invalidEndpoint }
          try keychain.storeAPIKey(apiKey, binding: binding)
          defaults.set(binding, forKey: Self.savedAPIKeyBindingDefaultsKey)
          defaults.set(true, forKey: Self.hasSavedAPIKeyDefaultsKey)
        } else if defaults.object(forKey: Self.savedAPIKeyBindingDefaultsKey) == nil {
          // Freeze the legacy binding before replacing its source settings. An
          // empty binding records that there was no persisted origin to trust.
          defaults.set(
            Self.committedSavedKeyBinding(in: defaults) ?? "",
            forKey: Self.savedAPIKeyBindingDefaultsKey)
        }
        defaults.set(endpoint, forKey: Self.endpointDefaultsKey)
        defaults.set(model, forKey: Self.modelDefaultsKey)
        defaults.set(providerShape.rawValue, forKey: Self.providerShapeDefaultsKey)
      }
      if !apiKey.isEmpty { hasSavedKeychainAPIKey = true }
      self.endpoint = endpoint
      self.model = model
      self.apiKey = ""
      didSaveExplicitConfiguration = true

      try setManagedValue(endpoint, forKey: Self.completionEndpointKey)
      try setManagedValue(model, forKey: Self.completionModelKey)
      try setManagedValue(providerShape.rawValue, forKey: Self.completionProviderKey)

      lastError = nil
      saveStatus = "Saved and applied to AI features."
      NotificationCenter.default.post(name: .completionProviderSettingsDidChange, object: self)
    } catch {
      saveStatus = nil
      lastError = error.localizedDescription
      throw error
    }
  }

  func forgetSavedAPIKey() throws {
    do {
      try Self.savedAPIKeyAccess.withLock { _ in
        try keychain.deleteAPIKey()
        defaults.set(false, forKey: Self.hasSavedAPIKeyDefaultsKey)
        defaults.removeObject(forKey: Self.savedAPIKeyBindingDefaultsKey)
      }
      hasSavedKeychainAPIKey = false
      apiKey = ""
      lastError = nil
      saveStatus = "Saved API key removed."
      NotificationCenter.default.post(name: .completionProviderSettingsDidChange, object: self)
    } catch {
      saveStatus = nil
      lastError = error.localizedDescription
      throw error
    }
  }

  private func applyPersistedConfigurationAtLaunch() throws {
    let persistedEndpoint = providerShape.normalizeEndpoint(endpoint)
    let persistedModel = trimmed(model)
    try fillMissingEnvironmentValue(
      persistedEndpoint,
      aliases: Self.endpointEnvironmentKeys,
      key: Self.completionEndpointKey)
    try fillMissingEnvironmentValue(
      persistedModel, aliases: Self.modelEnvironmentKeys, key: Self.completionModelKey)
    if !launchHadEndpointEnvironment && !launchHadModelEnvironment
      && !persistedEndpoint.isEmpty && !persistedModel.isEmpty
      && Self.explicitProviderShape(in: environment) == nil
    {
      try setManagedValue(providerShape.rawValue, forKey: Self.completionProviderKey)
    }
    // Never pair a saved secret with a developer-inherited endpoint/model: a
    // stale cloud key must not be sent to an unrelated local or test server.
    // Developers can provide an env key explicitly; a deliberate UI Save also
    // binds the visible triple and applies it as one user-owned override.
  }

  private func fillMissingEnvironmentValue(
    _ value: String,
    aliases: [String],
    key: String
  ) throws {
    guard !value.isEmpty else { return }
    guard !Self.hasNonEmptyValue(in: aliases, environment: environment) else { return }
    try setManagedValue(value, forKey: key)
  }

  private func setManagedValue(_ value: String, forKey key: String) throws {
    guard !trimmed(value).isEmpty else { return }
    try environment.setValue(value, forKey: key)
  }

  private func trimmed(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Shared with Ask readiness: the exact loopback set (localhost, 127.0.0.1,
  /// ::1) that may run without an API key. Exact host match only — a
  /// lookalike such as `127.0.0.1.evil.com` is remote.
  nonisolated static func isLocalProviderEndpoint(_ endpoint: String) -> Bool {
    guard let host = URL(string: endpoint)?.host?.lowercased() else { return false }
    return host == "localhost" || host == "127.0.0.1" || host == "::1"
  }

  /// Canonicalizes UI-managed OpenAI-compatible endpoints to OpenAI Responses.
  nonisolated static func normalizeOpenAIResponsesEndpoint(_ endpoint: String) -> String {
    var base = endpoint.trimmingCharacters(
      in: .whitespacesAndNewlines.union(.init(charactersIn: "/")))
    guard !base.isEmpty else { return "" }

    for suffix in ["/v1/responses", "/v1/chat/completions", "/v1/completions"]
    where base.hasSuffix(suffix) {
      base.removeLast(suffix.count)
      return base + "/v1/responses"
    }
    if base.hasSuffix("/v1") {
      base.removeLast(3)
    }
    return base + "/v1/responses"
  }

  nonisolated static func normalizeAnthropicMessagesEndpoint(_ endpoint: String) -> String {
    var base = endpoint.trimmingCharacters(
      in: .whitespacesAndNewlines.union(.init(charactersIn: "/")))
    guard !base.isEmpty else { return "" }

    for suffix in ["/v1/messages", "/v1/responses", "/v1/chat/completions"]
    where base.hasSuffix(suffix) {
      base.removeLast(suffix.count)
      return base + "/v1/messages"
    }
    if base.hasSuffix("/v1") {
      base.removeLast(3)
    }
    return base + "/v1/messages"
  }

  nonisolated static func firstNonEmptyValue(
    for keys: [String],
    in environment: any ProviderEnvironmentManaging
  ) -> String? {
    for key in keys {
      guard
        let value = environment.value(forKey: key)?.trimmingCharacters(
          in: .whitespacesAndNewlines),
        !value.isEmpty
      else { continue }
      return value
    }
    return nil
  }

  nonisolated static func explicitProviderShape(
    in environment: any ProviderEnvironmentManaging
  ) -> CompletionProviderShape? {
    for key in providerShapeEnvironmentKeys {
      guard
        let raw = environment.value(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
        !raw.isEmpty,
        let shape = CompletionProviderShape(rawValue: raw)
      else { continue }
      return shape
    }
    return nil
  }

  nonisolated static func providerShape(
    in environment: any ProviderEnvironmentManaging,
    endpoint: String
  ) -> CompletionProviderShape {
    if let explicit = explicitProviderShape(in: environment) {
      return explicit
    }
    let lowercased = endpoint.lowercased()
    if lowercased.contains("api.anthropic.com") || lowercased.hasSuffix("/v1/messages") {
      return .anthropicMessages
    }
    return .openAIResponses
  }

  private static func hasNonEmptyValue(
    in keys: [String],
    environment: ProviderEnvironmentManaging
  ) -> Bool {
    firstNonEmptyValue(for: keys, in: environment) != nil
  }
}

/// Keep API keys off redirects that switch provider, route, or HTTP method.
final class ProviderAPIKeyRedirectGuard: NSObject, URLSessionTaskDelegate {
  static let shared = ProviderAPIKeyRedirectGuard()

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let original = task.originalRequest,
      original.value(forHTTPHeaderField: "x-api-key") != nil
    else {
      completionHandler(request)
      return
    }
    guard let source = original.url, let destination = request.url,
      let origin = ProviderSettings.providerOrigin(for: source.absoluteString),
      origin == ProviderSettings.providerOrigin(for: destination.absoluteString),
      let sourcePath = URLComponents(url: source, resolvingAgainstBaseURL: false)?
        .percentEncodedPath,
      sourcePath
        == URLComponents(url: destination, resolvingAgainstBaseURL: false)?.percentEncodedPath,
      original.httpMethod == request.httpMethod
    else {
      completionHandler(nil)
      return
    }
    completionHandler(request)
  }
}
