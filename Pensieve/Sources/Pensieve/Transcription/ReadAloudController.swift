import AVFoundation
import Foundation
import PensieveMLXContract

/// Reads Markdown or plain text through the on-device Kokoro voice.
/// Tests inject `audioSink` so playback never needs a hardware device.
@MainActor
@Observable
final class ReadAloudController {
  enum Phase: Equatable {
    case idle, synthesizing, playing
  }

  private(set) var phase: Phase = .idle
  private(set) var error: String?

  static let chunkByteLimit = 1500

  private let session: any OnDeviceMLXSessionProtocol
  private let audioSink:
    (@MainActor @Sendable (_ samples: [Float], _ sampleRate: Int) async throws -> Void)?
  private let model: String
  private let defaultVoice: String
  private var task: Task<Void, Never>?
  private var generation = 0
  private var engine: AVAudioEngine?
  private var player: AVAudioPlayerNode?
  private var connectedRate: Double?
  private var playback: PlaybackGate?

  init(
    session: any OnDeviceMLXSessionProtocol = PensieveMLXClient(),
    audioSink: (
      @MainActor @Sendable (_ samples: [Float], _ sampleRate: Int) async throws -> Void
    )? = nil,
    model: String = ProcessInfo.processInfo.environment["PENSIEVE_TTS_MODEL"]
      ?? "mlx-community/Kokoro-82M-bf16",
    defaultVoice: String = "af_heart"
  ) {
    self.session = session
    self.audioSink = audioSink
    self.model = model
    self.defaultVoice = defaultVoice
  }

  func speak(_ text: String, language: MLXTranscriptionLanguage, voice: String? = nil) {
    stop()
    error = nil
    let chunks = Self.chunks(of: text)
    guard !chunks.isEmpty else { return }
    let voice = voice ?? defaultVoice
    let languageCode = Self.kokoroLanguage(language)
    generation += 1
    let token = generation
    phase = .synthesizing
    task = Task { [weak self] in
      guard let self else { return }
      await self.read(chunks, voice: voice, languageCode: languageCode, token: token)
    }
  }

  func stop() {
    generation += 1
    task?.cancel()
    playback?.resume()
    playback = nil
    player?.stop()
    phase = .idle
  }

  /// Waits for the in-flight read, including one that `stop()` already cancelled.
  func finished() async {
    await task?.value
  }

  private func read(_ chunks: [String], voice: String, languageCode: String, token: Int) async {
    do {
      for chunk in chunks {
        try Task.checkCancellation()
        guard token == generation else { return }
        phase = .synthesizing
        let request = MLXRequest(
          operation: .synthesize(text: chunk, voice: voice, language: languageCode), model: model)
        for try await event in session.events(for: request) {
          try Task.checkCancellation()
          guard token == generation else { return }
          guard case .pcm(let samples, let sampleRate) = event, !samples.isEmpty else { continue }
          phase = .playing
          if let audioSink {
            try await audioSink(samples, sampleRate)
          } else {
            try await play(samples, sampleRate: sampleRate)
          }
        }
      }
      if token == generation, !Task.isCancelled { phase = .idle }
    } catch is CancellationError {
      if token == generation { phase = .idle }
    } catch {
      guard token == generation else { return }
      self.error = error.localizedDescription
      phase = .idle
    }
  }

  private func play(_ samples: [Float], sampleRate: Int) async throws {
    try Task.checkCancellation()
    let rate = Double(sampleRate)
    guard rate > 0,
      let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
      let buffer = AVAudioPCMBuffer(
        pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
    else { throw MLXServiceError.inferenceFailed }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    if let channel = buffer.floatChannelData?[0] {
      for (index, sample) in samples.enumerated() { channel[index] = sample }
    }

    let engine = self.engine ?? AVAudioEngine()
    let player = self.player ?? AVAudioPlayerNode()
    if self.engine == nil {
      engine.attach(player)
      self.engine = engine
      self.player = player
    }
    if connectedRate != rate {
      engine.disconnectNodeOutput(player)
      engine.connect(player, to: engine.mainMixerNode, format: format)
      connectedRate = rate
    }
    if !engine.isRunning { try engine.start() }
    if !player.isPlaying { player.play() }

    let gate = PlaybackGate()
    playback = gate
    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
      gate.resume()
    }
    await withTaskCancellationHandler {
      await gate.wait()
    } onCancel: {
      gate.resume()
    }
    try Task.checkCancellation()
  }

