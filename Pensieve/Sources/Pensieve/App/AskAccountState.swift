import Combine
import Foundation

/// One account/routing snapshot for Settings and every Ask composer. Reads and
/// writes are ordered so a late refresh cannot resurrect an earlier selection.
@MainActor
final class AskAccountState {
  struct Snapshot {
    var grok: GrokAccountSnapshot
    var codex: CodexAccountSnapshot
  }

  enum Choice {
    case account, apiKey, automatic
  }

  static let shared = AskAccountState(
    defaults: .standard,
    environment: AppSupportLocation.isRunningTests() ? nil : ProcessProviderEnvironment())
  @Published private(set) var snapshot: Snapshot?
  let bridge: any OAuthAccountBridging
  private let defaults: UserDefaults?
  private let environment: (any ProviderEnvironmentManaging)?
  private var apiKeySelected: Bool
  private var pending: Task<Void, Never>?

  init(
    bridge: (any OAuthAccountBridging)? = nil, defaults: UserDefaults? = nil,
    environment: (any ProviderEnvironmentManaging)? = nil
  ) {
    self.bridge =
      bridge
      ?? (AppSupportLocation.isRunningTests()
        ? InertOAuthAccountBridge() : NativeOAuthAccountBridge())
    self.defaults = defaults
    self.environment = environment
    apiKeySelected = GrokAccount.apiKeyLaneIsPinned(defaults)
    if bridge == nil, !apiKeySelected, let pinned = GrokAccount.pinnedAccountProvider(defaults) {
      try? self.bridge.setAssistiveProviderID(pinned)
    }
  }

  func refresh() async {
    let previous = pending
    let task = Task {
      await previous?.value
      await readSnapshot()
    }
    pending = task
    await task.value
  }

  func select(_ providerID: String, choice: Choice) async throws {
    let previous = pending
    let task = Task {
      await previous?.value
      // A view task may have decided to adopt before an explicit click was
      // queued. Recheck the committed preference at execution time.
      if case .automatic = choice {
        if apiKeySelected { return }
        if let pinned = GrokAccount.pinnedAccountProvider(defaults), pinned != providerID { return }
      }
      let previousApiKeySelected = apiKeySelected
      let previousPinnedAccount = GrokAccount.pinnedAccountProvider(defaults)
      let bridge = self.bridge
      let environment = self.environment
      let previousLaneProvider = try await Self.offMain { () -> String in
        let priorProvider = bridge.assistiveProviderID()
        let key = "LLM_ASSISTIVE_PROVIDER"
        let previous = environment?.value(forKey: key)
        // Only update the legacy shared `LLM_ASSISTIVE_PROVIDER` variable when the
        // process environment already carried an override for it. Never inject it
        // into a clean environment where it could collide with provider-shape resolution.
        if let environment, previous != nil {
          if environment.value(forKey: "PENSIEVE_COMPLETION_PROVIDER") == nil {
            let endpoint =
              ProviderSettings.firstNonEmptyValue(
                for: ProviderSettings.endpointEnvironmentKeys, in: environment) ?? ""
            let shape = ProviderSettings.providerShape(in: environment, endpoint: endpoint)
            try environment.setValue(shape.rawValue, forKey: "PENSIEVE_COMPLETION_PROVIDER")
          }
          try environment.setValue(providerID, forKey: key)
        }
        do {
          try bridge.setAssistiveProviderID(providerID)
          guard bridge.assistiveProviderID() == providerID else {
            throw AskAgentError.failure(
              msg: "The account runtime did not apply the selected Ask provider.")
          }
          return priorProvider
        } catch {
          if let environment, let previous {
            try environment.setValue(previous, forKey: key)
          }
          throw error
        }
      }
      switch choice {
      case .account:
        apiKeySelected = false
        GrokAccount.pinAccount(providerID, defaults: defaults)
      case .apiKey:
        apiKeySelected = true
        GrokAccount.pinAPIKey(defaults)
      case .automatic:
        break
      }
      let committedSelectionChanged =
        previousLaneProvider != providerID
        || previousApiKeySelected != apiKeySelected
        || previousPinnedAccount != GrokAccount.pinnedAccountProvider(defaults)
      await readSnapshot()
      if committedSelectionChanged {
        NotificationCenter.default.post(name: .completionProviderSettingsDidChange, object: nil)
      }
    }
    pending = Task { _ = try? await task.value }
    try await task.value
  }

  private func readSnapshot() async {
    let previousSignedIn =
      (snapshot?.grok.isSignedIn ?? false) || (snapshot?.codex.isSignedIn ?? false)
    let bridge = self.bridge
    guard
      let read = try? await Self.offMain({
        (bridge.availableProviders(), bridge.assistiveProviderID())
      })
    else { return }
    var grok = GrokAccountSnapshot(providers: read.0, assistiveProviderID: read.1)
    var codex = CodexAccountSnapshot(providers: read.0, assistiveProviderID: read.1)
    // OAuth and API-key requests can share a provider id. Account presence
    // alone must not turn an explicit API-key selection back into OAuth.
    if apiKeySelected {
      grok.askUsesGrok = false
      codex.askUsesCodex = false
    }
    grok.askUsesCodex = codex.askUsesCodex
    snapshot = Snapshot(grok: grok, codex: codex)
    let nowSignedIn = grok.isSignedIn || codex.isSignedIn
    if previousSignedIn != nowSignedIn {
      NotificationCenter.default.post(name: .completionProviderSettingsDidChange, object: nil)
    }
  }

  nonisolated private static func offMain<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(with: Result { try work() })
      }
    }
  }
}
