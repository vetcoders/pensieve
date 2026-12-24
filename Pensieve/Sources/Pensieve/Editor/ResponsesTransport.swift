import Foundation

/// Typed failures produced by the canonical `/v1/responses` transport.
enum ResponsesTransportError: LocalizedError, Equatable, Sendable {
  case invalidEndpoint(String)
  case httpStatus(code: Int, message: String)
  case unfinishedResponse(status: String, detail: String?)
  case streamFailed(String)
  case refused(String)
  case emptyOutput
  case closedBeforeCompletion
  case invalidUTF8
  case invalidPayload(String)

  var errorDescription: String? {
    switch self {
    case .invalidEndpoint(let message):
      return message
    case .httpStatus(let code, let message):
      return "HTTP \(code): \(message)"
    case .unfinishedResponse(let status, let detail):
      if let detail, !detail.isEmpty {
        return "provider response is \(status): \(detail)"
      }
      return "provider response is \(status)"
    case .streamFailed(let message):
      return message
    case .refused(let message):
      return "provider refused the request: \(message)"
    case .emptyOutput:
      return "response did not contain output text"
    case .closedBeforeCompletion:
      return "The provider closed the response before completion."
    case .invalidUTF8:
      return "completion response was not valid UTF-8"
    case .invalidPayload(let message):
      return message
    }
  }
}

/// Sendable parsed result for buffered `/v1/responses` calls (autocomplete, rewrite, OAuth).
struct ResponsesTextResult: Equatable, Sendable {
  let text: String
  let responseID: String?
  let status: String?
  let refusal: String?
}

/// Single canonical wire owner for OpenAI Responses API (`/v1/responses`) across
/// Ask, Autocomplete, Rewrite, Codex OAuth, and xAI Grok OAuth.
enum ResponsesTransport {
  typealias LineStream = AsyncThrowingStream<String, any Error>

  /// Maximum error body read on a non-2xx streaming response (prevents unbounded reads on HTML proxies).
  static let maxErrorBodyBytes = 65_536

