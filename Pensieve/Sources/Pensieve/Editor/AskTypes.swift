import Foundation

enum AskThreadPhase: Equatable, Sendable {
  case idle
  case streaming
  case completed
  case failed(String)
}

struct AskTurn: Equatable, Identifiable, Sendable {
  enum Role: Equatable, Sendable {
    case user
    case assistant
    // Historical transcripts retain this role when restored from disk.
    case dictation
  }

  let id: UUID
  var role: Role
  var text: String
  var isStreaming: Bool
  /// Exact pending-attachment IDs joined to this user turn at send time.
  var attachmentIDs: [UUID]

  init(
    id: UUID = UUID(), role: Role, text: String, isStreaming: Bool = false,
    attachmentIDs: [UUID] = []
  ) {
    self.id = id
    self.role = role
    self.text = text
    self.isStreaming = isStreaming
    self.attachmentIDs = attachmentIDs
  }
}

/// The credential Ask is gated on. Which case applies is read from the lane Ask
/// actually streams through — Pensieve's embedded assistive lane (see
/// `GrokAccountSnapshot.askProvider(apiKey:)`) — so Pensieve keeps no provider
/// choice of its own that could disagree with where a question is sent.
enum AskProvider: Equatable, Sendable {
  /// OpenAI / Anthropic: the configured provider's API key (the W5 rule).
  case apiKey(String?)
  case onDevice
  /// Grok (xAI), authenticated by device-code OAuth — never by an API key field.
  case grok(accountAuthorized: Bool)
  /// Codex (OpenAI account), authenticated by the provider's OAuth sign-in —
  /// never by the API-key field.
  case codex(accountAuthorized: Bool)
}

/// Concise, non-content briefing describing a thread's attached context and active
/// editor target so the Ask model knows what is available before calling tools.
struct AskContextBrief: Equatable, Sendable {
  let roots: [String]
  let files: [String]
  let draftPath: String?
  let activeDocumentPath: String?
  let activeDocumentTitle: String?
  let hasActiveSelection: Bool?
  let selectionUTF16Length: Int?
  let allowedFileCount: Int

  init(
    context: AskContext,
    activeDocumentPath: String? = nil,
    activeDocumentTitle: String? = nil,
    hasActiveSelection: Bool? = nil,
    selectionUTF16Length: Int? = nil,
    allowedFileCount: Int = 0
  ) {
    self.roots = context.roots.map(\.path).sorted()
    self.files = context.files.map(\.url.path)
    self.draftPath = context.draftPath
    self.activeDocumentPath = activeDocumentPath
    self.activeDocumentTitle = activeDocumentTitle
    self.hasActiveSelection = hasActiveSelection
    self.selectionUTF16Length = selectionUTF16Length
    self.allowedFileCount = allowedFileCount
  }

  var isEmpty: Bool {
    roots.isEmpty && files.isEmpty && draftPath == nil && activeDocumentPath == nil
  }
}

/// The endpoint and model an API-key send is actually configured with. Ask
/// readiness reads this so a genuinely loopback Responses endpoint can run
/// without a credential while remote providers keep the API-key rule, and so a
/// saved Keychain/environment API key makes Ask ready after restart without
/// mirroring the secret into UI state.
struct AskEndpointContext: Equatable, Sendable {
  var endpoint: String
  var model: String
  var hasSavedAPIKey: Bool

  init(endpoint: String, model: String, hasSavedAPIKey: Bool = false) {
    self.endpoint = endpoint
    self.model = model
    self.hasSavedAPIKey = hasSavedAPIKey
  }

  init?(configuration: AskProviderConfiguration?) {
    guard let configuration else { return nil }
    self.init(
      endpoint: configuration.endpoint,
      model: configuration.model,
      hasSavedAPIKey: configuration.hasSavedAPIKey)
  }
}

/// API-key providers are ready when the key is non-empty, when a saved
/// Keychain/environment key backs a valid configured endpoint + model, or when
/// the configured endpoint is a genuinely loopback HTTP(S) Responses endpoint
/// with a non-empty model (the donor's key-optional local lane). Grok and
/// Codex are ready only when the embedded engine reports that Pensieve
/// account authorized.
enum AskReadiness {
  static let apiKeyNotReadyMessage = "Add a provider API key in Settings before asking."
  static let grokNotReadyMessage = "Sign in to Grok in Settings ▸ AI before asking."
  static let codexNotReadyMessage = "Sign in to Codex in Settings ▸ AI before asking."

  static func isReady(_ provider: AskProvider, context: AskEndpointContext? = nil) -> Bool {
    switch provider {
    case .apiKey(let apiKey):
      let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !key.isEmpty { return true }
      if let context, context.hasSavedAPIKey,
        isValidRemoteOrLocalEndpoint(endpoint: context.endpoint, model: context.model)
      {
        return true
      }
      return context.map { isKeylessLoopback(endpoint: $0.endpoint, model: $0.model) } ?? false
    case .onDevice: return true
    case .grok(let accountAuthorized), .codex(let accountAuthorized):
      return accountAuthorized
    }
  }

  private static func isValidRemoteOrLocalEndpoint(endpoint: String, model: String) -> Bool {
    guard let url = URL(string: endpoint),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      url.host != nil
    else { return false }
    return !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Keyless Ask is lawful only against a real loopback server: a valid
  /// http(s) URL whose host is exactly localhost / 127.0.0.1 / ::1 (the
  /// shared `ProviderSettings` set — no parallel parser), with a model to
  /// send. Lookalike hosts and non-HTTP schemes stay on the API-key rule.
  static func isKeylessLoopback(endpoint: String, model: String) -> Bool {
    guard isValidRemoteOrLocalEndpoint(endpoint: endpoint, model: model) else { return false }
    return ProviderSettings.isLocalProviderEndpoint(endpoint)
  }

  static func notReadyMessage(for provider: AskProvider) -> String {
    switch provider {
    case .apiKey: return apiKeyNotReadyMessage
    case .onDevice: return "Configure an on-device model before asking."
    case .grok: return grokNotReadyMessage
    case .codex: return codexNotReadyMessage
    }
  }

  /// The composer's chip names the credential that will actually be used.
  static func chipLabel(for provider: AskProvider, context: AskEndpointContext? = nil) -> String {
    switch provider {
    case .apiKey:
      guard isReady(provider, context: context) else { return "Needs API key" }
      return (provider.apiKeyPresent || context?.hasSavedAPIKey == true)
        ? "Ready" : "Local endpoint ready"
    case .onDevice: return "On-device MLX"
    case .grok: return isReady(provider) ? "Grok ready" : "Grok: sign in"
    case .codex: return isReady(provider) ? "Codex ready" : "Codex: sign in"
    }
  }
}

extension AskProvider {
  fileprivate var apiKeyPresent: Bool {
    guard case .apiKey(let key) = self else { return false }
    return !(key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
  }
}
