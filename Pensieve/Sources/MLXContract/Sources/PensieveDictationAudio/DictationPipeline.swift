import Foundation
import PensieveMLXContract

public struct DictationTranscript: Sendable, Equatable {
  public let text: String
  public let words: [MLXWord]
}

public enum DictationUpdate: Sendable {
  case partial(DictationTranscript)
  case committed(DictationTranscript)
}

/// Bounded PCM windows share the service's normal audio-priority scheduler.
/// Partial output replaces only the current draft. Only sealed windows can
/// contribute to the terminal transcript, and repeated text stays distinct.
public struct DictationPipeline: Sendable {
  public static let defaultModel = "openai/whisper-base"
  public static let defaultVADModel = "mlx-community/silero-vad"
  public static let windowSamples = 24 * DictationPCMConverter.sampleRate
  public static let previewSamples = 2 * DictationPCMConverter.sampleRate
  /// Padding kept around each detected speech span before it reaches Whisper.
  public static let speechPaddingSeconds = 0.150

  private let client: any OnDeviceMLXSessionProtocol
  private let language: MLXTranscriptionLanguage
  private let model: String
  private let hotwords: [String]
  private let vadModel: String?

  public init(
    client: any OnDeviceMLXSessionProtocol = PensieveMLXClient(),
    language: MLXTranscriptionLanguage, model: String = Self.defaultModel, hotwords: [String],
    vadModel: String? = nil
  ) {
    self.client = client
    self.language = language
    self.model = model
    self.hotwords = hotwords
    self.vadModel = vadModel.flatMap { $0.isEmpty ? nil : $0 }
  }

  public func transcribe<Frames: AsyncSequence>(
    _ frames: Frames, isolation: isolated (any Actor)? = #isolation,
    update: (DictationUpdate) -> Void
  ) async throws -> DictationTranscript where Frames.Element == [Float] {
    var pcm: [Float] = []
    var sampleOffset = 0
    var nextPreview = Self.previewSamples
    var previewAfter = ContinuousClock.now
    var lastPreview: (count: Int, transcript: DictationTranscript)?
    var committedText: [String] = []
    var committedWords: [MLXWord] = []

    for try await frame in frames {
      try Task.checkCancellation()
      var offset = 0
      while offset < frame.count {
        let count = min(Self.windowSamples - pcm.count, frame.count - offset)
        pcm.append(contentsOf: frame[offset..<(offset + count)])
        offset += count
        if pcm.count == Self.windowSamples {
          let result = try await decode(pcm, sampleOffset: sampleOffset)
          if !result.text.isEmpty { committedText.append(result.text) }
          committedWords.append(contentsOf: result.words)
          update(.committed(result))
          sampleOffset += pcm.count
          pcm.removeAll(keepingCapacity: true)
          nextPreview = Self.previewSamples
          lastPreview = nil
        } else if pcm.count >= nextPreview, ContinuousClock.now >= previewAfter {
          let result = try await decode(pcm, sampleOffset: sampleOffset)
          lastPreview = (pcm.count, result)
          nextPreview = pcm.count + Self.previewSamples
          // Let queued capture frames catch up after a slow model load or
          // decode, without spending inference time on obsolete drafts.
          previewAfter = ContinuousClock.now.advanced(by: .seconds(1))
          update(.partial(result))
        }
      }
    }

    try Task.checkCancellation()
    if !pcm.isEmpty {
      let result: DictationTranscript
      if let lastPreview, lastPreview.count == pcm.count {
        result = lastPreview.transcript
      } else {
        result = try await decode(pcm, sampleOffset: sampleOffset)
      }
      if !result.text.isEmpty { committedText.append(result.text) }
      committedWords.append(contentsOf: result.words)
      update(.committed(result))
    }
    try Task.checkCancellation()
    return DictationTranscript(text: committedText.joined(separator: " "), words: committedWords)
  }