  static func kokoroLanguage(_ language: MLXTranscriptionLanguage) -> String {
    switch language {
    case .polish: "pl"
    case .english: "en"
    case .auto: Locale.current.language.languageCode?.identifier == "pl" ? "pl" : "en"
    }
  }

  /// Sentences packed to at most `chunkByteLimit` UTF-8 bytes.
  /// Fenced code and raw URLs are left out so the voice reads prose.
  static func chunks(of text: String, limit: Int = chunkByteLimit) -> [String] {
    let prose = prose(from: text).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prose.isEmpty, limit > 0 else { return [] }
    var packed: [String] = []
    var current = ""
    for sentence in sentences(in: prose) {
      guard !sentence.isEmpty else { continue }
      if sentence.utf8.count > limit {
        if !current.isEmpty {
          packed.append(current)
          current = ""
        }
        packed.append(contentsOf: split(sentence, limit: limit))
        continue
      }
      let candidate = current.isEmpty ? sentence : current + " " + sentence
      if candidate.utf8.count <= limit {
        current = candidate
      } else {
        if !current.isEmpty { packed.append(current) }
        current = sentence
      }
    }
    if !current.isEmpty { packed.append(current) }
    return packed
  }

  private static func prose(from markdown: String) -> String {
    var output = ""
    var index = markdown.startIndex
    var inFence = false
    while index < markdown.endIndex {
      if markdown[index...].hasPrefix("```") {
        inFence.toggle()
        index = markdown.index(index, offsetBy: 3)
        if !inFence { output.append(" ") }
        continue
      }
      if !inFence { output.append(markdown[index]) }
      index = markdown.index(after: index)
    }
    return stripURLs(output)
  }

  private static func stripURLs(_ text: String) -> String {
    var output = ""
    var index = text.startIndex
    while index < text.endIndex {
      let rest = text[index...]
      let prefix: String? =
        if rest.hasPrefix("https://") { "https://" } else if rest.hasPrefix("http://") {
          "http://"
        } else { nil }
      if let prefix {
        index = text.index(index, offsetBy: prefix.count)
        while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
        output.append(" ")
      } else {
        output.append(text[index])
        index = text.index(after: index)
      }
    }
    return output
  }

  private static func sentences(in text: String) -> [String] {
    var sentences: [String] = []
    var current = ""
    var index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      current.append(character)
      let next = text.index(after: index)
      let boundary =
        character == "\n" || character == "!" || character == "?"
        || (character == "." && (next == text.endIndex || text[next].isWhitespace))
      if boundary {
        let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sentence.isEmpty { sentences.append(sentence) }
        current = ""
      }
      index = next
    }
    let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty { sentences.append(tail) }
    return sentences
  }

  private static func split(_ text: String, limit: Int) -> [String] {
    var rest = Substring(text)
    var parts: [String] = []
    while !rest.isEmpty {
      if rest.utf8.count <= limit {
        let piece = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !piece.isEmpty { parts.append(String(piece)) }
        break
      }
      var end = rest.startIndex
      var bytes = 0
      var lastBreak = rest.startIndex
      while end < rest.endIndex {
        let character = rest[end]
        let width = character.utf8.count
        if bytes + width > limit { break }
        bytes += width
        end = rest.index(after: end)
        if character.isWhitespace { lastBreak = end }
      }
      let cut = lastBreak > rest.startIndex ? lastBreak : end
      guard cut > rest.startIndex else { break }
      let piece = rest[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
      if !piece.isEmpty { parts.append(String(piece)) }
      rest = rest[cut...]
    }
    return parts
  }
}

/// Resumes playback exactly once, from the audio thread or from `stop()`.
private final class PlaybackGate: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Never>?
  private var done = false

  func resume() {
    lock.lock()
    let pending = continuation
    continuation = nil
    done = true
    lock.unlock()
    pending?.resume()
  }

  func wait() async {
    await withCheckedContinuation { (pending: CheckedContinuation<Void, Never>) in
      lock.lock()
      if done {
        lock.unlock()
        pending.resume()
      } else {
        continuation = pending
        lock.unlock()
      }
    }
  }
}
