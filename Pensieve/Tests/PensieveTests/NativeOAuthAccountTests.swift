import Foundation
import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class NativeOAuthAccountTests: XCTestCase {
  func testCodexDeviceCodeExchangesTheReturnedPKCEVerifier() async throws {
    let calls = Mutex<[URLRequest]>([])
    let device = try await OAuthAccountRuntime.DeviceSignIn.start(
      .openAIResponses, environment: ProcessProviderEnvironment()
    ) { request in
      calls.withLock { $0.append(request) }
      let url = try XCTUnwrap(request.url)
      let reply: String
      switch url.path {
      case "/api/accounts/deviceauth/usercode":
        reply = #"{"user_code":"TEST-CODE","device_auth_id":"test-device","interval":"1"}"#
      case "/api/accounts/deviceauth/token":
        reply = #"{"authorization_code":"test-code","code_verifier":"test-secret"}"#
      case "/oauth/token":
        reply = #"{"access_token":"test-access","refresh_token":"test-refresh","expires_in":120}"#
      default:
        throw URLError(.unsupportedURL)
      }
      return (Data(reply.utf8), try Self.ok(url))
    }
    XCTAssertEqual(device.userCode, "TEST-CODE")
    XCTAssertEqual(device.verification.absoluteString, "https://auth.openai.com/codex/device")
    let result = try await device.redeem(timeout: 10, active: { true })
    XCTAssertEqual(result.accessToken, "test-access")
    let requests = calls.withLock { $0 }
    XCTAssertEqual(requests.count, 3)
    let request = try XCTUnwrap(requests.last)
    let form = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
    XCTAssertTrue(form.contains("code_verifier=test-secret"))
    XCTAssertTrue(form.contains("grant_type=authorization_code"))
  }

  func testGrokDeviceCodePollReturnsNativeOAuthTokens() async throws {
    let calls = Mutex<[URLRequest]>([])
    let device = try await OAuthAccountRuntime.DeviceSignIn.start(
      .xAIResponses, environment: ProcessProviderEnvironment()
    ) { request in
      calls.withLock { $0.append(request) }
      let url = try XCTUnwrap(request.url)
      let reply: String
      switch url.path {
      case "/oauth2/device/code":
        reply = """
          {"user_code":"TEST-CODE","device_code":"test-device",
          "verification_uri":"https://auth.x.ai/device","interval":1}
          """
      case "/oauth2/token":
        reply = #"{"access_token":"test-access","refresh_token":"test-refresh","expires_in":120}"#
      default:
        throw URLError(.unsupportedURL)
      }
      return (Data(reply.utf8), try Self.ok(url))
    }
    XCTAssertEqual(device.userCode, "TEST-CODE")
    XCTAssertEqual(device.verification.absoluteString, "https://auth.x.ai/device")
    let result = try await device.redeem(timeout: 10, active: { true })
    XCTAssertEqual(result.accessToken, "test-access")
    XCTAssertEqual(result.refreshToken, "test-refresh")
    let requests = calls.withLock { $0 }
    XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/oauth2/device/code", "/oauth2/token"])
    let poll = try XCTUnwrap(requests.last)
    let form = String(decoding: try XCTUnwrap(poll.httpBody), as: UTF8.self)
    XCTAssertTrue(form.contains("device_code=test-device"))
    XCTAssertTrue(
      form.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code"))
  }

  func testGrokCancellationRefusesToPollTheDeviceCode() async throws {
    let calls = Mutex(0)
    let device = try await OAuthAccountRuntime.DeviceSignIn.start(
      .xAIResponses, environment: ProcessProviderEnvironment()
    ) { request in
      calls.withLock { $0 += 1 }
      let url = try XCTUnwrap(request.url)
      XCTAssertEqual(url.path, "/oauth2/device/code")
      let reply = """
        {"user_code":"TEST-CODE","device_code":"test-device",
        "verification_uri":"https://auth.x.ai/device","interval":1}
        """
      return (Data(reply.utf8), try Self.ok(url))
    }
    do {
      _ = try await device.redeem(timeout: 10, active: { false })
      XCTFail("Cancelled device flow returned credentials")
    } catch is CancellationError {}
    XCTAssertEqual(calls.withLock { $0 }, 1)
  }

  private nonisolated static func ok(_ url: URL) throws -> HTTPURLResponse {
    try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
  }
}
