import AVFoundation
import Foundation
import PensieveDictationAudio
import os

@MainActor
final class DictationCapture {
  private static weak var microphoneOwner: DictationCapture?

  private lazy var engine = AVAudioEngine()
  private var tap: CaptureTap?
  private var configurationObserver: (any NSObjectProtocol)?

  func start() throws -> AsyncThrowingStream<[Float], any Error> {
    guard Self.microphoneOwner == nil else {
      throw CaptureError.microphoneInUse
    }
    guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
      throw CaptureError.missingUsageDescription
    }
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    let frames = AsyncThrowingStream<[Float], any Error>.makeStream(
      bufferingPolicy: .bufferingOldest(512))
    let tap = try CaptureTap(format: format, frames: frames.continuation)
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { @Sendable buffer, _ in
      tap.process(buffer)
    }
    self.tap = tap
    Self.microphoneOwner = self
    configurationObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { [weak tap] _ in
      tap?.fail(CaptureError.deviceChanged)
    }

    do {
      try engine.start()
      return frames.stream
    } catch {
      stop()
      throw error
    }
  }

  func stop() {
    guard let tap else { return }
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    if let configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
    }
    configurationObserver = nil
    self.tap = nil
    Self.microphoneOwner = nil
    tap.finish()
  }

  isolated deinit { stop() }

  enum CaptureError: LocalizedError {
    case microphoneInUse, missingUsageDescription, permissionDenied, deviceChanged

    var errorDescription: String? {
      switch self {
      case .microphoneInUse: "Dictation is already recording in another Pensieve window."
      case .missingUsageDescription: "Open a bundled Pensieve build to use the microphone."
      case .permissionDenied: "Allow Pensieve to use the microphone in System Settings."
      case .deviceChanged: "The audio input changed during dictation. Start a new take."
      }
    }
  }
}

private final class CaptureTap: Sendable {
  private let converter: OSAllocatedUnfairLock<DictationPCMConverter?>
  private let frames: AsyncThrowingStream<[Float], any Error>.Continuation

  init(
    format: AVAudioFormat, frames: AsyncThrowingStream<[Float], any Error>.Continuation
  ) throws {
    converter = OSAllocatedUnfairLock(uncheckedState: try DictationPCMConverter(source: format))
    self.frames = frames
  }

  // AVAudioEngine lends the input buffer until this callback returns.
  // The converter remains under the same lock through the final drain.
  func process(_ buffer: AVAudioPCMBuffer) {
    converter.withLockUnchecked { converter in
      do {
        if let converter { emit(try converter.convert(buffer)) }
      } catch {
        converter = nil
        frames.finish(throwing: error)
      }
    }
  }

  func finish() {
    converter.withLockUnchecked { converter in
      defer { converter = nil }
      do {
        if let converter { emit(try converter.finish()) }
        frames.finish()
      } catch {
        frames.finish(throwing: error)
      }
    }
  }

  func fail(_ error: any Error) {
    converter.withLockUnchecked { $0 = nil }
    frames.finish(throwing: error)
  }

  private func emit(_ samples: [Float]) {
    guard !samples.isEmpty else { return }
    if case .dropped = frames.yield(samples) {
      frames.finish(throwing: DictationAudioError.captureOverrun)
    }
  }
}
