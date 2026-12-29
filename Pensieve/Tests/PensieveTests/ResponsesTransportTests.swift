import Foundation
import XCTest

@testable import Pensieve

final class ResponsesTransportTests: XCTestCase {
  func testMultilineSSEWithCRLFAndUTF8ParsesCleanly() throws {
    let payload = [
      ": keepalive",
      "event: response.created",
      #"data: {"type":"response.created","response":{"id":"resp_utf8"}}"#,
      "",
      "event: response.output_text.delta",
      #"data: {"type":"response.output_text.delta","#,
      #"data: "delta":"Żółć i 🚀"}"#,
      "",
      "event: response.completed",
      #"data: {"type":"response.completed","#,
      #"data: "response":{"id":"resp_utf8","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Żółć i 🚀"}]}]}}"#,
      "",
      "data: [DONE]",
      "",
    ].joined(separator: "\r\n")

    let parsed = try ResponsesTransport.parseBufferedResponse(
      data: Data(payload.utf8),
      contentType: "text/event-stream; charset=utf-8")
    XCTAssertEqual(parsed.text, "Żółć i 🚀")
    XCTAssertEqual(parsed.responseID, "resp_utf8")
    XCTAssertNil(parsed.refusal)
  }

  func testStrictExtractionIgnoresReasoningUntypedItemsAndRefusal() throws {
    let json: [String: Any] = [
      "id": "resp_strict",
      "status": "completed",
      "output": [
        [
          "type": "reasoning",
          "content": [["type": "reasoning_text", "text": "COT_MUST_NOT_LEAK"]],
        ],
        [
          // Untyped item must not be treated as a visible assistant message.
          "content": [["text": "UNTYPED_MUST_NOT_LEAK"]]
        ],
        [
          "type": "message",
          "content": [
            ["type": "refusal", "refusal": "REFUSAL_DETAIL"],
            ["text": "MISSING_PART_TYPE_MUST_NOT_LEAK"],
            ["type": "output_text", "text": "Clean text."],
          ],
        ],
      ],
    ]
    let parsed = try ResponsesTransport.parseResponsesJSONObject(json)
    XCTAssertEqual(parsed.text, "Clean text.")
    XCTAssertEqual(parsed.refusal, "REFUSAL_DETAIL")
    XCTAssertEqual(parsed.responseID, "resp_strict")
  }

  func testRefusalOnlyPayloadNeverReturnsRefusalAsVisibleText() throws {
    let json: [String: Any] = [
      "id": "resp_refusal",
      "status": "completed",
      "output": [
        [
          "type": "message",
          "content": [
            ["type": "refusal", "refusal": "Cannot comply."]
          ],
        ]
      ],
    ]
    let parsed = try ResponsesTransport.parseResponsesJSONObject(json)
    XCTAssertEqual(parsed.text, "")
    XCTAssertEqual(parsed.refusal, "Cannot comply.")
  }

  func testFailedAndIncompleteStatusesSurfaceRealServerDetails() {
    let failed: [String: Any] = [
      "status": "failed",
      "error": ["message": "Rate limit exceeded\nretry later"],
    ]
    XCTAssertThrowsError(try ResponsesTransport.parseResponsesJSONObject(failed)) { error in
      XCTAssertEqual(
        error as? ResponsesTransportError,
        .unfinishedResponse(status: "failed", detail: "Rate limit exceeded retry later"))
    }

    let incomplete: [String: Any] = [
      "status": "incomplete",
      "incomplete_details": ["reason": "content_filter"],
    ]
    XCTAssertThrowsError(try ResponsesTransport.parseResponsesJSONObject(incomplete)) { error in
      XCTAssertEqual(
        error as? ResponsesTransportError,
        .unfinishedResponse(status: "incomplete", detail: "content_filter"))
    }
  }

  func testStreamAccumulatorSupportsPlainJSONFallbackAndDoneMarker() throws {
    var jsonAcc = ResponsesStreamAccumulator()
    var streamed = ""
    try jsonAcc.consume(
      line:
        #"{"id":"resp_plain","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Plain JSON answer"}]}]}"#
    ) { streamed += $0 }
    try jsonAcc.finish { streamed += $0 }
    let turn = try jsonAcc.resolveCompletedTurn()
    XCTAssertEqual(turn.visibleText, "Plain JSON answer")
    XCTAssertEqual(streamed, "Plain JSON answer")

    var doneAcc = ResponsesStreamAccumulator()
    var doneStreamed = ""
    try doneAcc.consume(line: #"data: {"type":"response.output_text.delta","delta":"Part 1 "}"#) {
      doneStreamed += $0
    }
    try doneAcc.consume(line: #"data: {"type":"response.output_text.delta","delta":"Part 2"}"#) {
      doneStreamed += $0
    }
    try doneAcc.consume(line: "data: [DONE]") { doneStreamed += $0 }
    try doneAcc.finish { doneStreamed += $0 }
    let doneTurn = try doneAcc.resolveCompletedTurn()
    XCTAssertEqual(doneTurn.visibleText, "Part 1 Part 2")
    XCTAssertEqual(doneStreamed, "Part 1 Part 2")
  }

  func testBufferedSSEWithoutCompletionOrDoneMarkerIsRejected() {
    let payload = [
      "event: response.output_text.delta",
      #"data: {"type":"response.output_text.delta","delta":"partial fragment"}"#,
      "",
    ].joined(separator: "\n")

    XCTAssertThrowsError(
      try ResponsesTransport.parseBufferedResponse(
        data: Data(payload.utf8),
        contentType: "text/event-stream")
    ) { error in
      XCTAssertEqual(error as? ResponsesTransportError, .closedBeforeCompletion)
    }
  }

  func testReplayableItemsDropsBareReasoningAndStripsServerIDs() {
    let output: [[String: Any]] = [
      ["type": "reasoning", "id": "rs_bare", "summary": [["type": "summary_text", "text": "x"]]],
      ["type": "reasoning", "id": "rs_enc", "summary": [], "encrypted_content": "cipher-1"],
      [
        "type": "function_call", "id": "fc_1", "status": "completed", "call_id": "call_1",
        "name": "document_read", "arguments": #"{"offset":0,"limit":100}"#,
      ],
      [
        "type": "message", "id": "msg_1", "status": "completed", "role": "assistant",
        "content": [
          ["type": "refusal", "refusal": "skip"],
          ["type": "output_text", "text": "Checking now."],
        ],
      ],
      ["type": "web_search_call", "id": "ws_1"],
    ]

    let replay = ResponsesTransport.replayableItems(from: output)
    XCTAssertEqual(replay.count, 3)
    XCTAssertEqual(replay[0]["type"] as? String, "reasoning")
    XCTAssertEqual(replay[0]["encrypted_content"] as? String, "cipher-1")
    XCTAssertNil(replay[0]["id"])

    XCTAssertEqual(replay[1]["type"] as? String, "function_call")
    XCTAssertEqual(replay[1]["call_id"] as? String, "call_1")
    XCTAssertNil(replay[1]["id"])
    XCTAssertNil(replay[1]["status"])

    XCTAssertEqual(replay[2]["role"] as? String, "assistant")
    let content = replay[2]["content"] as? [[String: Any]]
    XCTAssertEqual(content?.count, 1)
    XCTAssertEqual(content?.first?["text"] as? String, "Checking now.")
  }
}