  /// Builds a POST request for an API-key `/v1/responses` endpoint.
  /// Keeps `Authorization: Bearer` and `x-api-key` for gateway compatibility (Libraxis, OpenAI, OpenRouter).
  static func makeAPIKeyRequest(
    endpoint: URL,
    apiKey: String?,
    stream: Bool,
    timeoutInterval: TimeInterval
  ) -> URLRequest {
    var request = URLRequest(url: endpoint, timeoutInterval: timeoutInterval)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(
      stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
    if let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmedKey.isEmpty
    {
      request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
      request.setValue(trimmedKey, forHTTPHeaderField: "x-api-key")
    }
    return request
  }

  /// Encodes a `/v1/responses` request body.
  /// When `includeEncryptedReasoning` is true (required for `store: false` tool-call replay),
  /// attaches `include: ["reasoning.encrypted_content"]`.
  static func makeBody(
    model: String,
    instructions: String,
    input: [[String: Any]],
    stream: Bool,
    store: Bool? = nil,
    previousResponseID: String? = nil,
    tools: [[String: Any]]? = nil,
    toolChoice: String? = nil,
    parallelToolCalls: Bool? = nil,
    includeEncryptedReasoning: Bool = false
  ) throws -> Data {
    var body: [String: Any] = [
      "model": model,
      "instructions": instructions,
      "input": input,
      "stream": stream,
    ]
    if let store {
      body["store"] = store
    }
    if let previousResponseID, !previousResponseID.isEmpty {
      body["previous_response_id"] = previousResponseID
    }
    if let tools {
      body["tools"] = tools
    }
    if let toolChoice {
      body["tool_choice"] = toolChoice
    }
    if let parallelToolCalls {
      body["parallel_tool_calls"] = parallelToolCalls
    }
    if includeEncryptedReasoning {
      body["include"] = ["reasoning.encrypted_content"]
    }
    return try JSONSerialization.data(withJSONObject: body)
  }

  /// Filters and sanitizes `response.output` items for stateless (`store: false`) tool-call replay.
  ///
  /// Rules:
  /// - `function_call`: kept with `type`, `call_id`, `name`, `arguments` (strips server-only `id`/`status`).
  /// - `reasoning`: kept ONLY when `encrypted_content` is non-empty, stripping server-only `id` (`rs_...`)
  ///   and `status`. Bare reasoning items without `encrypted_content` are dropped to avoid HTTP 400.
  /// - `message`: kept ONLY when it carries at least one `output_text` content part, stripping `id`/`status`
  ///   and excluding refusals or reasoning parts.
  /// - Any other item types are omitted from replay.
  static func replayableItems(from output: [[String: Any]]) -> [[String: Any]] {
    var replay: [[String: Any]] = []
    for item in output {
      guard let type = item["type"] as? String else { continue }
      switch type {
      case "function_call":
        guard let callID = item["call_id"] as? String, !callID.isEmpty,
          let name = item["name"] as? String, !name.isEmpty,
          let arguments = item["arguments"] as? String
        else { continue }
        replay.append([
          "type": "function_call",
          "call_id": callID,
          "name": name,
          "arguments": arguments,
        ])
      case "reasoning":
        guard
          let encrypted = item["encrypted_content"] as? String,
          !encrypted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { continue }
        let summary = item["summary"] as? [[String: Any]] ?? []
        replay.append([
          "type": "reasoning",
          "summary": summary,
          "encrypted_content": encrypted,
        ])
      case "message":
        guard let content = item["content"] as? [[String: Any]] else { continue }
        let visibleParts: [[String: Any]] = content.compactMap { part in
          guard (part["type"] as? String) == "output_text",
            let text = part["text"] as? String, !text.isEmpty
          else { return nil }
          return ["type": "output_text", "text": text]
        }
        guard !visibleParts.isEmpty else { continue }
        let role = (item["role"] as? String) ?? "assistant"
        replay.append([
          "role": role,
          "content": visibleParts,
        ])
      default:
        continue
      }
    }
    return replay
  }

  /// Extracts visible assistant text ONLY from items with `type == "message"` and content parts
  /// with `type == "output_text"`. Never concatenates `reasoning`, `reasoning_text`, `summary_text`,
  /// or `refusal` into answer text. Falls back to top-level `output_text` only when structured
  /// message `output_text` is empty.
  static func extractOutputText(from responseObject: [String: Any]) -> (
    text: String, refusal: String?
  ) {
    var visibleParts: [String] = []
    var refusalParts: [String] = []

    if let output = responseObject["output"] as? [[String: Any]] {
      for item in output {
        guard (item["type"] as? String) == "message" else { continue }
        guard let content = item["content"] as? [[String: Any]] else { continue }
        for part in content {
          guard let partType = part["type"] as? String else { continue }
          if partType == "output_text", let text = part["text"] as? String {
            visibleParts.append(text)
          } else if partType == "refusal" {
            let refusalText =
              (part["refusal"] as? String) ?? (part["text"] as? String) ?? ""
            let trimmed = refusalText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
              refusalParts.append(trimmed)
            }
          }
        }
      }
    }

    let refusal = refusalParts.isEmpty ? nil : singleLine(refusalParts.joined(separator: " "))
    let structuredText = visibleParts.joined()
    if !structuredText.isEmpty {
      return (structuredText, refusal)
    }

    if let outputText = responseObject["output_text"] as? String, !outputText.isEmpty {
      return (outputText, refusal)
    }

    return ("", refusal)
  }

  /// Validates `response["status"]`. Anything non-empty other than `"completed"` fails with the
  /// server's error message or `incomplete_details.reason` when available.
  static func checkResponseStatus(_ responseObject: [String: Any]) throws {
    guard
      let rawStatus = responseObject["status"] as? String
    else { return }
    let status = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !status.isEmpty, status != "completed" else { return }
    let detail = extractEventErrorMessage(from: responseObject)
    throw ResponsesTransportError.unfinishedResponse(status: status, detail: detail)
  }

