import AVFoundation
import PensieveDictationAudio
import PensieveMLXContract
import SwiftUI

@MainActor
@Observable
final class DictationTake {
  enum Phase {
    case idle, requestingPermission, recording, finishing
  }

  private(set) var phase: Phase = .idle
  private(set) var transcript = ""
  private(set) var partial = ""
  private(set) var lastWord: MLXWord?
  private(set) var error: String?
  private(set) var target: DocumentIdentity?
  var language: MLXTranscriptionLanguage =
    Locale.current.language.languageCode?.identifier == "pl" ? .polish : .english

  @ObservationIgnored private let capture = DictationCapture()
  @ObservationIgnored private var task: Task<Void, Never>?

  var isBusy: Bool { phase != .idle }

  func start(target: DocumentIdentity, activeText: String, openNotes: [DocumentRef]) {
    guard !isBusy else { return }
    guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
      error = DictationCapture.CaptureError.missingUsageDescription.localizedDescription
      return
    }

    guard #available(macOS 26.2, *) else {
      error = "On-device dictation requires macOS 26.2 or later."
      return
    }
    guard PensieveMLXClient.bundledServiceAvailable else {
      error = "This Pensieve build is missing its on-device speech service."
      return
    }

    transcript = ""
    partial = ""
    lastWord = nil
    error = nil
    self.target = target
    let language = self.language
    phase = .requestingPermission
    task = Task { [weak self] in
      guard let self else { return }
      defer {
        capture.stop()
        phase = .idle
        task = nil
      }
      do {
        let authorized = await AVCaptureDevice.requestAccess(for: .audio)
        try Task.checkCancellation()
        guard authorized else { throw DictationCapture.CaptureError.permissionDenied }
        let frames = try capture.start()
        phase = .recording
        let hotwords = await Task.detached(priority: .utility) {
          Self.hotwords(activeText: activeText, openNotes: openNotes)
        }.value
        try Task.checkCancellation()
        let pipeline = DictationPipeline(
          language: language, hotwords: hotwords, vadModel: Self.configuredVADModel)
        let result = try await pipeline.transcribe(frames) { update in
          self.show(update)
        }
        guard !result.text.isEmpty else { throw DictationAudioError.emptyResult }
        transcript = result.text
      } catch is CancellationError {
        partial = ""
      } catch {
        partial = ""
        self.error = error.localizedDescription
      }
    }
  }

  func stop() {
    guard phase == .recording else { return }
    phase = .finishing
    capture.stop()
  }

  func cancel() {
    task?.cancel()
    capture.stop()
  }

  func requireEditorFocus() {
    error = "Place the cursor in the Markdown editor, then choose Insert."
  }

  func consumeTranscript() {
    transcript = ""
    partial = ""
    lastWord = nil
    error = nil
  }

  private func show(_ update: DictationUpdate) {
    guard !Task.isCancelled else { return }
    switch update {
    case .partial(let result):
      partial = result.text
      if let word = result.words.last { lastWord = word }
    case .committed(let result):
      if !result.text.isEmpty {
        transcript += transcript.isEmpty ? result.text : " " + result.text
      }
      partial = ""
      if let word = result.words.last { lastWord = word }
    }
  }

  /// Bound document IO and token count. Titles, headings and inline code carry
  /// vocabulary with higher signal than arbitrary words from the document body.
  nonisolated static func hotwords(activeText: String, openNotes: [DocumentRef]) -> [String] {
    var candidates = openNotes.prefix(32).map(\.title)
    candidates += terms(in: String(activeText.prefix(32_768)))
    for note in openNotes.prefix(12) {
      guard let handle = try? FileHandle(forReadingFrom: note.url) else { continue }
      if let data = try? handle.read(upToCount: 8192) {
        candidates += terms(in: String(decoding: data, as: UTF8.self))
      }
      try? handle.close()
    }

    var seen = Set<String>()
    return Array(
      candidates.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter {
          (3...50).contains($0.count) && $0.utf8.count <= 256 && $0.contains(where: \.isLetter)
        }
        .filter { seen.insert($0.lowercased()).inserted }.prefix(32))
  }

  /// `PENSIEVE_VAD_MODEL=1` uses the bundled Silero id. Any other non-empty
  /// value is a Hugging Face repo id. `off` leaves the pre-check disabled.
  nonisolated static var configuredVADModel: String? {
    switch ProcessInfo.processInfo.environment["PENSIEVE_VAD_MODEL"] {
    case "1", "on", "true": DictationPipeline.defaultVADModel
    case "0", "off", "false", "", nil: nil
    case let value?: value
    }
  }

  nonisolated private static func terms(in markdown: String) -> [String] {
    let headings = markdown.split(whereSeparator: \.isNewline).compactMap { line -> String? in
      guard line.hasPrefix("#") else { return nil }
      return String(line.drop(while: { $0 == "#" || $0 == " " }))
    }
    let code = markdown.split(separator: "`", omittingEmptySubsequences: false)
      .enumerated().compactMap { $0.offset.isMultiple(of: 2) ? nil : String($0.element) }
    return headings + code.filter { !$0.contains(where: \.isNewline) }
  }
}

