import CodescribeBridge
import Foundation
import Synchronization

/// Uses the account DTOs already consumed by Settings. No methods in this
/// implementation construct or call the Codescribe config object.
final class NativeOAuthAccountBridge: CodescribeAccountBridging {
  private struct State: Sendable {
    var attempt: UUID?
    var device: OAuthAccountRuntime.DeviceSignIn?
    var providerID = ""
  }

  private let state = Mutex(State())
  private let tokens = KeychainOAuthAccountTokenStore()
  private let environment = ProcessProviderEnvironment()

  func availableProviders() -> [CsProviderOption] {
    [OAuthAccountProvider.openAIResponses, .xAIResponses].map { provider in
      let credentials = tokens.loadTokens(for: provider, environment: environment)
      return CsProviderOption(
        id: provider.rawValue, kind: provider.rawValue, displayName: provider.displayName,
        wire: CompletionProviderShape.openAIResponses.rawValue, endpoint: "", apiKeyAccount: "",
        apiKeySet: false, keyRequired: false, accountSignedIn: credentials != nil,
        accountLoginEnabled: true,
        accountStatusMessage: credentials == nil ? "Not signed in" : "Signed in",
        accountIdentity: credentials?.email, oauthClientId: nil)
    }
  }

  func assistiveLane() -> CsRuntimeLlmLane {
    let providerID = state.withLock { $0.providerID }
    return CsRuntimeLlmLane(
      lane: .assistive, providerId: providerID, providerDisplayName: "", wire: "", endpoint: "",
      model: "", keyAccount: "", keyPresent: false, accountAuth: false, available: true,
      unavailableReason: nil)
  }

  func setLaneProvider(lane: CsLlmLane, providerId: String) throws {
    state.withLock { $0.providerID = providerId }
  }

  func startAccountLogin(providerId: String) async throws -> CsAccountLoginResult {
    guard let provider = OAuthAccountProvider.normalize(providerId),
      provider == .openAIResponses || provider == .xAIResponses
    else { throw AskAgentError.failure(msg: "Account login is unavailable for this provider.") }

    let id = UUID()
    let started = state.withLock { current in
      guard current.attempt == nil else { return false }
      current.attempt = id
      return true
    }
    guard started else { throw AskAgentError.failure(msg: "A sign-in is already in progress.") }
    do {
      let device = try await OAuthAccountRuntime.DeviceSignIn.start(
        provider, environment: environment)
      try Task.checkCancellation()
      let accepted = state.withLock { current in
        guard current.attempt == id else { return false }
        current.device = device
        return true
      }
      guard accepted else { throw CancellationError() }
      return CsAccountLoginResult(
        providerId: providerId, status: "started",
        message:
          "Open the verification page and approve access (code \(device.userCode) if asked).",
        authUrl: device.verification.absoluteString, signedIn: false, clientIdConfigured: true)
    } catch {
      clear(id)
      throw error
    }
  }

  func awaitAccountLogin(providerId: String, timeoutSeconds: UInt64) async throws
    -> CsAccountLoginResult
  {
    guard
      let (id, device) = state.withLock({ current -> (UUID, OAuthAccountRuntime.DeviceSignIn)? in
        guard let id = current.attempt, let device = current.device,
          device.provider.rawValue == providerId
        else { return nil }
        return (id, device)
      })
    else { throw CancellationError() }
    defer { clear(id) }

    let credentials = try await device.redeem(timeout: timeoutSeconds) {
      self.state.withLock { $0.attempt == id }
    }
    try Task.checkCancellation()
    // A cancelled or superseded poll cannot install the returned tokens.
    try state.withLock { current in
      guard current.attempt == id else { throw CancellationError() }
      try tokens.persistNative(credentials, for: device.provider, environment: environment)
    }
    return CsAccountLoginResult(
      providerId: providerId, status: "signed_in", message: "Signed in", authUrl: nil,
      signedIn: true, clientIdConfigured: true)
  }

  func cancelAccountLogin() {
    state.withLock {
      $0.attempt = nil
      $0.device = nil
    }
  }

  func signOutAccount(providerId: String) throws {
    guard let provider = OAuthAccountProvider.normalize(providerId) else { return }
    try tokens.persistNative(nil, for: provider, environment: environment)
  }

  private func clear(_ id: UUID) {
    state.withLock {
      guard $0.attempt == id else { return }
      $0.attempt = nil
      $0.device = nil
    }
  }
}

extension OAuthAccountRuntime {
  /// OpenAI's desktop device flow returns a PKCE verifier to redeem an
  /// authorization code. xAI's RFC 8628 flow returns tokens on the poll itself.
  struct DeviceSignIn: Sendable {
    let provider: OAuthAccountProvider
    let verification: URL
    let userCode: String
    private let deviceCode: String
    private let clientID: String
    private let interval: UInt64
    private let lifetime: UInt64
    private let issuedAt: ContinuousClock.Instant
    private let send: AIProviderRuntime.RequestSender

    private var isCodex: Bool { provider == .openAIResponses }
    private var tokenURL: String {
      isCodex ? "https://auth.openai.com/oauth/token" : "https://auth.x.ai/oauth2/token"
    }

