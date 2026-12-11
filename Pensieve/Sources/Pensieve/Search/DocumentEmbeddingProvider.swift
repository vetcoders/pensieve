import Foundation
import PensieveMLXContract

protocol DocumentEmbeddingProviding: Sendable {
  /// Identifier of the vector space. Changing models invalidates the stored ranking.
  var model: String { get }
  func embed(_ text: String) async throws -> [Float]
}

extension DocumentEmbeddingProviding {
  var model: String { DefaultMLXEmbeddingProvider.defaultModel }
}

struct DefaultMLXEmbeddingProvider: DocumentEmbeddingProviding {
  static let defaultModel = "BAAI/bge-small-en-v1.5"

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
