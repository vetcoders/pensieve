import PensieveMLXContract
import XCTest

@testable import Pensieve

@MainActor
final class ReadAloudTests: XCTestCase {
  func testChunksDropFencesAndURLsAndStayWithinTheByteBudget() {
    let fenced = "Before.\n```swift\nlet secret = 1\n```\nAfter https://example.com/path done."
    let cleaned = ReadAloudController.chunks(of: fenced)
    let joined = cleaned.joined(separator: " ")
    XCTAssertFalse(joined.contains("```"))
    XCTAssertFalse(joined.contains("https://"))
    XCTAssertFalse(joined.contains("secret"))
    XCTAssertTrue(joined.contains("Before."))
    XCTAssertTrue(joined.contains("After"))
    XCTAssertTrue(joined.contains("done."))

    let heavy = String(repeating: "ą", count: 700) + "."
    let packed = ReadAloudController.chunks(of: heavy + " " + heavy)
    XCTAssertEqual(packed.count, 2)
    XCTAssertTrue(packed.allSatisfy { $0.utf8.count <= ReadAloudController.chunkByteLimit })

    let huge = String(repeating: "ł", count: 2_000)
    let pieces = ReadAloudController.chunks(of: huge)
    XCTAssertGreaterThan(pieces.count, 1)
    XCTAssertTrue(pieces.allSatisfy { $0.utf8.count <= ReadAloudController.chunkByteLimit })
    XCTAssertEqual(pieces.joined(), huge)
    XCTAssertEqual(ReadAloudController.kokoroLanguage(.polish), "pl")
    XCTAssertEqual(ReadAloudController.kokoroLanguage(.english), "en")
    XCTAssertTrue(["pl", "en"].contains(ReadAloudController.kokoroLanguage(.auto)))
  }

  func testStreamsPCMBuffersInOrderForEachSentenceChunk() async {
    let session = TTSSession()
    let heard = SampleLog()
    let reader = ReadAloudController(
      session: session,
      audioSink: { samples, rate in
        XCTAssertEqual(rate, 24_000)
        heard.add(samples)
      }, model: "test/kokoro", defaultVoice: "af_heart")
    let sentence = String(repeating: "ą", count: 700) + "."
    reader.speak(sentence + " " + sentence, language: .english)
    await reader.finished()
    XCTAssertEqual(reader.phase, .idle)
    XCTAssertNil(reader.error)
    XCTAssertEqual(heard.snapshot(), [1, 2, 2, 3])
    let calls = session.calls()
    XCTAssertEqual(calls.count, 2)
    XCTAssertEqual(calls.map(\.voice), ["af_heart", "af_heart"])
    XCTAssertEqual(calls.map(\.language), ["en", "en"])
    XCTAssertTrue(calls.allSatisfy { $0.text.utf8.count <= ReadAloudController.chunkByteLimit })
  }

  func testStopCancelsPlaybackBeforeTheBufferFinishes() async {
    let reader = ReadAloudController(
      session: TTSSession(),
      audioSink: { _, _ in
        try await Task.sleep(for: .seconds(30))
      }, model: "test/kokoro")
    reader.speak("Hello there.", language: .polish)
    let clock = ContinuousClock.now
    while reader.phase == .idle, clock.duration(to: .now) < .seconds(2) {
      await Task.yield()
    }
    XCTAssertNotEqual(reader.phase, .idle)
    reader.stop()
    await reader.finished()
    XCTAssertEqual(reader.phase, .idle)
    XCTAssertNil(reader.error)
    XCTAssertLessThan(clock.duration(to: .now), .seconds(5))
  }
}

private final class TTSSession: OnDeviceMLXSessionProtocol, @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [(text: String, voice: String, language: String)] = []

  func calls() -> [(text: String, voice: String, language: String)] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  func events(for request: MLXRequest) -> AsyncThrowingStream<MLXEvent, any Error> {
    AsyncThrowingStream { stream in
      guard case .synthesize(let text, let voice, let language) = request.operation else {
        stream.finish(throwing: MLXServiceError.invalidRequest)
        return
      }
      self.lock.lock()
      let index = self.recorded.count
      self.recorded.append((text, voice, language))
      self.lock.unlock()
      let base = Float(index + 1)
      stream.yield(.pcm(samples: [base, base + 1], sampleRate: 24_000))
      stream.finish()
    }
  }
}

private final class SampleLog: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [Float] = []

  func add(_ next: [Float]) {
    lock.lock()
    samples.append(contentsOf: next)
    lock.unlock()
  }

  func snapshot() -> [Float] {
    lock.lock()
    defer { lock.unlock() }
    return samples
  }
}