    static func start(
      _ provider: OAuthAccountProvider, environment: any ProviderEnvironmentManaging,
      send: @escaping AIProviderRuntime.RequestSender = Self.sendRequest
    ) async throws -> Self {
      let clientID = provider.resolveClientID(
        tokens: .init(accessToken: ""), environment: environment)
      let codex = provider == .openAIResponses
      let (reply, status) = try await request(
        codex
          ? "https://auth.openai.com/api/accounts/deviceauth/usercode"
          : "https://auth.x.ai/oauth2/device/code",
        fields: codex
          ? ["client_id": clientID]
          : [
            "client_id": clientID,
            "scope": "openid profile email offline_access grok-cli:access api:access",
            "referrer": "pensieve",
          ], json: codex, send: send)
      guard (200..<300).contains(status),
        let device = reply[codex ? "device_auth_id" : "device_code"] as? String, !device.isEmpty,
        let code = (reply["user_code"] ?? reply["usercode"]) as? String, !code.isEmpty,
        let verification = URL(
          string: codex
            ? "https://auth.openai.com/codex/device"
            : (reply["verification_uri_complete"] ?? reply["verification_uri"]) as? String ?? ""),
        verification.scheme == "https",
        let host = verification.host,
        codex ? host == "auth.openai.com" : (host == "x.ai" || host.hasSuffix(".x.ai"))
      else { throw AskAgentError.failure(msg: "Device sign-in could not start (HTTP \(status)).") }
      let interval = OAuthAccountTokens.int64Value(reply["interval"]) ?? 5
      let expires = OAuthAccountTokens.int64Value(reply["expires_in"]) ?? 900
      return Self(
        provider: provider, verification: verification, userCode: code, deviceCode: device,
        clientID: clientID, interval: UInt64(max(1, min(30, interval))),
        lifetime: UInt64(max(1, min(900, expires))), issuedAt: .now, send: send)
    }

    func redeem(timeout: UInt64, active: @Sendable () -> Bool) async throws -> OAuthAccountTokens {
      let deadline = issuedAt.advanced(by: .seconds(min(timeout, lifetime)))
      var delay = interval
      while ContinuousClock.now < deadline {
        try await Task.sleep(
          until: min(deadline, .now.advanced(by: .seconds(delay))), clock: .continuous)
        guard active() else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { break }
        let (reply, status) = try await Self.request(
          isCodex ? "https://auth.openai.com/api/accounts/deviceauth/token" : tokenURL,
          fields: isCodex
            ? ["device_auth_id": deviceCode, "user_code": userCode]
            : [
              "client_id": clientID, "device_code": deviceCode,
              "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ], json: isCodex, send: send)
        if (200..<300).contains(status) {
          if !isCodex { return try credentials(reply) }
          guard active(),
            let code = reply["authorization_code"] as? String,
            let verifier = reply["code_verifier"] as? String
          else {
            throw AskAgentError.failure(msg: "Codex returned an incomplete device authorization.")
          }
          let (tokens, exchange) = try await Self.request(
            tokenURL,
            fields: [
              "grant_type": "authorization_code", "code": code, "code_verifier": verifier,
              "client_id": clientID, "redirect_uri": "https://auth.openai.com/deviceauth/callback",
            ], json: false, send: send)
          guard (200..<300).contains(exchange) else {
            throw AskAgentError.failure(msg: "Codex token exchange failed (HTTP \(exchange)).")
          }
          return try credentials(tokens)
        }
        if isCodex, status == 403 || status == 404 { continue }
        switch reply["error"] as? String {
        case "authorization_pending": continue
        case "slow_down": delay += 5
        case "expired_token": throw AskAgentError.failure(msg: "Device code expired.")
        case "access_denied": throw AskAgentError.failure(msg: "Access denied.")
        default: throw AskAgentError.failure(msg: "Device authorization failed (HTTP \(status)).")
        }
      }
      throw AskAgentError.failure(msg: "Device authorization timed out.")
    }

    private func credentials(_ payload: [String: Any]) throws -> OAuthAccountTokens {
      guard let access = payload["access_token"] as? String, !access.isEmpty else {
        throw AskAgentError.failure(msg: "The provider did not return an access token.")
      }
      let lifetime = OAuthAccountTokens.int64Value(payload["expires_in"]) ?? 3600
      return OAuthAccountTokens(
        provider: provider.rawValue, accessToken: access,
        refreshToken: payload["refresh_token"] as? String, idToken: payload["id_token"] as? String,
        tokenType: payload["token_type"] as? String ?? "Bearer",
        expiresAtUnix: Int64(Date().timeIntervalSince1970) + max(1, min(lifetime, 604_800)),
        clientID: clientID, tokenURI: tokenURL)
    }

    private static func request(
      _ endpoint: String, fields: [String: String], json: Bool,
      send: AIProviderRuntime.RequestSender
    ) async throws -> ([String: Any], Int) {
      guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
      var request = URLRequest(url: url, timeoutInterval: 30)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      if json {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
      } else {
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
          fields.sorted(by: { $0.key < $1.key }).map {
            "\(OAuthAccountRuntime.urlFormEncode($0.key))=\(OAuthAccountRuntime.urlFormEncode($0.value))"
          }.joined(separator: "&").utf8)
      }
      let (data, response) = try await send(request)
      let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      return (payload ?? [:], response.statusCode)
    }

    private static func sendRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
      return (data, http)
    }
  }
}
