import AVFoundation
import Combine
import Foundation

enum TranscriptionLanguageChoice: String, CaseIterable, Identifiable, Sendable {
  case automatic
  case polish
  case english

  var id: String { rawValue }

  var title: String {
    switch self {
    case .automatic:
      return "Auto"
    case .polish:
      return "Polish"
    case .english:
      return "English"
    }
  }

  /// Locale identifiers accepted by the native speech engine. `nil` keeps
  /// provider-side automatic language detection enabled.
  var engineIdentifier: String? {
    switch self {
    case .automatic:
      return nil
    case .polish:
      return "pl-PL"
    case .english:
      return "en-US"
    }
  }
}

enum TranscriptionFormatMode: String, CaseIterable, Identifiable, Sendable {
  case cleanUp
  case writingAssistant

  var id: String { rawValue }

  var title: String {
    switch self {
    case .cleanUp:
      return "Clean Up"
    case .writingAssistant:
      return "Writing Assistant"
    }
  }

  var detail: String {
    switch self {
    case .cleanUp:
      return "Fix transcription errors without changing your meaning."
    case .writingAssistant:
      return "Improve structure and clarity while keeping the message yours."
    }
  }

  var actionTitle: String {
    switch self {
    case .cleanUp:
      return "Clean Up Text"
    case .writingAssistant:
      return "Run Writing Assistant"
    }
  }

  var assistive: Bool {
    switch self {
    case .cleanUp:
      return false
    case .writingAssistant:
      return true
    }
  }

  var providerInstructions: String {
    switch self {
    case .cleanUp:
      return """
        You are a transcription formatter. Fix punctuation, capitalization, obvious speech-recognition \
        errors, and accidental repetition. Preserve every fact, name, number, uncertainty, tone, and the \
        original language. Do not answer the content, add commentary, or invent information. Return only \
        the cleaned text.
        """
    case .writingAssistant:
      return """
        You are a voice-native writing assistant. Turn the dictated text into clear, natural writing while \
        preserving every fact, name, number, constraint, opinion, uncertainty, tone, and the original \
        language. You may restructure sentences and paragraphs and remove verbal scaffolding, but never \
        answer the content, invent information, or describe the edit. Return only the rewritten text.
        """
    }
  }
}

enum TranscriptionSendTarget: String, CaseIterable, Identifiable, Sendable {
  case editor
  case agent

  var id: String { rawValue }

  var title: String {
    switch self {
    case .editor:
      return "Editor"
    case .agent:
      return "Agent"
    }
  }

  var actionTitle: String {
    switch self {
    case .editor:
      return "Insert"
    case .agent:
      return "Dispatch"
    }
  }

  var actionSystemImageName: String {
    switch self {
    case .editor:
      return "arrow.down.doc.fill"
    case .agent:
      return "paperplane.fill"
    }
  }

  var actionHelp: String {
    switch self {
    case .editor:
      return "Insert transcript into the active editor"
    case .agent:
      return "Dispatch transcript to an agent"
    }
  }

  var failureMessage: String {
    switch self {
    case .editor:
      return "No active editor target."
    case .agent:
      return "Agent dispatch did not start."
    }
  }
}

@MainActor
final class TranscriptionService: ObservableObject, DictationEventListener {
  typealias EngineFactory = @Sendable () -> DictationEngine
  typealias MicrophonePermissionPolicy = @Sendable (DictationEngine) -> Bool
  typealias MicrophonePermissionRequester = @Sendable () async throws -> Void
  typealias MicrophoneAuthorizationProvider = @Sendable () -> AVAuthorizationStatus
  typealias STTReadinessProbe = @Sendable () -> Bool

  @Published private(set) var committed: String
  @Published private(set) var preview: String
  @Published private(set) var rendered: String
  @Published private(set) var isRecording: Bool
  @Published private(set) var isPreparingRecording: Bool = false
  @Published private(set) var isStoppingRecording: Bool = false
  @Published private(set) var isFormatting: Bool
  @Published private(set) var lastLanguage: String?
  @Published private(set) var lastStatus: DictationStatusSignal?
  @Published private(set) var lastError: String?
  @Published private(set) var dispatchStatus: String?
  /// Record-ready means BOTH ends of the capture path are green: microphone
  /// authorised (TCC) AND the STT engine answering ready. Provider/OAuth state
  /// never participates — formatting providers are a separate lane. Refreshed
  /// via `refreshCaptureReadiness()`; starts false, never assumed.
  @Published private(set) var isCaptureReady: Bool = false

