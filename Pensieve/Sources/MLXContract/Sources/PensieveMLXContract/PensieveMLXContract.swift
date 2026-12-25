import Foundation

public enum MLXResidency: String, Codable, Sendable {
  case keepWarm = "keep-warm"
  case evictAfter = "evict-after"
}

public enum MLXPriority: String, Codable, Sendable {
  case audio, text
}

public enum MLXTranscriptionLanguage: String, CaseIterable, Codable, Sendable {
  case auto = "auto"
  case polish = "pl-PL"
  case english = "en-US"

  /// Whisper ISO 639-1 code. `nil` asks the engine to detect the language.
  public var whisperCode: String? {
    switch self {
    case .auto: nil
    case .polish: "pl"
    case .english: "en"
    }
  }

  /// Tag carried on a transcription event.
  /// An explicit selection stays put. Auto maps a detected Whisper code, and
  /// anything other than Polish or English stays `.auto`.
  public func tag(detected code: String?) -> MLXTranscriptionLanguage {
    guard self == .auto else { return self }
    switch code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "pl", "polish": return .polish
    case "en", "english": return .english
    default: return .auto
    }
  }
}

public enum MLXOperation: Codable, Sendable {
  case transcribe(pcm16kMono: [Float], language: MLXTranscriptionLanguage, hotwords: [String])
  case generate(prompt: String, images: [Data], maxTokens: Int, jsonSchema: String? = nil)
  case embed(text: String)
  case detectSpeech(pcm16kMono: [Float])
  case synthesize(text: String, voice: String, language: String)
  case ping

  public var priority: MLXPriority {
    switch self {
    case .transcribe, .detectSpeech: .audio
    case .generate, .embed, .synthesize, .ping: .text
    }
  }
}

public struct MLXRequest: Codable, Sendable {
  public let operation: MLXOperation
  public let model: String
  public let residencyHint: MLXResidency

  enum CodingKeys: String, CodingKey {
    case operation, model
    case residencyHint = "residency_hint"
  }

  public init(operation: MLXOperation, model: String, residencyHint: MLXResidency = .keepWarm) {
    self.operation = operation
    self.model = model
    self.residencyHint = residencyHint
  }
}

public struct MLXWord: Codable, Sendable, Equatable {
  public let text: String
  public let start: Double
  public let end: Double

  public init(text: String, start: Double, end: Double) {
    self.text = text
    self.start = start
    self.end = end
  }
}

public enum MLXEvent: Codable, Sendable {
  case pid(Int32)
  case text(String)
  case transcription(text: String, language: MLXTranscriptionLanguage, words: [MLXWord])
  case embedding([Float])
  case speechRanges([Range<Double>])
  case pcm(samples: [Float], sampleRate: Int)
  case finished
  case failed(MLXServiceError)
}

public enum MLXServiceError: String, Codable, LocalizedError, Sendable {
  case invalidRequest, interrupted, modelUnavailable, inferenceFailed, preempted, memoryPressure

  public var errorDescription: String? {
    switch self {
    case .invalidRequest: "Invalid request to Pensieve’s on-device AI service."
    case .interrupted: "The on-device AI service disconnected. Retry to reconnect."
    case .modelUnavailable: "The on-device model could not be opened."
    case .inferenceFailed: "The on-device model could not complete the request."
    case .preempted: "Local text generation stopped to give dictation priority."
    case .memoryPressure: "The on-device AI service could not continue under memory pressure."
    }
  }
}

@objc public protocol PensieveMLXServiceProtocol {
  func submit(_ payload: Data)
  func cancel()
}

@objc public protocol PensieveMLXEventsProtocol {
  func deliver(_ payload: Data)
}

public protocol OnDeviceMLXSessionProtocol: Sendable {
  func events(for request: MLXRequest) -> AsyncThrowingStream<MLXEvent, any Error>
}

public struct PensieveMLXClient: OnDeviceMLXSessionProtocol {
  public static let serviceName = "io.vetcoders.pensieve.mlx"

  private static let cachedBundledServiceAvailable: Bool = {
    guard #available(macOS 26.2, *) else { return false }
    let service = Bundle.main.bundleURL.appendingPathComponent(
      "Contents/XPCServices/PensieveMLXService.xpc")
    return FileManager.default.fileExists(atPath: service.path)
  }()

  public static var bundledServiceAvailable: Bool {
    cachedBundledServiceAvailable
  }

  public init() {}

  public func events(for request: MLXRequest) -> AsyncThrowingStream<MLXEvent, any Error> {
    AsyncThrowingStream { continuation in
      let connection = NSXPCConnection(serviceName: Self.serviceName)
      connection.remoteObjectInterface = NSXPCInterface(with: PensieveMLXServiceProtocol.self)
      connection.exportedInterface = NSXPCInterface(with: PensieveMLXEventsProtocol.self)
      connection.exportedObject = EventReceiver(continuation: continuation)
      connection.invalidationHandler = {
        continuation.finish(throwing: MLXServiceError.interrupted)
      }
      connection.interruptionHandler = {
        continuation.finish(throwing: MLXServiceError.interrupted)
      }
      let lifetime = ConnectionLifetime(connection)
      continuation.onTermination = { termination in
        if case .cancelled = termination { lifetime.cancel() }
        lifetime.invalidate()
      }
      connection.activate()
      do {
        let payload = try PropertyListEncoder().encode(request)
        guard
          let service = connection.remoteObjectProxyWithErrorHandler({ _ in
            continuation.finish(throwing: MLXServiceError.interrupted)
          }) as? PensieveMLXServiceProtocol
        else {
          continuation.finish(throwing: MLXServiceError.interrupted)
          return
        }
        service.submit(payload)
      } catch {
        continuation.finish(throwing: error)
      }
    }
  }
}

private final class EventReceiver: NSObject, PensieveMLXEventsProtocol {
  let continuation: AsyncThrowingStream<MLXEvent, any Error>.Continuation

  init(continuation: AsyncThrowingStream<MLXEvent, any Error>.Continuation) {
    self.continuation = continuation
  }

  func deliver(_ payload: Data) {
    do {
      switch try PropertyListDecoder().decode(MLXEvent.self, from: payload) {
      case .finished:
        continuation.finish()
      case .failed(let error):
        continuation.finish(throwing: error)
      case let event:
        continuation.yield(event)
      }
    } catch {
      continuation.finish(throwing: error)
    }
  }
}

// The interface and handlers are installed before publication. Foundation
// permits proxy calls and invalidation from arbitrary threads.
private final class ConnectionLifetime: @unchecked Sendable {
  private let connection: NSXPCConnection

  init(_ connection: NSXPCConnection) { self.connection = connection }

  func cancel() {
    (connection.remoteObjectProxy as? PensieveMLXServiceProtocol)?.cancel()
  }

  func invalidate() { connection.invalidate() }
}