  private func decode(_ pcm: [Float], sampleOffset: Int) async throws -> DictationTranscript {
    // Exact digital silence has no acoustic content and need not warm Whisper.
    guard pcm.contains(where: { $0 != 0 }) else {
      return DictationTranscript(text: "", words: [])
    }
    return try await withThrowingTaskGroup(of: DictationTranscript.self) { tasks in
      tasks.addTask {
        guard let window = try await self.speechWindow(pcm) else {
          return DictationTranscript(text: "", words: [])
        }
        let request = MLXRequest(
          operation: .transcribe(
            pcm16kMono: window, language: self.language, hotwords: self.hotwords),
          model: self.model)
        let timeOffset = Double(sampleOffset) / Double(DictationPCMConverter.sampleRate)
        var transcript: DictationTranscript?
        for try await event in self.client.events(for: request) {
          if case .transcription(let text, let tag, let words) = event {
            guard self.accepts(tag) else { throw MLXServiceError.invalidRequest }
            transcript = DictationTranscript(
              text: text.trimmingCharacters(in: .whitespacesAndNewlines),
              words: words.map {
                MLXWord(text: $0.text, start: $0.start + timeOffset, end: $0.end + timeOffset)
              })
          }
        }
        try Task.checkCancellation()
        guard let transcript else { throw MLXServiceError.interrupted }
        return transcript
      }
      tasks.addTask {
        try await Task.sleep(for: .seconds(120))
        throw MLXServiceError.interrupted
      }
      defer { tasks.cancelAll() }
      guard let transcript = try await tasks.next() else { throw MLXServiceError.interrupted }
      return transcript
    }
  }

  /// Auto keeps Polish, English, and an unresolved tag. An explicit selection
  /// still has to match the event exactly.
  private func accepts(_ tag: MLXTranscriptionLanguage) -> Bool {
    switch language {
    case .auto: tag == .auto || tag == .polish || tag == .english
    case .polish, .english: tag == language
    }
  }

  /// `nil` means the window is silent and Whisper must not run.
  /// A missing VAD model falls open to the original samples.
  private func speechWindow(_ pcm: [Float]) async throws -> [Float]? {
    guard let vadModel else { return pcm }
    let request = MLXRequest(operation: .detectSpeech(pcm16kMono: pcm), model: vadModel)
    do {
      var ranges: [Range<Double>]?
      for try await event in client.events(for: request) {
        if case .speechRanges(let detected) = event { ranges = detected }
      }
      guard let ranges else { return pcm }
      if ranges.isEmpty { return nil }
      let spoken = Self.speechSamples(in: pcm, ranges: ranges)
      return spoken.isEmpty ? nil : spoken
    } catch MLXServiceError.modelUnavailable {
      return pcm
    }
  }

  /// Speech ranges arrive in seconds. Each span grows by `speechPaddingSeconds`
  /// and is clamped to the window before the spans are concatenated.
  static func speechSamples(in pcm: [Float], ranges: [Range<Double>]) -> [Float] {
    let rate = Double(DictationPCMConverter.sampleRate)
    let pad = speechPaddingSeconds
    var spans: [Range<Int>] = []
    spans.reserveCapacity(ranges.count)
    for range in ranges {
      let start = max(0, Int(((range.lowerBound - pad) * rate).rounded(.down)))
      let end = min(pcm.count, Int(((range.upperBound + pad) * rate).rounded(.up)))
      if start < end { spans.append(start..<end) }
    }
    guard !spans.isEmpty else { return [] }
    spans.sort { $0.lowerBound < $1.lowerBound }
    var merged: [Range<Int>] = []
    for span in spans {
      if let last = merged.last, span.lowerBound <= last.upperBound {
        merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
      } else {
        merged.append(span)
      }
    }
    var samples: [Float] = []
    samples.reserveCapacity(merged.reduce(0) { $0 + $1.count })
    for span in merged { samples.append(contentsOf: pcm[span]) }
    return samples
  }
}