  /// Production dictation factory. Tests inject their own engine.
  nonisolated static let productionEngineFactory: EngineFactory = { CodescribeSTTEngine() }

  private let engineFactory: EngineFactory
  private let requiresMicrophonePermission: MicrophonePermissionPolicy
  private let microphonePermissionRequester: MicrophonePermissionRequester
  private let microphoneAuthorizationProvider: MicrophoneAuthorizationProvider
  private let sttReadinessProbe: STTReadinessProbe
  private let cadenceCommitNanoseconds: UInt64
  private let aiTextResponder: (any AITextResponding)?
  private var engine: DictationEngine?
  private var cadenceCommitTask: Task<Void, Never>?
  private var errorCleanupTask: Task<Void, Never>?
  private var startRecordingTask: Task<Void, Never>?
  private var lastRawPreview: String = ""
  private var promotedPreviewPrefix: String?

  init(
    engine: DictationEngine? = nil,
    engineFactory: @escaping EngineFactory = TranscriptionService.productionEngineFactory,
    requiresMicrophonePermission: @escaping MicrophonePermissionPolicy = {
      $0 is CodescribeSTTEngine
    },
    microphonePermissionRequester: @escaping MicrophonePermissionRequester = {
      try await TranscriptionService.ensureMicrophonePermission()
    },
    microphoneAuthorizationProvider: @escaping MicrophoneAuthorizationProvider = {
      AVCaptureDevice.authorizationStatus(for: .audio)
    },
    sttReadinessProbe: @escaping STTReadinessProbe = { CodescribeSTTRuntime.isSTTReady },
    aiTextResponder: (any AITextResponding)? = nil,
    cadenceCommitNanoseconds: UInt64 = 8_000_000_000
  ) {
    self.engine = engine
    self.engineFactory = engineFactory
    self.requiresMicrophonePermission = requiresMicrophonePermission
    self.microphonePermissionRequester = microphonePermissionRequester
    self.microphoneAuthorizationProvider = microphoneAuthorizationProvider
    self.sttReadinessProbe = sttReadinessProbe
    // Production keeps speech capture in codescribe-ffi but routes provider text
    // through the same provider-neutral runtime as autocomplete. Explicit engine
    // injection keeps existing unit seams deterministic unless a responder is
    // also supplied deliberately.
    self.aiTextResponder =
      aiTextResponder ?? (engine == nil ? AIProviderRuntime() : nil)
    self.cadenceCommitNanoseconds = cadenceCommitNanoseconds
    self.committed = ""
    self.preview = ""
    self.rendered = ""
    self.isRecording = false
    self.isFormatting = false
  }

  deinit {
    cadenceCommitTask?.cancel()
    errorCleanupTask?.cancel()
    startRecordingTask?.cancel()
  }

  private static func ensureMicrophonePermission() async throws {
    try await AppPermissionService.ensureMicrophonePermission(openSettingsOnFailure: true)
  }

