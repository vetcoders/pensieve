import Accelerate
import Foundation
import Synchronization

#if canImport(NaturalLanguage)
  import NaturalLanguage
#endif

enum AppleNLEmbeddingError: Error, LocalizedError, Equatable, Sendable {
  case unavailable
  case assetsUnavailable
  case emptyInput
  case emptyEmbedding

  var errorDescription: String? {
    switch self {
    case .unavailable:
      "Apple NaturalLanguage embeddings are unavailable on this system."
    case .assetsUnavailable:
      "Apple NaturalLanguage contextual embedding assets are not available locally."
    case .emptyInput:
      "Cannot compute an embedding for empty text."
    case .emptyEmbedding:
      "Apple NaturalLanguage returned an empty or non-finite embedding vector."
    }
  }
}

/// Multilingual on-device embedding provider backed by Apple's `NaturalLanguage` framework on ANE.
///
/// Uses `NLContextualEmbedding` for the `.latin` script (natively covering Polish, English, and
/// 18 other Latin-script languages in a single 512-dimensional vector space with zero GPU/XPC
/// overhead). When contextual assets are not yet downloaded locally, gracefully falls back to
/// `NLEmbedding.sentenceEmbedding(for: .english)` — never blocking on network asset downloads and
/// never running automatically inside XCTest unless explicitly requested.
actor AppleNLEmbeddingProvider: DocumentEmbeddingProviding {
  enum BackendKind: String, Sendable, Equatable {
    case contextualLatin
    case sentenceEnglishFallback
    case custom
  }

  struct AvailabilityProbe: Sendable {
    var isRunningTests: @Sendable () -> Bool
    var contextualModelAvailable: @Sendable () -> (identifier: String, revision: Int)?
    var sentenceFallbackAvailable: @Sendable () -> Int?

    static let system = AvailabilityProbe(
      isRunningTests: { AppSupportLocation.isRunningTests() },
      contextualModelAvailable: {
        #if canImport(NaturalLanguage)
          guard let embedding = AppleNLEmbeddingProvider.resolveLatinContextualEmbedding(),
            embedding.hasAvailableAssets
          else { return nil }
          return (embedding.modelIdentifier, embedding.revision)
        #else
          return nil
        #endif
      },
      sentenceFallbackAvailable: {
        #if canImport(NaturalLanguage)
          guard let embedding = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }
          return embedding.revision
        #else
          return nil
        #endif
      }
    )
  }

  static let defaultModel = "apple-nl-contextual:latin"
  static let contextualMinimumSimilarity: Float = 0.68
  static let sentenceFallbackMinimumSimilarity: Float = 0.40
  static let maxInputScalarCount = 1_400
  static let maxCachedTextUTF8Bytes = 2_048
  static let defaultCacheCapacity = 64
  static let defaultIdleUnloadDelay: Duration = .seconds(60)

  private static let sharedProvider = Mutex<AppleNLEmbeddingProvider?>(nil)

  nonisolated let model: String
  nonisolated let backendKind: BackendKind
  nonisolated let recommendedMinimumSimilarity: Float
  nonisolated var supportsOnDemandRerank: Bool { true }

  private let contextualModelIdentifier: String?
  private let customEmbed: (@Sendable (String) async throws -> [Float])?
  private let cacheCapacity: Int
  private let idleUnloadDelay: Duration

  #if canImport(NaturalLanguage)
    private var contextualEmbedding: NLContextualEmbedding?
    private var isContextualLoaded = false
    private var sentenceEmbedding: NLEmbedding?
  #endif

  /// Bounded LRU cache storing compact Int8-quantized vectors keyed by SHA-256 of normalized text.
  private var quantizedCache: [String: Data] = [:]
  private var cacheOrder: [String] = []
  private var idleUnloadTask: Task<Void, Never>?

  init(
    backendKind: BackendKind,
    model: String,
    contextualModelIdentifier: String? = nil,
    recommendedMinimumSimilarity: Float? = nil,
    cacheCapacity: Int = AppleNLEmbeddingProvider.defaultCacheCapacity,
    idleUnloadDelay: Duration = AppleNLEmbeddingProvider.defaultIdleUnloadDelay,
    customEmbed: (@Sendable (String) async throws -> [Float])? = nil
  ) {
    self.backendKind = backendKind
    self.model = model
    self.contextualModelIdentifier = contextualModelIdentifier
    if let recommendedMinimumSimilarity {
      self.recommendedMinimumSimilarity = recommendedMinimumSimilarity
    } else {
      switch backendKind {
      case .contextualLatin:
        self.recommendedMinimumSimilarity = Self.contextualMinimumSimilarity
      case .sentenceEnglishFallback:
        self.recommendedMinimumSimilarity = Self.sentenceFallbackMinimumSimilarity
      case .custom:
        self.recommendedMinimumSimilarity = 0.25
      }
    }
    self.cacheCapacity = max(0, cacheCapacity)
    self.idleUnloadDelay = idleUnloadDelay
    self.customEmbed = customEmbed
  }

  /// Returns a process-shared Apple NaturalLanguage embedding provider when local assets are ready.
  ///
  /// Returns `nil` inside XCTest unless `allowInTests: true` is passed so unrelated database and
  /// hygiene tests stay fast and deterministic on pure FTS5 without background ANE work.
  static func ifAvailable(allowInTests: Bool = false) -> AppleNLEmbeddingProvider? {
    if allowInTests {
      return make(allowInTests: true, probe: .system)
    }
    if AppSupportLocation.isRunningTests() {
      return nil
    }
    if let cached = sharedProvider.withLock({ $0 }) {
      return cached
    }
    guard let created = make(allowInTests: false, probe: .system) else {
      return nil
    }
    return sharedProvider.withLock { slot in
      if let existing = slot {
        return existing
      }
      slot = created
      return created
    }
  }

  /// Pure factory for creating an isolated provider from an explicit availability probe.
  static func make(
    allowInTests: Bool = false,
    probe: AvailabilityProbe = .system,
    cacheCapacity: Int = defaultCacheCapacity,
    idleUnloadDelay: Duration = defaultIdleUnloadDelay
  ) -> AppleNLEmbeddingProvider? {
    if !allowInTests && probe.isRunningTests() {
      return nil
    }
    if let contextual = probe.contextualModelAvailable() {
      return AppleNLEmbeddingProvider(
        backendKind: .contextualLatin,
        model: "apple-nl-contextual:\(contextual.identifier):r\(contextual.revision)",
        contextualModelIdentifier: contextual.identifier,
        recommendedMinimumSimilarity: contextualMinimumSimilarity,
        cacheCapacity: cacheCapacity,
        idleUnloadDelay: idleUnloadDelay
      )
    }
    if let sentenceRevision = probe.sentenceFallbackAvailable() {
      return AppleNLEmbeddingProvider(
        backendKind: .sentenceEnglishFallback,
        model: "apple-nl-sentence:en:r\(sentenceRevision)",
        contextualModelIdentifier: nil,
        recommendedMinimumSimilarity: sentenceFallbackMinimumSimilarity,
        cacheCapacity: cacheCapacity,
        idleUnloadDelay: idleUnloadDelay
      )
    }
    return nil
  }

  func embed(_ text: String) async throws -> [Float] {
    try Task.checkCancellation()
    let prepared = Self.prepareInput(text)
    guard !prepared.isEmpty else {
      throw AppleNLEmbeddingError.emptyInput
    }

    let cacheKey: String? =
      cacheCapacity > 0 && prepared.utf8.count <= Self.maxCachedTextUTF8Bytes
      ? SemanticChunkIndex.sha256Hex(prepared)
      : nil
    if let cacheKey, let cachedData = quantizedCache[cacheKey],
      let decoded = SemanticChunkIndex.decode(cachedData),
      SemanticChunkIndex.Vector(decoded) != nil
    {
      touchCacheKey(cacheKey)
      return decoded
    }

    let vector: [Float]
    switch backendKind {
    case .custom:
      guard let customEmbed else { throw AppleNLEmbeddingError.unavailable }
      vector = try await customEmbed(prepared)
    case .contextualLatin:
      vector = try embedContextual(prepared)
    case .sentenceEnglishFallback:
      vector = try embedSentenceFallback(prepared)
    }

    try Task.checkCancellation()
    guard SemanticChunkIndex.Vector(vector) != nil else {
      throw AppleNLEmbeddingError.emptyEmbedding
    }

    if let cacheKey {
      storeInCache(key: cacheKey, vector: vector)
    }
    return vector
  }

  /// Releases loaded NaturalLanguage model weights immediately to reclaim memory.
  func unload() {
    idleUnloadTask?.cancel()
    idleUnloadTask = nil
    #if canImport(NaturalLanguage)
      if isContextualLoaded {
        contextualEmbedding?.unload()
        isContextualLoaded = false
      }
      sentenceEmbedding = nil
    #endif
  }

  /// Number of compact Int8 vectors currently held in the actor's bounded LRU cache.
  var cachedEntryCount: Int {
    quantizedCache.count
  }

  #if canImport(NaturalLanguage)
    private static func resolveLatinContextualEmbedding() -> NLContextualEmbedding? {
      if let latin = NLContextualEmbedding(script: .latin) {
        return latin
      }
      let candidates = NLContextualEmbedding.contextualEmbeddings(forValues: [
        .scripts: [NLScript.latin.rawValue]
      ])
      if let latest = candidates.max(by: { $0.revision < $1.revision }) {
        return latest
      }
      return NLContextualEmbedding(language: .polish)
        ?? NLContextualEmbedding(language: .english)
    }
  #endif

  private func embedContextual(_ text: String) throws -> [Float] {
    #if canImport(NaturalLanguage)
      let embedding: NLContextualEmbedding
      if let existing = contextualEmbedding {
        embedding = existing
      } else {
        let resolved: NLContextualEmbedding?
        if let contextualModelIdentifier {
          resolved =
            NLContextualEmbedding(modelIdentifier: contextualModelIdentifier)
            ?? Self.resolveLatinContextualEmbedding()
        } else {
          resolved = Self.resolveLatinContextualEmbedding()
        }
        guard let resolved else { throw AppleNLEmbeddingError.unavailable }
        contextualEmbedding = resolved
        embedding = resolved
      }

      guard embedding.hasAvailableAssets else {
        throw AppleNLEmbeddingError.assetsUnavailable
      }
      if !isContextualLoaded {
        try embedding.load()
        isContextualLoaded = true
      }

      let result = try embedding.embeddingResult(for: text, language: nil)
      scheduleIdleUnload()
      guard
        let pooled = Self.meanPoolNormalizedTokenVectors(
          from: result, dimension: embedding.dimension)
      else {
        throw AppleNLEmbeddingError.emptyEmbedding
      }
      return pooled
    #else
      throw AppleNLEmbeddingError.unavailable
    #endif
  }

  private func embedSentenceFallback(_ text: String) throws -> [Float] {
    #if canImport(NaturalLanguage)
      let embedding: NLEmbedding
      if let existing = sentenceEmbedding {
        embedding = existing
      } else {
        guard let loaded = NLEmbedding.sentenceEmbedding(for: .english) else {
          throw AppleNLEmbeddingError.unavailable
        }
        sentenceEmbedding = loaded
        embedding = loaded
      }

      guard let raw = embedding.vector(for: text), !raw.isEmpty else {
        throw AppleNLEmbeddingError.emptyEmbedding
      }
      var values = raw.map(Float.init)
      guard values.allSatisfy(\.isFinite) else {
        throw AppleNLEmbeddingError.emptyEmbedding
      }
      var squaredNorm: Float = 0
      vDSP_dotpr(values, 1, values, 1, &squaredNorm, vDSP_Length(values.count))
      guard squaredNorm.isFinite, squaredNorm > 0 else {
        throw AppleNLEmbeddingError.emptyEmbedding
      }
      var normalized = [Float](repeating: 0, count: values.count)
      var invNorm = 1.0 / sqrt(squaredNorm)
      vDSP_vsmul(values, 1, &invNorm, &normalized, 1, vDSP_Length(values.count))
      values.removeAll(keepingCapacity: false)
      scheduleIdleUnload()
      return normalized
    #else
      throw AppleNLEmbeddingError.unavailable
    #endif
  }

  #if canImport(NaturalLanguage)
    private static func meanPoolNormalizedTokenVectors(
      from result: NLContextualEmbeddingResult,
      dimension: Int
    ) -> [Float]? {
      guard dimension > 0 else { return nil }
      let string = result.string
      guard !string.isEmpty else { return nil }

      var sum = [Double](repeating: 0, count: dimension)
      var tokenCount = 0
      result.enumerateTokenVectors(in: string.startIndex..<string.endIndex) { tokenVector, _ in
        guard tokenVector.count == dimension else { return true }
        var squaredNorm = 0.0
        for value in tokenVector {
          guard value.isFinite else { return true }
          squaredNorm += value * value
        }
        guard squaredNorm > 0 else { return true }
        let invNorm = 1.0 / sqrt(squaredNorm)
        for index in 0..<dimension {
          sum[index] += tokenVector[index] * invNorm
        }
        tokenCount += 1
        return true
      }
      guard tokenCount > 0 else { return nil }

      let invCount = 1.0 / Double(tokenCount)
      var pooled = [Float](repeating: 0, count: dimension)
      for index in 0..<dimension {
        pooled[index] = Float(sum[index] * invCount)
      }
      var finalSquaredNorm: Float = 0
      vDSP_dotpr(pooled, 1, pooled, 1, &finalSquaredNorm, vDSP_Length(dimension))
      guard finalSquaredNorm.isFinite, finalSquaredNorm > 0 else { return nil }
      var normalized = [Float](repeating: 0, count: dimension)
      var invFinalNorm = 1.0 / sqrt(finalSquaredNorm)
      vDSP_vsmul(pooled, 1, &invFinalNorm, &normalized, 1, vDSP_Length(dimension))
      return normalized
    }
  #endif

  private func scheduleIdleUnload() {
    idleUnloadTask?.cancel()
    guard idleUnloadDelay > .zero else { return }
    let delay = idleUnloadDelay
    idleUnloadTask = Task { [weak self] in
      do {
        try await Task.sleep(for: delay)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await self?.unload()
    }
  }

  private func touchCacheKey(_ key: String) {
    if let existingIndex = cacheOrder.firstIndex(of: key) {
      cacheOrder.remove(at: existingIndex)
    }
    cacheOrder.append(key)
  }

  private func storeInCache(key: String, vector: [Float]) {
    guard cacheCapacity > 0 else { return }
    let encoded = SemanticChunkIndex.encodeQuantizedInt8(vector)
    guard !encoded.isEmpty else { return }
    if quantizedCache[key] == nil, cacheOrder.count >= cacheCapacity {
      let evicted = cacheOrder.removeFirst()
      quantizedCache.removeValue(forKey: evicted)
    }
    quantizedCache[key] = encoded
    touchCacheKey(key)
  }

  /// Normalizes whitespace and caps input length on a word boundary so contextual ANE inference
  /// stays fast and deterministic even on long markdown inputs.
  nonisolated static func prepareInput(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let scalars = trimmed.unicodeScalars
    if scalars.count <= maxInputScalarCount {
      return trimmed
    }
    var end =
      scalars.index(scalars.startIndex, offsetBy: maxInputScalarCount, limitedBy: scalars.endIndex)
      ?? scalars.endIndex
    let floor =
      scalars.index(
        scalars.startIndex, offsetBy: max(1, maxInputScalarCount - 200), limitedBy: end)
      ?? scalars.startIndex
    if let boundary = scalars[floor..<end].lastIndex(where: { $0.properties.isWhitespace }) {
      end = boundary
    }
    return String(scalars[scalars.startIndex..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