  /// Parses a single `/v1/responses` JSON object into `ResponsesTextResult`.
  static func parseResponsesJSONObject(_ json: [String: Any]) throws -> ResponsesTextResult {
    if json["output"] == nil, json["output_text"] == nil, json["status"] == nil,
      let errorDetail = extractEventErrorMessage(from: json)
    {
      throw ResponsesTransportError.streamFailed(errorDetail)
    }
    try checkResponseStatus(json)
    let extracted = extractOutputText(from: json)
    let rawID = (json["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let responseID = (rawID?.isEmpty == false) ? rawID : nil
    let status = (json["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return ResponsesTextResult(
      text: extracted.text,
      responseID: responseID,
      status: status?.isEmpty == false ? status : nil,
      refusal: extracted.refusal)
  }

  /// Parses a buffered HTTP response body that may be either SSE (`text/event-stream`)
  /// or plain JSON (`application/json`), preserving `responseID` and filtering out CoT/refusal.
  static func parseBufferedResponse(
    data: Data,
    contentType: String? = nil
  ) throws -> ResponsesTextResult {
    let lowerContentType = contentType?.lowercased() ?? ""
    let expectsJSON = lowerContentType.contains("application/json")
    if expectsJSON
      || (!lowerContentType.contains("text/event-stream")
        && looksLikeJSONObject(data)),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      return try parseResponsesJSONObject(json)
    }

    guard let raw = String(data: data, encoding: .utf8) else {
      throw ResponsesTransportError.invalidUTF8
    }

    var accumulator = ResponsesStreamAccumulator()
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
      try accumulator.consume(line: String(line)) { _ in }
    }
    try accumulator.finish { _ in }

    if let completed = accumulator.completedResponse {
      try checkResponseStatus(completed)
      let extracted = extractOutputText(from: completed)
      let text: String
      if !extracted.text.isEmpty {
        text = extracted.text
      } else if let doneText = accumulator.doneText, !doneText.isEmpty {
        text = doneText
      } else {
        text = accumulator.accumulatedDeltas
      }
      let rawID =
        (completed["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let id = (rawID?.isEmpty == false) ? rawID : accumulator.responseID
      return ResponsesTextResult(
        text: text,
        responseID: id,
        status: completed["status"] as? String,
        refusal: extracted.refusal)
    }

    // Buffered SSE must finish the same way interactive Ask does: a completed
    // response object, or an accepted `[DONE]` marker. Partial deltas at EOF
    // are an unfinished stream, not a successful autocomplete result.
    guard accumulator.sawDoneMarker else {
      throw ResponsesTransportError.closedBeforeCompletion
    }
    if let doneText = accumulator.doneText, !doneText.isEmpty {
      return ResponsesTextResult(
        text: doneText, responseID: accumulator.responseID, status: nil, refusal: nil)
    }
    if !accumulator.accumulatedDeltas.isEmpty {
      return ResponsesTextResult(
        text: accumulator.accumulatedDeltas, responseID: accumulator.responseID, status: nil,
        refusal: nil)
    }
    return ResponsesTextResult(
      text: "", responseID: accumulator.responseID, status: nil, refusal: nil)
  }

  /// Performs a live streaming HTTP request and reads the bounded error body when non-2xx.
  static func sendLines(_ request: URLRequest) async throws -> LineStream {
    let (bytes, response) = try await URLSession.shared.bytes(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    guard (200..<300).contains(http.statusCode) else {
      var errorData = Data()
      errorData.reserveCapacity(1024)
      for try await byte in bytes {
        errorData.append(byte)
        if errorData.count >= maxErrorBodyBytes { break }
      }
      let detail = providerErrorMessage(from: errorData)
      throw ResponsesTransportError.httpStatus(code: http.statusCode, message: detail)
    }
    return LineStream { continuation in
      let producer = Task {
        do {
          for try await line in bytes.lines {
            continuation.yield(line)
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in producer.cancel() }
    }
  }

  /// Extracts a clean, single-line provider error message from an HTTP response body.
  static func providerErrorMessage(from data: Data) -> String {
    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let message = extractEventErrorMessage(from: json)
    {
      return message
    }
    if let body = String(data: data, encoding: .utf8) {
      let collapsed = singleLine(body).trimmingCharacters(in: .whitespacesAndNewlines)
      if !collapsed.isEmpty {
        return String(collapsed.prefix(320))
      }
    }
    return "provider rejected the request"
  }

  /// Extracts an error or incomplete detail message from an SSE event or Responses JSON object.
  static func extractEventErrorMessage(from object: [String: Any]) -> String? {
    if let response = object["response"] as? [String: Any] {
      if let nested = extractDirectErrorDetail(from: response) {
        return nested
      }
    }
    return extractDirectErrorDetail(from: object)
  }

  /// Identifies OpenAI/Responses invalid `previous_response_id` errors for one-shot continuation reset.
  static func isInvalidContinuationError(_ data: Data) -> Bool {
    guard
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let error = json["error"] as? [String: Any]
    else { return false }
    let fields = [
      error["param"] as? String,
      error["code"] as? String,
      error["message"] as? String,
    ].compactMap { $0?.lowercased() }
    return fields.contains { value in
      value.contains("previous_response") || value.contains("response id")
    }
  }

  static func singleLine(_ value: String) -> String {
    value.split(whereSeparator: \Character.isNewline).joined(separator: " ")
  }

  private static func extractDirectErrorDetail(from object: [String: Any]) -> String? {
    if let error = object["error"] as? [String: Any] {
      if let message = nonEmptySingleLine(error["message"] as? String) {
        return message
      }
      if let code = nonEmptySingleLine(error["code"] as? String) {
        return code
      }
    } else if let errorString = nonEmptySingleLine(object["error"] as? String) {
      return errorString
    }

    if let incomplete = object["incomplete_details"] as? [String: Any] {
      if let reason = nonEmptySingleLine(incomplete["reason"] as? String) {
        return reason
      }
    }

    if let detail = nonEmptySingleLine(object["detail"] as? String) {
      return detail
    }
    if let message = nonEmptySingleLine(object["message"] as? String) {
      return message
    }
    return nil
  }

  private static func nonEmptySingleLine(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let collapsed = singleLine(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    return collapsed.isEmpty ? nil : collapsed
  }

  private static func looksLikeJSONObject(_ data: Data) -> Bool {
    for byte in data {
      switch byte {
      case 0x20, 0x09, 0x0A, 0x0D:  // space, tab, LF, CR
        continue
      case 0x7B:  // '{'
        return true
      default:
        return false
      }
    }
    return false
  }
}

/// Stateful, line-oriented parser for `/v1/responses` streams supporting:
/// - Standard SSE (`event:`, multi-line `data:`, blank-line separators, comments, `data: [DONE]`)
/// - Compact single-line-per-JSON SSE streams without blank lines
/// - Plain JSON response fallback when a server replies with `application/json`
/// - Strict visible-text filtering (`response.output_text.delta` / `message` + `output_text` only)
struct ResponsesStreamAccumulator {
  private var currentEventName: String?
  private var dataLines: [String] = []
  private var rawNonSSELines: [String] = []
  private var sawSSEFraming = false

  private(set) var sawDoneMarker = false
  private(set) var responseID: String?
  private(set) var accumulatedDeltas = ""
  private(set) var doneText: String?
  private(set) var completedResponse: [String: Any]?

  mutating func consume(
    line rawLine: String,
    onTextDelta: (String) -> Void
  ) throws {
    let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine

    if line.isEmpty {
      try flushDataLines(onTextDelta: onTextDelta)
      currentEventName = nil
      return
    }

    if line.hasPrefix(":") {
      sawSSEFraming = true
      return
    }

    if line.hasPrefix("event:") {
      sawSSEFraming = true
      if !dataLines.isEmpty {
        try flushDataLines(onTextDelta: onTextDelta)
      }
      let name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
      currentEventName = name.isEmpty ? nil : name
      return
    }

    if line.hasPrefix("id:") || line.hasPrefix("retry:") {
      sawSSEFraming = true
      return
    }

    if line.hasPrefix("data:") {
      sawSSEFraming = true
      var payload = line.dropFirst(5)
      if payload.first == " " {
        payload = payload.dropFirst()
      }
      dataLines.append(String(payload))

      let joined = dataLines.joined(separator: "\n")
      let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed == "[DONE]" {
        sawDoneMarker = true
        dataLines.removeAll(keepingCapacity: true)
        currentEventName = nil
        return
      }
      if let data = joined.data(using: .utf8),
        let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      {
        let eventName = currentEventName
        dataLines.removeAll(keepingCapacity: true)
        currentEventName = nil
        try handleEvent(event, eventName: eventName, onTextDelta: onTextDelta)
      }
      return
    }

    if !sawSSEFraming {
      rawNonSSELines.append(line)
    }
  }

  mutating func finish(onTextDelta: (String) -> Void) throws {
    if !dataLines.isEmpty {
      try flushDataLines(onTextDelta: onTextDelta)
      currentEventName = nil
    }

    if !sawSSEFraming, completedResponse == nil, !rawNonSSELines.isEmpty {
      let joined = rawNonSSELines.joined(separator: "\n")
      if let data = joined.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      {
        if json["output"] == nil, json["output_text"] == nil, json["status"] == nil,
          let detail = ResponsesTransport.extractEventErrorMessage(from: json)
        {
          throw ResponsesTransportError.streamFailed(detail)
        }
        try ResponsesTransport.checkResponseStatus(json)
        completedResponse = json
        if let rawID = (json["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawID.isEmpty
        {
          responseID = rawID
        }
        let output = json["output"] as? [[String: Any]] ?? []
        let hasToolCalls = output.contains { ($0["type"] as? String) == "function_call" }
        if !hasToolCalls {
          let extracted = ResponsesTransport.extractOutputText(from: json)
          if !extracted.text.isEmpty {
            accumulatedDeltas += extracted.text
            onTextDelta(extracted.text)
          }
        }
      }
    }
  }

  /// Resolves the final turn payload for interactive Ask (with tool calls + CoT-safe text + delta fallback).
  func resolveCompletedTurn() throws -> (
    response: [String: Any], visibleText: String, refusal: String?
  ) {
    if let completed = completedResponse {
      try ResponsesTransport.checkResponseStatus(completed)
      let extracted = ResponsesTransport.extractOutputText(from: completed)
      let visibleText: String
      if !extracted.text.isEmpty {
        visibleText = extracted.text
      } else if let doneText, !doneText.isEmpty {
        visibleText = doneText
      } else {
        visibleText = accumulatedDeltas
      }
      return (completed, visibleText, extracted.refusal)
    }

    if sawDoneMarker {
      let visibleText: String
      if let doneText, !doneText.isEmpty {
        visibleText = doneText
      } else {
        visibleText = accumulatedDeltas
      }
      if !visibleText.isEmpty {
        var synthetic: [String: Any] = ["status": "completed", "output": [] as [[String: Any]]]
        if let responseID {
          synthetic["id"] = responseID
        }
        return (synthetic, visibleText, nil)
      }
    }

    throw ResponsesTransportError.closedBeforeCompletion
  }

  private mutating func flushDataLines(onTextDelta: (String) -> Void) throws {
    guard !dataLines.isEmpty else { return }
    let joined = dataLines.joined(separator: "\n")
    dataLines.removeAll(keepingCapacity: true)
    let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if trimmed == "[DONE]" {
      sawDoneMarker = true
      return
    }
    guard let data = joined.data(using: .utf8),
      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return }
    try handleEvent(event, eventName: currentEventName, onTextDelta: onTextDelta)
  }

  private mutating func handleEvent(
    _ event: [String: Any],
    eventName: String?,
    onTextDelta: (String) -> Void
  ) throws {
    let type = (event["type"] as? String) ?? eventName ?? ""
    switch type {
    case "response.created", "response.in_progress":
      if let response = event["response"] as? [String: Any],
        let id = (response["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
        !id.isEmpty
      {
        responseID = id
      }
    case "response.output_text.delta":
      if let delta = event["delta"] as? String, !delta.isEmpty {
        accumulatedDeltas += delta
        onTextDelta(delta)
      }
    case "response.output_text.done":
      if let text = event["text"] as? String, !text.isEmpty {
        doneText = text
      }
    case "response.completed":
      if let response = event["response"] as? [String: Any] {
        try ResponsesTransport.checkResponseStatus(response)
        completedResponse = response
        if let id = (response["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !id.isEmpty
        {
          responseID = id
        }
      }
    case "response.failed":
      let detail = ResponsesTransport.extractEventErrorMessage(from: event)
      throw ResponsesTransportError.unfinishedResponse(status: "failed", detail: detail)
    case "response.incomplete":
      let detail = ResponsesTransport.extractEventErrorMessage(from: event)
      throw ResponsesTransportError.unfinishedResponse(status: "incomplete", detail: detail)
    case "error", "response.error":
      let detail =
        ResponsesTransport.extractEventErrorMessage(from: event) ?? "upstream stream failed"
      throw ResponsesTransportError.streamFailed(detail)
    default:
      // Deliberately ignore reasoning/summary/refusal deltas and informational events.
      break
    }
  }
}
