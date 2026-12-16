import Foundation
import PensieveMLXContract

protocol DocumentEmbeddingProviding: Sendable {
  /// Identifier of the vector space. Changing models invalidates the stored ranking.
  var model: String { get }

  /// Minimum cosine similarity required for a cached chunk to qualify as a semantic hit
  /// in this provider's vector space.
  var recommendedMinimumSimilarity: Float { get }

  /// Whether `hybridSearchInBackground` may run bounded on-demand reranking of top lexical
  /// candidates when no cached chunk vectors match yet.
  var supportsOnDemandRerank: Bool { get }

  func embed(_ text: String) async throws -> [Float]
}

extension DocumentEmbeddingProviding {
  var model: String { AppleNLEmbeddingProvider.defaultModel }
  var recommendedMinimumSimilarity: Float { 0.25 }
  var supportsOnDemandRerank: Bool { false }
}

/// Explicit opt-in embedding adapter backed by `PensieveMLXService.xpc`.
///
/// Never wired by default for background backfill or `workspace_search`: Pensieve's default
/// semantic engine is `AppleNLEmbeddingProvider` on ANE so the single-slot MLX GPU XPC process
/// stays clear for Whisper dictation, Kokoro synthesis, and explicit on-device Ask.
struct DefaultMLXEmbeddingProvider: DocumentEmbeddingProviding {
  static let defaultModel = "BAAI/bge-small-en-v1.5"
  static let legacyPurgedModels: [String] = [defaultModel]

  let model: String
  private let session: any OnDeviceMLXSessionProtocol

  init(
    session: any OnDeviceMLXSessionProtocol = PensieveMLXClient(),
    model: String = ProcessInfo.processInfo.environment["PENSIEVE_EMBEDDING_MODEL"]
      ?? Self.defaultModel
  ) {
    self.session = session
    self.model = model
  }

  static func ifAvailable() -> Self? {
    PensieveMLXClient.bundledServiceAvailable ? Self() : nil
  }

  func embed(_ text: String) async throws -> [Float] {
    if session is PensieveMLXClient, !PensieveMLXClient.bundledServiceAvailable {
      throw MLXServiceError.modelUnavailable
    }
    let request = MLXRequest(operation: .embed(text: text), model: model)
    var embedding: [Float]?
    events: for try await event in session.events(for: request) {
      switch event {
      case .embedding(let vector):
        embedding = vector
      case .failed(let error):
        throw error
      case .finished:
        break events
      default:
        break
      }
    }
    try Task.checkCancellation()
    guard let embedding else { throw MLXServiceError.inferenceFailed }
    return embedding
  }
}
