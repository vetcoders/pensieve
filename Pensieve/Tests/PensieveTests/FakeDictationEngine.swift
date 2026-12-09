import Foundation

@testable import Pensieve

/// Dictation-only test double.
final class FakeDictationEngine: DictationEngine, @unchecked Sendable {
  typealias FormattingHandler = @Sendable (String, Bool) async throws -> String
  typealias InitModelHandler = @Sendable () async throws -> Void
  typealias IsRecordingHandler = @Sendable () -> Bool
  typealias RemoveEventListenerHandler = @Sendable () -> Void
  typealias StartRecordingHandler = @Sendable (String?) async throws -> Void
  typealias StopRecordingHandler = @Sendable () async throws -> String

  private let formattingAvailable: Bool
  private let formattingHandler: FormattingHandler
  private let initModelHandler: InitModelHandler
  private let isRecordingHandler: IsRecordingHandler
  private let modelLoaded: Bool
  private let removeEventListenerHandler: RemoveEventListenerHandler
  private let startRecordingHandler: StartRecordingHandler
  private let stopRecordingHandler: StopRecordingHandler

  init(
    formattingAvailable: Bool = false,
    formattingHandler: @escaping FormattingHandler = { text, _ in text },
    modelLoaded: Bool = true,
    initModelHandler: @escaping InitModelHandler = {},
    isRecordingHandler: @escaping IsRecordingHandler = { false },
    removeEventListenerHandler: @escaping RemoveEventListenerHandler = {},
    startRecordingHandler: @escaping StartRecordingHandler = { _ in },
    stopRecordingHandler: @escaping StopRecordingHandler = { "" }
  ) {
    self.formattingAvailable = formattingAvailable
    self.formattingHandler = formattingHandler
    self.modelLoaded = modelLoaded
    self.initModelHandler = initModelHandler
    self.isRecordingHandler = isRecordingHandler
    self.removeEventListenerHandler = removeEventListenerHandler
    self.startRecordingHandler = startRecordingHandler
    self.stopRecordingHandler = stopRecordingHandler
  }

  func isRecording() -> Bool { isRecordingHandler() }
  func isModelLoaded() -> Bool { modelLoaded }
  func initModel() async throws { try await initModelHandler() }
  func startRecording(language: String?) async throws { try await startRecordingHandler(language) }
  func stopRecording() async throws -> String { try await stopRecordingHandler() }
  func setEventListener(listener: DictationEventListener) {}
  func removeEventListener() { removeEventListenerHandler() }
  func isFormattingAvailable() -> Bool { formattingAvailable }
  func formatText(text: String, assistive: Bool) async throws -> String {
    try await formattingHandler(text, assistive)
  }
}
