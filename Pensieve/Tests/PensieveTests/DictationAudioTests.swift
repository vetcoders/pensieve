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
    let cases: [(MLXTranscriptionLanguage, String, String?)] = [
      (.polish, "pl-PL", "pl"), (.english, "en-US", "en"), (.auto, "auto", nil),
    ]
    for (language, locale, code) in cases {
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
      XCTAssertEqual(tag.tag(detected: code), language == .auto ? .auto : language)
      XCTAssertEqual(terms, ["Pensieve"])
    }
    XCTAssertEqual(MLXTranscriptionLanguage.auto.tag(detected: "pl"), .polish)
    XCTAssertEqual(MLXTranscriptionLanguage.auto.tag(detected: "Polish"), .polish)
    XCTAssertEqual(MLXTranscriptionLanguage.auto.tag(detected: "en"), .english)
    XCTAssertEqual(MLXTranscriptionLanguage.auto.tag(detected: "de"), .auto)
    XCTAssertEqual(MLXTranscriptionLanguage.polish.tag(detected: "en"), .polish)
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

  func testAutoAcceptsDetectedPolishEnglishAndUnresolvedTags() async throws {
    for tag in [MLXTranscriptionLanguage.auto, .polish, .english] {
      let session = GateSession(ranges: .success([]), tag: tag)
      let frames = AsyncStream<[Float]> { stream in
        stream.yield(Array(repeating: 0.2, count: 4_000))
        stream.finish()
      }
      let result = try await DictationPipeline(
        client: session, language: .auto, hotwords: [], vadModel: nil
      ).transcribe(frames) { _ in }
      XCTAssertEqual(result.text, "próba")
    }
  }

  func testExplicitLanguageRejectsADifferentTag() async {
    let session = GateSession(ranges: .success([]), tag: .english)
    let frames = AsyncStream<[Float]> { stream in
      stream.yield(Array(repeating: 0.2, count: 4_000))
      stream.finish()
    }
    do {
      _ = try await DictationPipeline(
        client: session, language: .polish, hotwords: ["Pensieve"]
      ).transcribe(frames) { _ in }
      XCTFail("Expected a language mismatch to fail")
    } catch MLXServiceError.invalidRequest {
    } catch {
      XCTFail("Unexpected error \(error)")
    }
  }

  func testVADSkipsWhisperWhenTheWindowIsSilent() async throws {
    let session = GateSession(ranges: .success([]), tag: .polish)
    let frames = AsyncStream<[Float]> { stream in
      stream.yield(Array(repeating: 0.2, count: 8_000))
      stream.finish()
    }
    let result = try await DictationPipeline(
      client: session, language: .polish, hotwords: [], vadModel: "test/silero"
    ).transcribe(frames) { _ in }
    XCTAssertEqual(result.text, "")
    XCTAssertEqual(session.snapshot(), [.detect(8_000)])
  }

  func testVADFallsOpenWhenTheModelIsUnavailable() async throws {
    let session = GateSession(ranges: .failure(.modelUnavailable), tag: .polish)
    let frames = AsyncStream<[Float]> { stream in
      stream.yield(Array(repeating: 0.2, count: 8_000))
      stream.finish()
    }
    let result = try await DictationPipeline(
      client: session, language: .polish, hotwords: [], vadModel: "test/silero"
    ).transcribe(frames) { _ in }
    XCTAssertEqual(result.text, "próba")
    XCTAssertEqual(session.snapshot(), [.detect(8_000), .transcribe(8_000, .polish)])
  }

  func testVADConcatenatesPaddedSpeechBeforeWhisper() async throws {
    let session = GateSession(ranges: .success([0.50..<0.60]), tag: .polish)
    let frames = AsyncStream<[Float]> { stream in
      stream.yield(Array(repeating: 0.2, count: 16_000))
      stream.finish()
    }
    let result = try await DictationPipeline(
      client: session, language: .polish, hotwords: [], vadModel: "test/silero"
    ).transcribe(frames) { _ in }
    XCTAssertEqual(result.text, "próba")
    XCTAssertEqual(session.snapshot(), [.detect(16_000), .transcribe(6_400, .polish)])
  }
}

private final class GateSession: OnDeviceMLXSessionProtocol, @unchecked Sendable {
  enum Step: Equatable {
    case detect(Int)
    case transcribe(Int, MLXTranscriptionLanguage)
  }

  private let lock = NSLock()
  private var steps: [Step] = []
  private let ranges: Result<[Range<Double>], MLXServiceError>
  private let tag: MLXTranscriptionLanguage

  init(ranges: Result<[Range<Double>], MLXServiceError>, tag: MLXTranscriptionLanguage) {
    self.ranges = ranges
    self.tag = tag
  }

  func snapshot() -> [Step] {
    lock.lock()
    defer { lock.unlock() }
    return steps
  }

  func events(for request: MLXRequest) -> AsyncThrowingStream<MLXEvent, any Error> {
    let operation = request.operation
    return AsyncThrowingStream { stream in
      switch operation {
      case .detectSpeech(let pcm):
        self.record(.detect(pcm.count))
        switch self.ranges {
        case .success(let ranges):
          stream.yield(.speechRanges(ranges))
          stream.finish()
        case .failure(let error):
          stream.finish(throwing: error)
        }
      case .transcribe(let pcm, let language, _):
        self.record(.transcribe(pcm.count, language))
        stream.yield(
          .transcription(
            text: " próba ", language: self.tag,
            words: [MLXWord(text: "próba", start: 0.1, end: 0.2)]))
        stream.finish()
      default:
        stream.finish(throwing: MLXServiceError.invalidRequest)
      }
    }
  }

  private func record(_ step: Step) {
    lock.lock()
    steps.append(step)
    lock.unlock()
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
