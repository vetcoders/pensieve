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
  public static let windowSamples = 24 * DictationPCMConverter.sampleRate
  public static let previewSamples = 2 * DictationPCMConverter.sampleRate

  private let client: any OnDeviceMLXSessionProtocol
  private let language: MLXTranscriptionLanguage
  private let model: String
  private let hotwords: [String]

  public init(
    client: any OnDeviceMLXSessionProtocol = PensieveMLXClient(),
    language: MLXTranscriptionLanguage, model: String = Self.defaultModel, hotwords: [String]
  ) {
    self.client = client
    self.language = language
    self.model = model
    self.hotwords = hotwords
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
    let request = MLXRequest(
      operation: .transcribe(pcm16kMono: pcm, language: language, hotwords: hotwords), model: model)
    return try await withThrowingTaskGroup(of: DictationTranscript.self) { tasks in
      tasks.addTask {
        let timeOffset = Double(sampleOffset) / Double(DictationPCMConverter.sampleRate)
        var transcript: DictationTranscript?
        for try await event in client.events(for: request) {
          if case .transcription(let text, let tag, let words) = event {
            guard tag == language else { throw MLXServiceError.invalidRequest }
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
}