  func startRecording(language: String? = nil) {
    guard !isRecording, !isPreparingRecording, !isStoppingRecording, startRecordingTask == nil
    else { return }
    let engine = activeEngine()
    isPreparingRecording = true
    lastError = nil
    let requiresMicrophonePermission = self.requiresMicrophonePermission
    let microphonePermissionRequester = self.microphonePermissionRequester
    startRecordingTask = Task {
      [weak self, requiresMicrophonePermission, microphonePermissionRequester] in
      defer {
        self?.startRecordingTask = nil
        if Task.isCancelled {
          self?.isStoppingRecording = false
        }
      }
      do {
        if requiresMicrophonePermission(engine) {
          try await microphonePermissionRequester()
        }
        try Task.checkCancellation()
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.isPreparingRecording = false
        self.lastError = error.localizedDescription
        return
      }
      // Model init (whisper weights dequantization — seconds of CPU) and
      // capture start run OFF the main actor; doing this inline froze the
      // whole UI for the model load (1.77s+ hang reports from the field).
      // Task.detached does NOT inherit cancellation from this task, so a
      // teardown-time cancel (deinit) must be bridged explicitly — otherwise
      // the detached work could still start the microphone after the owning
      // service/window is gone, with no visible control left to stop it.
      let prepareTask = Task.detached(priority: .userInitiated) { [weak self] in
        // A previous crashed/cancelled owner can leave the shared capture
        // engine active. Drain that stale session before attaching this
        // service, so old callbacks cannot leak into a fresh transcript.
        if engine.isRecording() {
          var staleStopError: Error?
          do {
            _ = try await engine.stopRecording()
          } catch {
            staleStopError = error
          }
          engine.removeEventListener()
          // Some engines throw while tearing capture down even though their
          // state has already become idle. That is recoverable. Starting over
          // a capture that still reports active is not: preserve that error so
          // two owners never compete for the same microphone session.
          if engine.isRecording() {
            throw staleStopError
              ?? DictationEngineError.staleCaptureActive
          }
        }
        if !engine.isModelLoaded() {
          try await engine.initModel()
        }
        // Owner torn down while the model was loading: never start capture.
        try Task.checkCancellation()
        guard let listener = self else { throw CancellationError() }
        engine.setEventListener(listener: listener)
        do {
          try await engine.startRecording(language: language)
        } catch {
          if engine.isRecording() {
            await Self.discardRecording(engine)
          } else {
            engine.removeEventListener()
          }
          throw error
        }
      }
      do {
        try await withTaskCancellationHandler {
          try await prepareTask.value
        } onCancel: {
          prepareTask.cancel()
        }
        guard let self, !Task.isCancelled else {
          // Capture already started but the owner went away mid-await: stop
          // the engine so the microphone is not left running unowned.
          await Self.discardRecording(engine)
          return
        }
        self.isPreparingRecording = false
        self.isRecording = true
        self.startCadenceCommitLoop()
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.isPreparingRecording = false
        self.lastError = error.localizedDescription
      }
    }
  }

  private nonisolated static func discardRecording(_ engine: DictationEngine) async {
    // Rollback must finish even when the capture owner's task is cancelled.
    await Task.detached {
      _ = try? await engine.stopRecording()
      engine.removeEventListener()
    }.value
  }

  /// Cancels an in-flight preparation (model load / capture start) so the
  /// panel never strands the user in Preparing with no enabled control. The
  /// bridged cancellation reaches the detached prepare task; if capture
  /// already began, the prepare task's rollback stops the engine.
  func cancelPreparation() {
    guard isPreparingRecording else { return }
    isStoppingRecording = true
    startRecordingTask?.cancel()
    isPreparingRecording = false
  }

