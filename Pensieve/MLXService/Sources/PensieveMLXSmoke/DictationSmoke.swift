import AVFoundation
import Foundation
import PensieveDictationAudio
import PensieveMLXContract

enum DictationSmoke {
  struct Measurement: Encodable {
    let source: String
    let language: MLXTranscriptionLanguage
    let audioSeconds: Double
    let firstPartialSeconds: Double?
    let elapsedSeconds: Double
    let wordsWithTimings: Int
    let text: String
  }

  static func run(_ args: [String]) async throws {
    guard args.count >= 4, let language = MLXTranscriptionLanguage(rawValue: args[0]),
      ["openai/whisper-tiny", DictationPipeline.defaultModel].contains(args[1])
    else {
      print(
        "usage: PensieveMLXSmoke --dictation auto|pl-PL|en-US owner/tiny-or-base output.json file…"
      )
      throw Smoke.Failure.usage
    }
    let pipeline = DictationPipeline(language: language, model: args[1], hotwords: [])
    var measurements: [Measurement] = []
    for path in args.dropFirst(3) {
      let source = URL(fileURLWithPath: path)
      let reader = try FileFrames(source: source)
      let clock = ContinuousClock()
      let start = clock.now
      let frames = AsyncThrowingStream<[Float], any Error>(unfolding: { try await reader.next() })
      var firstPartial: Double?
      let finished = try await pipeline.transcribe(frames) { update in
        if case .partial(let result) = update, !result.text.isEmpty, firstPartial == nil {
          let elapsed = seconds(start.duration(to: clock.now))
          firstPartial = elapsed
          print("\(source.lastPathComponent): first non-empty partial at \(elapsed)s")
        }
      }
      guard !finished.text.isEmpty else { throw Smoke.Failure.emptyResult }
      let measurement = Measurement(
        source: source.lastPathComponent, language: language, audioSeconds: reader.duration,
        firstPartialSeconds: firstPartial, elapsedSeconds: seconds(start.duration(to: clock.now)),
        wordsWithTimings: finished.words.count, text: finished.text)
      measurements.append(measurement)
      print(
        "\(measurement.source): audio=\(measurement.audioSeconds)s elapsed=\(measurement.elapsedSeconds)s firstPartial=\(firstPartial.map { String($0) } ?? "missing")s timedWords=\(measurement.wordsWithTimings)"
      )
      let data = try JSONEncoder().encode(measurements)
      try data.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
    }
  }

  static func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  }
}

private actor FileFrames {
  nonisolated let duration: Double
  private let file: AVAudioFile
  private let buffer: AVAudioPCMBuffer
  private let converter: DictationPCMConverter
  private let start = ContinuousClock.now
  private var flushed = false

  init(source: URL) throws {
    let file = try AVAudioFile(forReading: source)
    let format = file.processingFormat
    guard
      let buffer = AVAudioPCMBuffer(
        pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate / 4))
    else { throw DictationAudioError.unsupportedFormat }
    self.file = file
    self.buffer = buffer
    converter = try DictationPCMConverter(source: format)
    duration = Double(file.length) / format.sampleRate
  }

  func next() async throws -> [Float]? {
    guard !flushed else { return nil }
    if file.framePosition >= file.length {
      flushed = true
      return try converter.finish()
    }

    var samples: [Float] = []
    let pace = file.framePosition < AVAudioFramePosition(3 * file.processingFormat.sampleRate)
    repeat {
      let remaining = file.length - file.framePosition
      let frames = AVAudioFrameCount(min(remaining, AVAudioFramePosition(buffer.frameCapacity)))
      try file.read(into: buffer, frameCount: frames)
      guard buffer.frameLength > 0 else { throw DictationAudioError.conversion }
      samples.append(contentsOf: try converter.convert(buffer))
    } while !pace && samples.count < DictationPipeline.windowSamples
      && file.framePosition < file.length

    // Pace the first three seconds so first-partial latency includes the
    // initial capture budget. Feed complete windows for bulk file replay.
    if pace {
      let position = Double(file.framePosition) / file.processingFormat.sampleRate
      try await Task.sleep(until: start.advanced(by: .seconds(position)), clock: .continuous)
    }
    return samples
  }
}
