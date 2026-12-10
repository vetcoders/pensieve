import AVFoundation
import Foundation
import PensieveDictationAudio
import PensieveMLXContract
import XCTest

final class DictationAudioTests: XCTestCase {
  func testConvertsStereo48kToMonoFloat32AcrossBufferBoundaries() throws {
    let source = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4800))
    buffer.frameLength = 4800
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for index in 0..<4800 {
      channels[0][index] = 0.25
      channels[1][index] = 0.25
    }

    let converter = try DictationPCMConverter(source: source)
    let output = try converter.convert(buffer) + converter.convert(buffer) + converter.finish()
    XCTAssertEqual(output.count, 3_200)
    XCTAssertEqual(output[1600], 0.25, accuracy: 0.005)
  }

  func testConvertsAtTargetSampleRateWithoutDuplication() throws {
    let source = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 160))
    buffer.frameLength = 160
    let channel = try XCTUnwrap(buffer.floatChannelData)[0]
    let input = (0..<160).map { Float($0) / 160 }
    for (index, sample) in input.enumerated() { channel[index] = sample }

    let converter = try DictationPCMConverter(source: source)
    let output = try converter.convert(buffer) + converter.finish()
    XCTAssertEqual(output, input)
  }

  func testLanguageUsesExplicitLocalesOnTheWireAndWhisperCodesAtTheEngine() throws {
    for (language, locale, code) in [
      (MLXTranscriptionLanguage.polish, "pl-PL", "pl"), (.english, "en-US", "en"),
    ] {
      let request = MLXRequest(
        operation: .transcribe(pcm16kMono: [0.1], language: language, hotwords: ["Pensieve"]),
        model: "test/model")
      let encoded = try PropertyListEncoder().encode(request)
      let decoded = try PropertyListDecoder().decode(MLXRequest.self, from: encoded)
      guard case .transcribe(_, let tag, let terms) = decoded.operation else {
        return XCTFail("Expected transcribe")
      }
      XCTAssertEqual(tag.rawValue, locale)
      XCTAssertEqual(tag.whisperCode, code)
      XCTAssertEqual(terms, ["Pensieve"])
    }
    XCTAssertThrowsError(
      try JSONDecoder().decode(
        MLXOperation.self, from: Data(#"{"transcribe":{"pcm16kMono":[0],"hotwords":[]}}"#.utf8)))
  }

  @MainActor
  func testPartialDoesNotDuplicateTextAndCaptureTimingsAreAbsolute() async throws {
    let frames = AsyncStream<[Float]> { stream in
      stream.yield(Array(repeating: 0.1, count: DictationPipeline.previewSamples))
      stream.yield(
        Array(
          repeating: 0.2, count: DictationPipeline.windowSamples - DictationPipeline.previewSamples)
      )
      stream.yield(Array(repeating: 0.3, count: 8000))
      stream.finish()
    }
    var updates: [String] = []
    let result = try await DictationPipeline(
      client: StubMLX(), language: .polish, hotwords: ["Pensieve"]
    ).transcribe(frames) { update in
      switch update {
      case .partial(let result): updates.append("partial: " + result.text)
      case .committed(let result): updates.append("committed: " + result.text)
      }
    }
    XCTAssertEqual(updates, ["partial: próba", "committed: próba", "committed: próba"])
    XCTAssertEqual(result.text, "próba próba")
    XCTAssertEqual(result.words.map(\.start), [0.125, 24.125])
  }
}

private struct StubMLX: OnDeviceMLXSessionProtocol {
  func events(for request: MLXRequest) -> AsyncThrowingStream<MLXEvent, any Error> {
    AsyncThrowingStream { stream in
      guard case .transcribe(_, .polish, ["Pensieve"]) = request.operation else {
        stream.finish(throwing: MLXServiceError.invalidRequest)
        return
      }
      stream.yield(
        .transcription(
          text: " próba ", language: .polish,
          words: [
            MLXWord(text: "próba", start: 0.125, end: 0.25)
          ]))
      stream.finish()
    }
  }
}