  @discardableResult
  func stopRecording() async throws -> String {
    guard !isPreparingRecording, !isStoppingRecording else { return rendered }
    isStoppingRecording = true
    stopCadenceCommitLoop()
    // Always clear recording state, even when engine.stopRecording() throws;
    // otherwise the UI stays in "Recording" and the cadence loop never stops.
    defer {
      isRecording = false
      isStoppingRecording = false
    }

    guard let engine else {
      return rendered
    }

    defer { engine.removeEventListener() }
    let finalText = try await engine.stopRecording()
    if finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      commitActivePreviewForCadence()
    } else {
      commitFinalText(finalText, language: nil)
    }
    return finalText
  }

  func resetTranscript() {
    committed = ""
    preview = ""
    rendered = ""
    lastRawPreview = ""
    promotedPreviewPrefix = nil
    lastLanguage = nil
    lastError = nil
    dispatchStatus = nil
  }

  var hasComposedText: Bool {
    !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var isFormattingAvailable: Bool {
    if let aiTextResponder {
      return aiTextResponder.isConfigured
    }
    return activeEngine().isFormattingAvailable()
  }

  func updateDispatchStatus(_ status: String?) {
    dispatchStatus = status
  }

  /// Recomputes `isCaptureReady` from the two live inputs. Sync and cheap:
  /// the mic axis is a TCC status read, the STT axis is the injected probe
  /// (FFI liveness in production). Call it when the panel appears and on
  /// permission changes; readiness is never cached across those moments.
  func refreshCaptureReadiness() {
    let microphoneReady = microphoneAuthorizationProvider() == .authorized
    isCaptureReady = microphoneReady && sttReadinessProbe()
  }

  @discardableResult
  func formatComposition(mode: TranscriptionFormatMode = .cleanUp) async -> String {
    let source = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !source.isEmpty else { return "" }

    guard isFormattingAvailable else {
      lastError = nil
      return source
    }

    isFormatting = true
    defer { isFormatting = false }

    do {
      let formatted: String
      if let aiTextResponder {
        formatted = try await aiTextResponder.respond(
          input: source, instructions: mode.providerInstructions)
      } else {
        formatted = try await activeEngine().formatText(text: source, assistive: mode.assistive)
      }
      let cleaned = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
      replaceComposition(with: cleaned.isEmpty ? source : cleaned)
      lastError = nil
      return rendered
    } catch {
      lastError = Self.formattingFailureMessage(for: error)
      return source
    }
  }

  private static func formattingFailureMessage(for error: Error) -> String {
    if case AIModelError.modelError(let message) = error {
      for prefix in ["completion request failed: ", "completion response parse failed: "]
      where message.hasPrefix(prefix) {
        return "AI action failed: \(message.dropFirst(prefix.count))"
      }
      return "AI action failed: \(message)"
    }
    return "AI action failed: \(error.localizedDescription)"
  }

  func replaceComposition(with text: String) {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    committed = cleaned
    preview = ""
    lastRawPreview = ""
    promotedPreviewPrefix = nil
    refreshRendered()
  }

  nonisolated func onTranscriptionPreview(text: String) {
    Task { @MainActor [weak self] in
      self?.receivePreview(text)
    }
  }

  nonisolated func onTranscriptionFinal(text: String, language: String) {
    Task { @MainActor [weak self] in
      self?.receiveFinal(text, language: language)
    }
  }

  nonisolated func onStatusChanged(signal: DictationStatusSignal) {
    Task { @MainActor [weak self] in
      self?.lastStatus = signal
    }
  }

  nonisolated func onError(msg: String) {
    Task { @MainActor [weak self] in
      self?.handleEngineError(msg)
    }
  }

  private func handleEngineError(_ message: String) {
    lastError = message
    guard !isStoppingRecording else { return }

    if isPreparingRecording {
      cancelPreparation()
      return
    }

    let wasRecording = isRecording
    isRecording = false
    stopCadenceCommitLoop()

    guard wasRecording, let engine else { return }
    isStoppingRecording = true
    errorCleanupTask = Task.detached(priority: .userInitiated) { [weak self] in
      // Error callbacks can arrive before the engine publishes its final
      // transcript. Stop is the drain barrier; failure still must detach the
      // listener and leave the UI idle.
      let finalText = (try? await engine.stopRecording()) ?? ""
      engine.removeEventListener()
      await self?.finishEngineErrorCleanup(finalText: finalText)
    }
  }

  private func finishEngineErrorCleanup(finalText: String) {
    errorCleanupTask = nil
    defer { isStoppingRecording = false }
    if finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      commitActivePreviewForCadence()
    } else {
      commitFinalText(finalText, language: nil)
    }
  }

  func receivePreview(_ text: String) {
    lastRawPreview = text.trimmingCharacters(in: .whitespacesAndNewlines)
    preview = uncommittedTail(from: lastRawPreview)
    refreshRendered()
  }

  func receiveFinal(_ text: String, language: String) {
    commitFinalText(text, language: language)
  }

  private func commitFinalText(_ text: String, language: String?) {
    let finalText = uncommittedTail(from: text)
    guard !finalText.isEmpty else {
      preview = ""
      lastRawPreview = ""
      promotedPreviewPrefix = nil
      refreshRendered()
      return
    }

    appendCommitted(finalText)
    preview = ""
    lastRawPreview = ""
    promotedPreviewPrefix = nil
    if let language, !language.isEmpty {
      lastLanguage = language
    }
    refreshRendered()
  }

  func commitActivePreviewForCadence() {
    let previewText = preview.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !previewText.isEmpty else { return }
    appendCommitted(previewText)
    promotedPreviewPrefix = lastRawPreview.isEmpty ? previewText : lastRawPreview
    preview = ""
    refreshRendered()
  }

  /// Internal (not private) so tests can verify which engine the factory seam
  /// produced; production code paths are unchanged.
  func activeEngine() -> DictationEngine {
    if let engine {
      return engine
    }
    let engine = engineFactory()
    self.engine = engine
    return engine
  }

  private func startCadenceCommitLoop() {
    guard cadenceCommitNanoseconds > 0 else { return }
    cadenceCommitTask?.cancel()
    cadenceCommitTask = Task { [weak self, cadenceCommitNanoseconds] in
      while !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: cadenceCommitNanoseconds)
        } catch {
          return
        }
        self?.commitActivePreviewForCadence()
      }
    }
  }

  private func stopCadenceCommitLoop() {
    cadenceCommitTask?.cancel()
    cadenceCommitTask = nil
  }

  private func appendCommitted(_ text: String) {
    committed = joiningTranscript(committed, text)
  }

  private func refreshRendered() {
    if committed.isEmpty {
      rendered = preview
    } else if preview.isEmpty {
      rendered = committed
    } else {
      rendered = joiningTranscript(committed, preview)
    }
  }

  /// Dictation callbacks describe consecutive pieces of one spoken passage.
  /// Join them as prose instead of leaking the engine's callback cadence into
  /// the Markdown document as artificial paragraph breaks.
  private func joiningTranscript(_ leading: String, _ trailing: String) -> String {
    guard !leading.isEmpty else { return trailing }
    guard !trailing.isEmpty else { return leading }

    let punctuationWithoutLeadingSpace = CharacterSet(charactersIn: ".,!?;:)]}»”’…")
    let openingWithoutTrailingSpace = CharacterSet(charactersIn: "([{«“‘")
    let trailingStartsWithPunctuation =
      trailing.unicodeScalars.first.map {
        punctuationWithoutLeadingSpace.contains($0)
      } ?? false
    let leadingEndsWithOpeningPunctuation =
      leading.unicodeScalars.last.map {
        openingWithoutTrailingSpace.contains($0)
      } ?? false

    let separator = trailingStartsWithPunctuation || leadingEndsWithOpeningPunctuation ? "" : " "
    return leading + separator + trailing
  }

  private func uncommittedTail(from text: String) -> String {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return "" }

    if let promotedPreviewPrefix,
      let tail = tailByRemovingPrefix(promotedPreviewPrefix, from: cleaned)
    {
      return tail
    }

    if let tail = tailByRemovingPrefix(committed, from: cleaned) {
      return tail
    }

    return cleaned
  }

  private func tailByRemovingPrefix(_ prefix: String, from text: String) -> String? {
    let cleanedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanedPrefix.isEmpty else { return nil }

    if text == cleanedPrefix {
      return ""
    }

    if text.hasPrefix(cleanedPrefix) {
      let index = text.index(text.startIndex, offsetBy: cleanedPrefix.count)
      return String(text[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let normalizedPrefix = Self.normalizedSpeechText(cleanedPrefix)
    let normalizedText = Self.normalizedSpeechText(text)
    guard !normalizedPrefix.isEmpty else { return nil }

    if normalizedText == normalizedPrefix {
      return ""
    }

    let prefixWithBoundary = normalizedPrefix + " "
    guard normalizedText.hasPrefix(prefixWithBoundary) else { return nil }
    let index = normalizedText.index(normalizedText.startIndex, offsetBy: prefixWithBoundary.count)
    return String(normalizedText[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func normalizedSpeechText(_ text: String) -> String {
    text
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
}
