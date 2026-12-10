import AVFoundation
import Foundation

public enum DictationAudioError: LocalizedError {
  case unsupportedFormat, conversion, captureOverrun, emptyResult

  public var errorDescription: String? {
    switch self {
    case .unsupportedFormat: "The audio input format is unavailable."
    case .conversion: "The audio could not be converted to 16 kHz mono PCM."
    case .captureOverrun: "Dictation could not keep up with the incoming audio."
    case .emptyResult: "No speech was transcribed."
    }
  }
}

/// One converter per source. Only its owning audio callback or file reader uses it.
public final class DictationPCMConverter {
  public static let sampleRate = 16_000

  private let converter: AVAudioConverter
  private let output: AVAudioPCMBuffer
  private let sourceRate: Double
  private var inputFrames = 0
  private var outputFrames = 0

  public init(source: AVAudioFormat) throws {
    guard source.sampleRate > 0, source.channelCount > 0,
      let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.sampleRate),
        channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: source, to: format),
      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
    else { throw DictationAudioError.unsupportedFormat }
    converter.primeMethod = .none
    self.converter = converter
    self.output = output
    sourceRate = source.sampleRate
  }

  /// Pull at most the packet count requested by the converter. AVAudioConverter
  /// may ask for several smaller buffers before filling one output buffer.
  public func convert(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
    guard buffer.frameLength > 0 else { return [] }
    let input = try ConverterInput(buffer: buffer)
    inputFrames += Int(buffer.frameLength)
    let samples = try drain { requested, status in
      input.next(requested, status: status)
    }
    return trimConverterPadding(samples)
  }

  public func finish() throws -> [Float] {
    let samples = try drain { _, status in
      status.pointee = .endOfStream
      return nil
    }
    return trimConverterPadding(samples)
  }

  private func trimConverterPadding(_ samples: [Float]) -> [Float] {
    let sourceDuration = Double(inputFrames) / sourceRate
    let expectedFrames = Int((sourceDuration * Double(Self.sampleRate)).rounded())
    let count = min(samples.count, max(expectedFrames - outputFrames, 0))
    outputFrames += count
    return count == samples.count ? samples : Array(samples.prefix(count))
  }

  private func drain(_ input: @escaping AVAudioConverterInputBlock) throws -> [Float] {
    var samples: [Float] = []
    while true {
      var failure: NSError?
      let status = converter.convert(to: output, error: &failure, withInputFrom: input)
      if let failure { throw failure }
      guard status != .error, let channel = output.floatChannelData?[0] else {
        throw DictationAudioError.conversion
      }
      samples.append(
        contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
      switch status {
      case .haveData: continue
      case .inputRanDry, .endOfStream: return samples
      case .error: throw DictationAudioError.conversion
      @unknown default: throw DictationAudioError.conversion
      }
    }
  }
}

/// AVAudioConverter requests input during conversion. The source buffer is
/// borrowed for that call, and the lock serializes reads and cursor updates
/// behind the SDK's Sendable input callback.
private final class ConverterInput: @unchecked Sendable {
  private let buffer: AVAudioPCMBuffer
  private let slice: AVAudioPCMBuffer
  private let lock = NSLock()
  private var cursor: AVAudioFrameCount = 0

  init(buffer: AVAudioPCMBuffer) throws {
    guard
      let slice = AVAudioPCMBuffer(
        pcmFormat: buffer.format, frameCapacity: buffer.frameLength)
    else { throw DictationAudioError.conversion }
    self.buffer = buffer
    self.slice = slice
  }

  func next(
    _ requested: AVAudioPacketCount, status: UnsafeMutablePointer<AVAudioConverterInputStatus>
  ) -> AVAudioBuffer? {
    lock.withLock {
      let length = min(requested, buffer.frameLength - cursor)
      guard length > 0 else {
        status.pointee = .noDataNow
        return nil
      }
      slice.frameLength = length
      let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
      let target = UnsafeMutableAudioBufferListPointer(slice.mutableAudioBufferList)
      let stride = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
      for index in source.indices {
        guard let from = source[index].mData, let to = target[index].mData else {
          status.pointee = .noDataNow
          return nil
        }
        to.copyMemory(
          from: from.advanced(by: Int(cursor) * stride), byteCount: Int(length) * stride)
      }
      cursor += length
      status.pointee = .haveData
      return slice
    }
  }
}