struct DictationTafla: View {
  @Bindable var take: DictationTake
  let theme: PensieveTheme
  let canStart: Bool
  let canInsert: Bool
  let start: () -> Void
  let insert: () -> Void
  let close: () -> Void
  var activeText: String = ""
  @State private var reader = ReadAloudController()

  private var readAloudText: String {
    take.transcript.isEmpty ? activeText : take.transcript
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Label("Dictation", systemImage: "mic").font(.headline)
        Spacer()
        Picker("Language", selection: $take.language) {
          Text("Auto").tag(MLXTranscriptionLanguage.auto)
          Text("PL").tag(MLXTranscriptionLanguage.polish)
          Text("EN").tag(MLXTranscriptionLanguage.english)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Dictation language")
        .fixedSize()
        .disabled(take.isBusy)
        Button(action: close) {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Close Dictation")
      }
      ScrollView {
        Text(take.transcript + (take.partial.isEmpty ? "" : " " + take.partial))
          .frame(maxWidth: .infinity, alignment: .leading)
          .textSelection(.enabled)
          .accessibilityIdentifier("pensieve.dictation.transcript")
      }
      .defaultScrollAnchor(.bottom)
      .frame(minHeight: 34, maxHeight: 112)
      if let error = take.error ?? reader.error {
        Text(error).font(.caption).foregroundStyle(.secondary)
      } else if take.phase == .requestingPermission {
        Text("Waiting for microphone access…").font(.caption).foregroundStyle(.secondary)
      } else if take.phase == .finishing {
        Text("Finishing transcription…").font(.caption).foregroundStyle(.secondary)
      }
      HStack {
        if take.phase == .recording {
          Button("Stop", systemImage: "stop.circle.fill", action: take.stop)
            .accessibilityIdentifier("pensieve.dictation.stop")
        } else {
          Button("Start", systemImage: "record.circle", action: start)
            .disabled(!canStart || take.isBusy)
            .accessibilityIdentifier("pensieve.dictation.start")
        }
        if let word = take.lastWord {
          Text(Duration.seconds(word.end).formatted(.time(pattern: .minuteSecond)))
            .monospacedDigit()
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Last word timestamp")
        }
        Spacer()
        Button(
          reader.phase == .idle ? "Read Aloud" : "Stop Reading",
          systemImage: reader.phase == .idle ? "speaker.wave.2" : "stop.fill"
        ) {
          if reader.phase == .idle {
            reader.speak(readAloudText, language: take.language)
          } else {
            reader.stop()
          }
        }
        .disabled(
          reader.phase == .idle
            && readAloudText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
        .accessibilityIdentifier("pensieve.dictation.readAloud")
        Button("Insert", systemImage: "text.insert", action: insert)
          .disabled(!canInsert || take.isBusy || take.transcript.isEmpty)
          .accessibilityIdentifier("pensieve.dictation.insert")
      }
    }
    .padding(14)
    .frame(maxWidth: 450)
    .background { TaflaSurfaceBackground(theme: theme) }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("pensieve.dictation.panel")
  }
}
