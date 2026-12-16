import Accelerate
import CryptoKit
import Foundation
import GRDB
import PensieveMLXContract
import Synchronization

enum SemanticChunkIndex {
  struct BackfillBudget: Sendable, Equatable {
    static let defaultMaxChunkTableBytes: Int64 = 64 * 1024 * 1024
    static let defaultMaxWorkspaceDocuments = 5_000

    var maxDocumentsPerPass: Int
    var maxChunksPerPass: Int
    var maxDocumentBytes: Int
    var maxChunksPerDocument: Int
    var maxQueueFetchCount: Int
    var batchDocumentSize: Int
    var interBatchDelay: Duration
    var interChunkDelay: Duration
    var thermalPauseDuration: Duration
    var maxThermalRetries: Int
    var lowPowerDelayMultiplier: Int
    var maxChunkTableBytes: Int64
    var maxWorkspaceDocuments: Int

    init(
      maxDocumentsPerPass: Int,
      maxChunksPerPass: Int,
      maxDocumentBytes: Int,
      maxChunksPerDocument: Int,
      maxQueueFetchCount: Int,
      batchDocumentSize: Int,
      interBatchDelay: Duration,
      interChunkDelay: Duration,
      thermalPauseDuration: Duration,
      maxThermalRetries: Int,
      lowPowerDelayMultiplier: Int,
      maxChunkTableBytes: Int64 = BackfillBudget.defaultMaxChunkTableBytes,
      maxWorkspaceDocuments: Int = BackfillBudget.defaultMaxWorkspaceDocuments
    ) {
      self.maxDocumentsPerPass = maxDocumentsPerPass
      self.maxChunksPerPass = maxChunksPerPass
      self.maxDocumentBytes = maxDocumentBytes
      self.maxChunksPerDocument = maxChunksPerDocument
      self.maxQueueFetchCount = maxQueueFetchCount
      self.batchDocumentSize = batchDocumentSize
      self.interBatchDelay = interBatchDelay
      self.interChunkDelay = interChunkDelay
      self.thermalPauseDuration = thermalPauseDuration
      self.maxThermalRetries = maxThermalRetries
      self.lowPowerDelayMultiplier = lowPowerDelayMultiplier
      self.maxChunkTableBytes = maxChunkTableBytes
      self.maxWorkspaceDocuments = maxWorkspaceDocuments
    }

    static let `default` = BackfillBudget(
      maxDocumentsPerPass: 24,
      maxChunksPerPass: 128,
      maxDocumentBytes: 256 * 1024,
      maxChunksPerDocument: 64,
      maxQueueFetchCount: 200,
      batchDocumentSize: 4,
      interBatchDelay: .milliseconds(250),
      interChunkDelay: .milliseconds(25),
      thermalPauseDuration: .seconds(5),
      maxThermalRetries: 1,
      lowPowerDelayMultiplier: 4,
      maxChunkTableBytes: defaultMaxChunkTableBytes,
      maxWorkspaceDocuments: defaultMaxWorkspaceDocuments
    )
  }

  struct ThermalEnvironment: Sendable {
    var thermalState: @Sendable () -> ProcessInfo.ThermalState
    var isLowPowerModeEnabled: @Sendable () -> Bool

    static let system = ThermalEnvironment(
      thermalState: { ProcessInfo.processInfo.thermalState },
      isLowPowerModeEnabled: { ProcessInfo.processInfo.isLowPowerModeEnabled }
    )
  }

  struct BackfillReport: Sendable, Equatable {
    var processedDocuments: Int = 0
    var embeddedChunks: Int = 0
    var skippedOversized: Int = 0
    var skippedEmpty: Int = 0
    var skippedUnchanged: Int = 0
    var failedDocuments: Int = 0
    var evictedChunksForBudget: Int = 0
    var stoppedForThermalState: Bool = false
    var stoppedForBudget: Bool = false
    var stoppedForStorageBudget: Bool = false
    var stoppedForWorkspaceSizeLimit: Bool = false
    var stoppedForConcurrency: Bool = false
  }

  struct StorageBudgetReport: Sendable, Equatable {
    var bytesBefore: Int64 = 0
    var bytesAfter: Int64 = 0
    var evictedChunkRows: Int = 0
    var prunedInactiveWorkspaces: Int = 0
    var prunedActiveDocuments: Int = 0
  }

  /// Process-wide single-flight guard keyed by `DatabasePool` identity so overlapping
  /// backfill calls can never run two parallel MLX XPC embedding streams against one DB.
  private static let activeBackfillPools = Mutex<Set<ObjectIdentifier>>([])

  private enum EmbeddingStatus {
    static let indexed = "indexed"
    static let skippedOversized = "skipped_oversized"
    static let skippedEmpty = "skipped_empty"
    static let failed = "failed"
  }

  private enum UpdateOutcome: Equatable {
    case indexed(embeddedChunks: Int)
    case skippedUnchanged
    case skippedEmpty
    case skippedOversized
  }

  struct Chunk: Sendable {
    let text: String
    let hash: String

    init(text: String) {
      self.text = text
      self.hash = SemanticChunkIndex.sha256Hex(text)
    }
  }

  static func sha256Hex(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// Prefer headings and paragraphs, using word boundaries inside long paragraphs.
  /// At most 1,400 scalars per chunk also bounds UTF-8 to 5,600 bytes, including
  /// pathological graphemes with thousands of combining marks.
  static func chunks(in markdown: String) -> [Chunk] {
    let target = 1200
    let maximum = 1400
    var chunks: [Chunk] = []
    var paragraph: [String] = []
    var pending = ""
    var pendingCount = 0

    func flushChunk() {
      if !pending.isEmpty { chunks.append(Chunk(text: pending)) }
      pending = ""
      pendingCount = 0
    }

    func appendParagraph() {
      let text = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      paragraph.removeAll(keepingCapacity: true)
      let scalars = text.unicodeScalars
      var start = scalars.startIndex
      while start < scalars.endIndex {
        var end =
          scalars.index(start, offsetBy: maximum, limitedBy: scalars.endIndex)
          ?? scalars.endIndex
        if end < scalars.endIndex {
          let floor = scalars.index(start, offsetBy: 1000)
          if let boundary = scalars[floor..<end].lastIndex(where: { $0.properties.isWhitespace }) {
            end = scalars.index(after: boundary)
          }
        }
        let piece = String(scalars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        start = end
        guard !piece.isEmpty else { continue }
        let count = piece.unicodeScalars.count
        if pendingCount + 2 + count > target { flushChunk() }
        if !pending.isEmpty { pending += "\n\n" }
        pending += piece
        pendingCount = pending.unicodeScalars.count
      }
    }

    for line in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty {
        appendParagraph()
        continue
      }
      let hashes = trimmed.prefix(while: { $0 == "#" })
      if (1...6).contains(hashes.count),
        trimmed.dropFirst(hashes.count).first?.isWhitespace ?? true
      {
        appendParagraph()
        flushChunk()
      }
      paragraph.append(String(line))
    }
    appendParagraph()
    flushChunk()
    return chunks
  }

  private static let quantizedInt8Magic: [UInt8] = [0x50, 0x4E, 0x51, 0x38]  // "PNQ8"
  private static let quantizedInt8HeaderBytes = 12  // 4B magic + 4B dim + 4B scale

  static func isQuantizedInt8(_ data: Data) -> Bool {
    guard data.count >= quantizedInt8HeaderBytes else { return false }
    return data.withUnsafeBytes { bytes in
      bytes[0] == quantizedInt8Magic[0]
        && bytes[1] == quantizedInt8Magic[1]
        && bytes[2] == quantizedInt8Magic[2]
        && bytes[3] == quantizedInt8Magic[3]
    }
  }

  static func encode(_ values: [Float]) -> Data {
    values.map { $0.bitPattern.littleEndian }.withUnsafeBytes { Data($0) }
  }

  /// Symmetric Int8 scalar quantization (`"PNQ8"` + dim + Float32 scale + Int8 payload).
  /// Shrinks embedding blobs ~4x vs Float32 while keeping >99.9% cosine similarity accuracy.
  static func encodeQuantizedInt8(_ values: [Float]) -> Data {
    guard !values.isEmpty, values.allSatisfy(\.isFinite) else { return Data() }
    var maxAbs: Float = 0
    vDSP_maxmgv(values, 1, &maxAbs, vDSP_Length(values.count))
    let scale: Float = maxAbs > 0 ? maxAbs / 127.0 : 0
    let invScale: Float = scale > 0 ? 127.0 / maxAbs : 0

    var data = Data()
    data.reserveCapacity(quantizedInt8HeaderBytes + values.count)
    data.append(contentsOf: quantizedInt8Magic)
    var dimLE = UInt32(values.count).littleEndian
    withUnsafeBytes(of: &dimLE) { data.append(contentsOf: $0) }
    var scaleLE = scale.bitPattern.littleEndian
    withUnsafeBytes(of: &scaleLE) { data.append(contentsOf: $0) }

    for value in values {
      if invScale == 0 {
        data.append(0)
      } else {
        let rounded = Int((value * invScale).rounded())
        let clamped = Int8(clamping: max(-127, min(127, rounded)))
        data.append(UInt8(bitPattern: clamped))
      }
    }
    return data
  }

  static func decode(_ data: Data) -> [Float]? {
    if isQuantizedInt8(data) {
      return decodeQuantizedInt8(data)
    }
    let stride = MemoryLayout<UInt32>.stride
    guard !data.isEmpty, data.count.isMultiple(of: stride) else { return nil }
    return data.withUnsafeBytes { bytes in
      Swift.stride(from: 0, to: bytes.count, by: stride).map { offset in
        let word = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        return Float(bitPattern: UInt32(littleEndian: word))
      }
    }
  }

  private static func decodeQuantizedInt8(_ data: Data) -> [Float]? {
    guard data.count >= quantizedInt8HeaderBytes else { return nil }
    return data.withUnsafeBytes { bytes -> [Float]? in
      let dimWord = bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
      let dimension = Int(UInt32(littleEndian: dimWord))
      guard dimension > 0, data.count == quantizedInt8HeaderBytes + dimension else { return nil }
      let scaleWord = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
      let scale = Float(bitPattern: UInt32(littleEndian: scaleWord))
      guard scale.isFinite, scale >= 0 else { return nil }
      if scale == 0 {
        return [Float](repeating: 0, count: dimension)
      }
      var result = [Float](repeating: 0, count: dimension)
      for index in 0..<dimension {
        let quantized = Int8(bitPattern: bytes[quantizedInt8HeaderBytes + index])
        result[index] = Float(quantized) * scale
      }
      return result
    }
  }

  struct Vector: Sendable {
    private let values: [Float]
    private let norm: Float

    init?(_ input: [Float]) {
      guard !input.isEmpty, input.allSatisfy(\.isFinite) else { return nil }
      let length = vDSP_Length(input.count)
      var scale: Float = 0
      vDSP_maxmgv(input, 1, &scale, length)
      guard scale > 0 else { return nil }

      // Scaling first avoids overflow/underflow when squaring raw Float32 input.
      let scaled = input.map { $0 / scale }
      var square: Float = 0
      vDSP_dotpr(scaled, 1, scaled, 1, &square, length)
      guard square.isFinite, square > 0 else { return nil }
      values = scaled
      norm = sqrt(square)
    }

    func cosine(with other: Self) -> Float? {
      guard values.count == other.values.count else { return nil }
      var dot: Float = 0
      vDSP_dotpr(values, 1, other.values, 1, &dot, vDSP_Length(values.count))
      return min(1, max(-1, dot / (norm * other.norm)))
    }
  }

  private struct ExistingChunk: Sendable {
    let hash: String
    let embedding: Data?
  }

  private enum Failure: Error { case invalidEmbedding }

  static func update(
    workspaceID: String, path: String, markdown: String,
    provider: any DocumentEmbeddingProviding, pool: DatabasePool,
    checkWrite: @escaping @Sendable () throws -> Void
  ) async throws {
    _ = try await updateDocument(
      workspaceID: workspaceID,
      path: path,
      markdown: markdown,
      provider: provider,
      pool: pool,
      budget: .default,
      interChunkDelay: .zero,
      remainingChunkBudget: nil,
      checkWrite: checkWrite
    )
  }

  private static func updateDocument(
    workspaceID: String,
    path: String,
    markdown: String,
    provider: any DocumentEmbeddingProviding,
    pool: DatabasePool,
    budget: BackfillBudget,
    interChunkDelay: Duration,
    remainingChunkBudget: Int?,
    checkWrite: @escaping @Sendable () throws -> Void
  ) async throws -> UpdateOutcome {
    let model = provider.model
    let contentHash = sha256Hex(markdown)
    let snapshot = try await pool.read {
      db -> (id: Int64, mtime: Int, existing: [Int: ExistingChunk], stateMatched: Bool)? in
      guard
        let docRow = try Row.fetchOne(
          db,
          sql:
            "SELECT id, mtime FROM documents WHERE workspace_id = ? AND path = ? AND body = ?",
          arguments: [workspaceID, path, markdown])
      else { return nil }
      let id: Int64 = docRow["id"]
      let mtime: Int = docRow["mtime"]
      let stateRow = try Row.fetchOne(
        db,
        sql: """
          SELECT embedding_model, content_hash, status FROM document_embedding_state
          WHERE document_id = ?
          """,
        arguments: [id])
      let stateMatched =
        stateRow.map { row in
          let storedModel: String = row["embedding_model"]
          let storedHash: String? = row["content_hash"]
          let storedStatus: String = row["status"]
          return storedModel == model && storedHash == contentHash
            && storedStatus == EmbeddingStatus.indexed
        } ?? false
      let rows = try Row.fetchCursor(
        db,
        sql: """
          SELECT chunk_index, chunk_hash, embedding FROM document_chunks
          WHERE document_id = ? AND embedding_model = ?
          """,
        arguments: [id, model])
      var existing: [Int: ExistingChunk] = [:]
      while let row = try rows.next() {
        existing[row["chunk_index"]] = ExistingChunk(
          hash: row["chunk_hash"], embedding: row["embedding"])
      }
      return (id, mtime, existing, stateMatched)
    }
    guard let (id, docMtime, existing, stateMatched) = snapshot else { return .skippedUnchanged }

    if markdown.utf8.count > budget.maxDocumentBytes {
      try await recordDocumentState(
        documentID: id,
        workspaceID: workspaceID,
        path: path,
        markdown: markdown,
        model: model,
        contentHash: "oversized:\(markdown.utf8.count)",
        documentMtime: docMtime,
        status: EmbeddingStatus.skippedOversized,
        clearChunks: true,
        pool: pool,
        checkWrite: checkWrite
      )
      return .skippedOversized
    }

    let chunks = chunks(in: markdown)
    if chunks.isEmpty {
      try await recordDocumentState(
        documentID: id,
        workspaceID: workspaceID,
        path: path,
        markdown: markdown,
        model: model,
        contentHash: contentHash,
        documentMtime: docMtime,
        status: EmbeddingStatus.skippedEmpty,
        clearChunks: true,
        pool: pool,
        checkWrite: checkWrite
      )
      return .skippedEmpty
    }

    if chunks.count > budget.maxChunksPerDocument {
      try await recordDocumentState(
        documentID: id,
        workspaceID: workspaceID,
        path: path,
        markdown: markdown,
        model: model,
        contentHash: "chunks:\(chunks.count)",
        documentMtime: docMtime,
        status: EmbeddingStatus.skippedOversized,
        clearChunks: true,
        pool: pool,
        checkWrite: checkWrite
      )
      return .skippedOversized
    }

    if stateMatched && existing.count == chunks.count
      && chunks.enumerated().allSatisfy({ idx, chunk in
        existing[idx]?.hash == chunk.hash && existing[idx]?.embedding != nil
      })
    {
      return .skippedUnchanged
    }

    var rows: [(index: Int, chunk: Chunk, embedding: Data)] = []
    var embeddedCount = 0
    var hitChunkBudget = false
    for (index, chunk) in chunks.enumerated() {
      try Task.checkCancellation()
      try checkWrite()
      if let stored = existing[index], stored.hash == chunk.hash,
        let embedding = stored.embedding, let decoded = decode(embedding), Vector(decoded) != nil
      {
        let storedPayload = isQuantizedInt8(embedding) ? embedding : encodeQuantizedInt8(decoded)
        rows.append((index, chunk, storedPayload))
        continue
      }
      if let remainingChunkBudget, embeddedCount >= remainingChunkBudget {
        hitChunkBudget = true
        break
      }
      if embeddedCount > 0, interChunkDelay > .zero {
        try await Task.sleep(for: interChunkDelay)
        try Task.checkCancellation()
        try checkWrite()
      }
      let vector = try await provider.embed(chunk.text)
      guard Vector(vector) != nil else { throw Failure.invalidEmbedding }
      rows.append((index, chunk, encodeQuantizedInt8(vector)))
      embeddedCount += 1
    }
    if hitChunkBudget && rows.isEmpty {
      return .indexed(embeddedChunks: 0)
    }
    try Task.checkCancellation()
    let prepared = rows
    let didHitChunkBudget = hitChunkBudget
    let now = Int(Date().timeIntervalSince1970)
    try await pool.write { db in
      try checkWrite()
      guard
        try Int64.fetchOne(
          db,
          sql:
            "SELECT id FROM documents WHERE id = ? AND workspace_id = ? AND path = ? AND body = ?",
          arguments: [id, workspaceID, path, markdown]) != nil
      else { return }
      for row in prepared {
        try db.execute(
          sql: """
            INSERT INTO document_chunks
                (document_id, chunk_index, chunk_text, chunk_hash, embedding, embedding_model, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(document_id, chunk_index) DO UPDATE SET
                chunk_text = excluded.chunk_text, chunk_hash = excluded.chunk_hash,
                embedding = excluded.embedding, embedding_model = excluded.embedding_model,
                updated_at = excluded.updated_at
            WHERE chunk_hash != excluded.chunk_hash OR embedding_model IS NOT excluded.embedding_model
               OR embedding IS NOT excluded.embedding
            """,
          arguments: [id, row.index, row.chunk.text, row.chunk.hash, row.embedding, model, now])
      }
      if !didHitChunkBudget {
        try db.execute(
          sql: "DELETE FROM document_chunks WHERE document_id = ? AND chunk_index >= ?",
          arguments: [id, chunks.count])
        try Self.upsertEmbeddingState(
          documentID: id,
          model: model,
          contentHash: contentHash,
          documentMtime: docMtime,
          status: EmbeddingStatus.indexed,
          in: db
        )
      }
    }
    return .indexed(embeddedChunks: embeddedCount)
  }

  private static func recordDocumentState(
    documentID: Int64,
    workspaceID: String? = nil,
    path: String? = nil,
    markdown: String? = nil,
    model: String,
    contentHash: String,
    documentMtime: Int,
    status: String,
    clearChunks: Bool,
    pool: DatabasePool,
    checkWrite: @escaping @Sendable () throws -> Void
  ) async throws {
    try await pool.write { db in
      try checkWrite()
      if let workspaceID, let path, let markdown {
        guard
          try Int64.fetchOne(
            db,
            sql:
              "SELECT id FROM documents WHERE id = ? AND workspace_id = ? AND path = ? AND body = ?",
            arguments: [documentID, workspaceID, path, markdown]) != nil
        else { return }
      } else {
        guard
          try Int64.fetchOne(
            db,
            sql: "SELECT id FROM documents WHERE id = ? AND mtime = ?",
            arguments: [documentID, documentMtime]) != nil
        else { return }
      }
      if clearChunks {
        try db.execute(
          sql: "DELETE FROM document_chunks WHERE document_id = ?",
          arguments: [documentID])
      }
      try Self.upsertEmbeddingState(
        documentID: documentID,
        model: model,
        contentHash: contentHash,
        documentMtime: documentMtime,
        status: status,
        in: db
      )
    }
  }

  private nonisolated static func upsertEmbeddingState(
    documentID: Int64,
    model: String,
    contentHash: String,
    documentMtime: Int,
    status: String,
    in db: Database
  ) throws {
    try db.execute(
      sql: """
        INSERT INTO document_embedding_state
            (document_id, embedding_model, content_hash, document_mtime, status)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(document_id) DO UPDATE SET
            embedding_model = excluded.embedding_model,
            content_hash = excluded.content_hash,
            document_mtime = excluded.document_mtime,
            status = excluded.status
        WHERE embedding_model != excluded.embedding_model
           OR content_hash IS NOT excluded.content_hash
           OR document_mtime IS NOT excluded.document_mtime
           OR status != excluded.status
        """,
      arguments: [documentID, model, contentHash, documentMtime, status])
  }

  private struct PendingDocument: Sendable {
    let id: Int64
    let workspaceID: String
    let path: String
    let size: Int
    let mtime: Int
  }

  private static func waitIfThermallyThrottled(
    budget: BackfillBudget,
    thermalEnvironment: ThermalEnvironment,
    checkWrite: @escaping @Sendable () throws -> Void
  ) async throws -> Bool {
    var retries = max(0, budget.maxThermalRetries)
    while thermalEnvironment.thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue {
      try Task.checkCancellation()
      try checkWrite()
      guard retries > 0 else { return true }
      retries -= 1
      if budget.thermalPauseDuration > .zero {
        try await Task.sleep(for: budget.thermalPauseDuration)
      }
    }
    return false
  }

  private static func isTransientEmbeddingError(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let nlError = error as? AppleNLEmbeddingError {
      switch nlError {
      case .unavailable, .assetsUnavailable:
        return true
      case .emptyInput, .emptyEmbedding:
        return false
      }
    }
    if let mlxError = error as? MLXServiceError {
      switch mlxError {
      case .modelUnavailable, .interrupted, .memoryPressure, .preempted:
        return true
      case .invalidRequest, .inferenceFailed:
        return false
      }
    }
    return false
  }

  private static let chunkRowBytesSQL = """
    LENGTH(CAST(chunk_text AS BLOB))
    + LENGTH(CAST(chunk_hash AS BLOB))
    + COALESCE(LENGTH(embedding), 0)
    + COALESCE(LENGTH(embedding_model), 0)
    + 64
    """

  static func estimatedChunkTableBytes(in db: Database) throws -> Int64 {
    try Int64.fetchOne(
      db,
      sql: "SELECT COALESCE(SUM(\(chunkRowBytesSQL)), 0) FROM document_chunks"
    ) ?? 0
  }

  /// Bounds `document_chunks` to `maxBytes` by pruning oldest inactive workspaces first
  /// (`last_seen_at ASC`), then oldest documents inside active workspaces if still over budget.
  @discardableResult
  static func enforceStorageBudget(
    maxBytes: Int64,
    activeWorkspaceIDs: Set<String>,
    in db: Database
  ) throws -> StorageBudgetReport {
    let limit = max(0, maxBytes)
    let before = try estimatedChunkTableBytes(in: db)
    var report = StorageBudgetReport(bytesBefore: before, bytesAfter: before)
    guard before > limit else { return report }

    var remaining = before

    let workspaceUsage = try Row.fetchAll(
      db,
      sql: """
        SELECT d.workspace_id,
               COALESCE(w.last_seen_at, 0) AS last_seen_at,
               COUNT(c.id) AS chunk_count,
               COALESCE(SUM(\(chunkRowBytesSQL)), 0) AS chunk_bytes
        FROM document_chunks c
        JOIN documents d ON d.id = c.document_id
        LEFT JOIN workspaces w ON w.workspace_id = d.workspace_id
        GROUP BY d.workspace_id
        ORDER BY last_seen_at ASC, d.workspace_id ASC
        """)

    for row in workspaceUsage {
      guard remaining > limit else { break }
      let workspaceID: String = row["workspace_id"]
      if activeWorkspaceIDs.contains(workspaceID) { continue }
      let chunkCount: Int = row["chunk_count"]
      let chunkBytes: Int64 = row["chunk_bytes"]
      try db.execute(
        sql: """
          DELETE FROM document_chunks
          WHERE document_id IN (SELECT id FROM documents WHERE workspace_id = ?)
          """,
        arguments: [workspaceID])
      try db.execute(
        sql: """
          DELETE FROM document_embedding_state
          WHERE document_id IN (SELECT id FROM documents WHERE workspace_id = ?)
          """,
        arguments: [workspaceID])
      report.evictedChunkRows += chunkCount
      report.prunedInactiveWorkspaces += 1
      remaining = max(0, remaining - chunkBytes)
    }

    if remaining > limit {
      let documentUsage = try Row.fetchAll(
        db,
        sql: """
          SELECT c.document_id,
                 COALESCE(MIN(c.updated_at), 0) AS oldest_chunk_at,
                 d.mtime AS doc_mtime,
                 COUNT(c.id) AS chunk_count,
                 COALESCE(SUM(\(chunkRowBytesSQL)), 0) AS chunk_bytes
          FROM document_chunks c
          JOIN documents d ON d.id = c.document_id
          GROUP BY c.document_id
          ORDER BY d.mtime ASC, oldest_chunk_at ASC, c.document_id ASC
          """)
      for row in documentUsage {
        guard remaining > limit else { break }
        let documentID: Int64 = row["document_id"]
        let chunkCount: Int = row["chunk_count"]
        let chunkBytes: Int64 = row["chunk_bytes"]
        try db.execute(
          sql: "DELETE FROM document_chunks WHERE document_id = ?",
          arguments: [documentID])
        try db.execute(
          sql: "DELETE FROM document_embedding_state WHERE document_id = ?",
          arguments: [documentID])
        report.evictedChunkRows += chunkCount
        report.prunedActiveDocuments += 1
        remaining = max(0, remaining - chunkBytes)
      }
    }

    report.bytesAfter = try estimatedChunkTableBytes(in: db)
    return report
  }

  private static func workspaceIDs(for documents: [DocumentRef]) -> Set<String> {
    var ids = Set<String>()
    var rootCache: [URL: String] = [:]
    for document in documents {
      if !document.isAdHoc, let rootURL = document.rootURL {
        let stdRoot = rootURL.standardizedFileURL
        if let cached = rootCache[stdRoot] {
          ids.insert(cached)
        } else {
          let wsID = WorkspaceIdentity.make(rootURL: stdRoot, bookmarkData: nil).workspaceID
          rootCache[stdRoot] = wsID
          ids.insert(wsID)
        }
      } else {
        ids.insert(IndexDatabase.adHocWorkspaceID)
      }
    }
    return ids
  }

  @discardableResult
  static func backfill(
    documents: [DocumentRef], provider: any DocumentEmbeddingProviding,
    scope: (predicate: String, arguments: StatementArguments), pool: DatabasePool,
    budget: BackfillBudget = .default,
    thermalEnvironment: ThermalEnvironment = .system,
    checkWrite: @escaping @Sendable () throws -> Void
  ) async throws -> BackfillReport {
    var report = BackfillReport()
    guard !documents.isEmpty else { return report }
    if documents.count > max(1, budget.maxWorkspaceDocuments) {
      report.stoppedForWorkspaceSizeLimit = true
      return report
    }
    let poolKey = ObjectIdentifier(pool)
    guard activeBackfillPools.withLock({ $0.insert(poolKey).inserted }) else {
      report.stoppedForConcurrency = true
      return report
    }
    defer {
      _ = activeBackfillPools.withLock { $0.remove(poolKey) }
    }
    if try await waitIfThermallyThrottled(
      budget: budget, thermalEnvironment: thermalEnvironment, checkWrite: checkWrite)
    {
      report.stoppedForThermalState = true
      return report
    }

    let activeWorkspaceIDs = workspaceIDs(for: documents)
    let maxChunkTableBytes = max(0, budget.maxChunkTableBytes)
    let initialBytes = try await pool.read { db in
      try estimatedChunkTableBytes(in: db)
    }
    if initialBytes >= maxChunkTableBytes {
      let budgetReport = try await pool.write { db -> StorageBudgetReport in
        try checkWrite()
        return try enforceStorageBudget(
          maxBytes: maxChunkTableBytes,
          activeWorkspaceIDs: activeWorkspaceIDs,
          in: db)
      }
      report.evictedChunksForBudget += budgetReport.evictedChunkRows
      if budgetReport.prunedActiveDocuments > 0 || budgetReport.bytesAfter >= maxChunkTableBytes {
        report.stoppedForStorageBudget = true
        return report
      }
    }

    let lowPower = thermalEnvironment.isLowPowerModeEnabled()
    let maxDocs =
      lowPower ? max(1, budget.maxDocumentsPerPass / 2) : max(1, budget.maxDocumentsPerPass)
    let maxChunks =
      lowPower ? max(1, budget.maxChunksPerPass / 2) : max(1, budget.maxChunksPerPass)
    let batchSize =
      lowPower ? max(1, budget.batchDocumentSize / 2) : max(1, budget.batchDocumentSize)
    let batchDelay =
      lowPower
      ? budget.interBatchDelay * max(1, budget.lowPowerDelayMultiplier) : budget.interBatchDelay
    let chunkDelay =
      lowPower
      ? budget.interChunkDelay * max(1, budget.lowPowerDelayMultiplier) : budget.interChunkDelay
    let fetchLimit = max(1, budget.maxQueueFetchCount)

    let paths = Set(documents.map { $0.url.standardizedFileURL.path })
    let model = provider.model
    let pending = try await pool.read { db in
      var arguments = scope.arguments
      arguments += [model]
      let cursor = try Row.fetchCursor(
        db,
        sql: """
          SELECT d.id, d.workspace_id, d.path, d.size, d.mtime, \(fullPathSQL) AS full_path
          FROM documents d JOIN workspaces w ON w.workspace_id = d.workspace_id
          LEFT JOIN document_embedding_state s ON s.document_id = d.id
          WHERE \(scope.predicate)
            AND (
              s.document_id IS NULL
              OR s.embedding_model IS NOT ?
              OR (s.status = 'failed' AND s.document_mtime IS NOT d.mtime)
            )
          ORDER BY d.mtime DESC, d.id
          """,
        arguments: arguments)
      var pending: [PendingDocument] = []
      while let row = try cursor.next() {
        guard paths.contains(row["full_path"]) else { continue }
        pending.append(
          PendingDocument(
            id: row["id"],
            workspaceID: row["workspace_id"],
            path: row["path"],
            size: row["size"],
            mtime: row["mtime"]
          ))
        if pending.count >= fetchLimit {
          break
        }
      }
      return pending
    }

    var docsInBatch = 0
    for (index, document) in pending.enumerated() {
      try Task.checkCancellation()
      try checkWrite()

      if try await waitIfThermallyThrottled(
        budget: budget, thermalEnvironment: thermalEnvironment, checkWrite: checkWrite)
      {
        report.stoppedForThermalState = true
        break
      }

      if document.size > budget.maxDocumentBytes {
        try await recordDocumentState(
          documentID: document.id,
          model: model,
          contentHash: "oversized:\(document.size)",
          documentMtime: document.mtime,
          status: EmbeddingStatus.skippedOversized,
          clearChunks: true,
          pool: pool,
          checkWrite: checkWrite
        )
        report.skippedOversized += 1
        continue
      }

      if report.processedDocuments >= maxDocs || report.embeddedChunks >= maxChunks {
        report.stoppedForBudget = true
        break
      }

      guard
        let row = try await pool.read({ db in
          try Row.fetchOne(
            db,
            sql: """
              SELECT d.body, d.mtime FROM documents d
              LEFT JOIN document_embedding_state s ON s.document_id = d.id
              WHERE d.id = ?
                AND (
                  s.document_id IS NULL
                  OR s.embedding_model IS NOT ?
                  OR (s.status = 'failed' AND s.document_mtime IS NOT d.mtime)
                )
              """,
            arguments: [document.id, model])
        })
      else { continue }

      let body: String = row["body"]
      let docMtime: Int = row["mtime"]
      let remainingChunks = max(1, maxChunks - report.embeddedChunks)

      do {
        let outcome = try await updateDocument(
          workspaceID: document.workspaceID,
          path: document.path,
          markdown: body,
          provider: provider,
          pool: pool,
          budget: budget,
          interChunkDelay: chunkDelay,
          remainingChunkBudget: remainingChunks,
          checkWrite: checkWrite
        )
        switch outcome {
        case .indexed(let embedded):
          report.processedDocuments += 1
          report.embeddedChunks += embedded
          docsInBatch += 1
        case .skippedUnchanged:
          report.skippedUnchanged += 1
        case .skippedEmpty:
          report.skippedEmpty += 1
        case .skippedOversized:
          report.skippedOversized += 1
        }
      } catch {
        try Task.checkCancellation()
        try checkWrite()
        if isTransientEmbeddingError(error) {
          break
        }
        try? await recordDocumentState(
          documentID: document.id,
          workspaceID: document.workspaceID,
          path: document.path,
          markdown: body,
          model: model,
          contentHash: sha256Hex(body),
          documentMtime: docMtime,
          status: EmbeddingStatus.failed,
          clearChunks: false,
          pool: pool,
          checkWrite: checkWrite
        )
        report.failedDocuments += 1
        continue
      }

      if report.processedDocuments >= maxDocs || report.embeddedChunks >= maxChunks {
        report.stoppedForBudget = true
        break
      }

      let currentBytes = try await pool.read { db in
        try estimatedChunkTableBytes(in: db)
      }
      if currentBytes >= maxChunkTableBytes {
        let budgetReport = try await pool.write { db -> StorageBudgetReport in
          try checkWrite()
          return try enforceStorageBudget(
            maxBytes: maxChunkTableBytes,
            activeWorkspaceIDs: activeWorkspaceIDs,
            in: db)
        }
        report.evictedChunksForBudget += budgetReport.evictedChunkRows
        if budgetReport.prunedActiveDocuments > 0 || budgetReport.bytesAfter >= maxChunkTableBytes {
          report.stoppedForStorageBudget = true
          break
        }
      }

      if docsInBatch >= batchSize, index + 1 < pending.count, batchDelay > .zero {
        docsInBatch = 0
        try await Task.sleep(for: batchDelay)
      }
    }
    return report
  }

  private static let fullPathSQL = """
    CASE WHEN w.canonical_path = '' THEN d.path ELSE w.canonical_path || '/' || d.path END
    """

  static func search(
    query: Vector, documents: [DocumentRef], limit: Int, minimumSimilarity: Float,
    model: String?, scope: (predicate: String, arguments: StatementArguments), pool: DatabasePool
  ) throws -> [WorkspaceSearchResult] {
    guard limit > 0, minimumSimilarity.isFinite else { return [] }
    let byPath = Dictionary(
      documents.map { ($0.url.standardizedFileURL.path, $0) },
      uniquingKeysWith: { first, _ in first })
    var arguments = scope.arguments
    if let model { arguments += [model] }

    return try pool.read { db in
      let cursor = try Row.fetchCursor(
        db,
        sql: """
          SELECT \(fullPathSQL) AS full_path, d.mtime, c.chunk_text, c.embedding
          FROM document_chunks c
          JOIN document_embedding_state s ON s.document_id = c.document_id
            AND s.embedding_model = c.embedding_model
          JOIN documents d ON d.id = s.document_id
          JOIN workspaces w ON w.workspace_id = d.workspace_id
          WHERE \(scope.predicate) AND c.embedding IS NOT NULL
            \(model == nil ? "" : "AND c.embedding_model = ?")
          ORDER BY d.id, c.chunk_index
          """,
        arguments: arguments)
      var best: [String: (result: WorkspaceSearchResult, similarity: Float)] = [:]
      while let row = try cursor.next() {
        let path: String = row["full_path"]
        guard let document = byPath[path],
          let values = decode(row["embedding"]), let vector = Vector(values),
          let similarity = query.cosine(with: vector), similarity >= minimumSimilarity,
          best[path].map({ similarity > $0.similarity }) ?? true
        else { continue }
        let snippet: String = row["chunk_text"]
        let result = WorkspaceSearchResult(
          document: document, displayPath: document.displayPath, snippet: snippet,
          matchKind: .body, score: Int((1 - similarity) * 1_000_000),
          updatedAt: Date(timeIntervalSince1970: row["mtime"]), semanticSnippet: snippet)
        best[path] = (result, similarity)
      }
      return best.values.sorted {
        if $0.similarity != $1.similarity { return $0.similarity > $1.similarity }
        if $0.result.updatedAt != $1.result.updatedAt {
          return $0.result.updatedAt > $1.result.updatedAt
        }
        return $0.result.document.url.path < $1.result.document.url.path
      }.prefix(limit).map(\.result)
    }
  }

  /// Lightweight stage-2 reranking of top lexical candidates on ANE without writing to SQLite.
  /// Keeps massive or cold-cache workspaces responsive even when background backfill is skipped.
  static func rerankLexicalCandidates(
    query: Vector,
    lexical: [WorkspaceSearchResult],
    provider: any DocumentEmbeddingProviding,
    minimumSimilarity: Float,
    maxCandidates: Int = 8,
    pool: DatabasePool
  ) async -> [WorkspaceSearchResult] {
    guard lexical.count > 1, maxCandidates > 0, minimumSimilarity.isFinite else { return [] }
    let candidates = Array(lexical.prefix(maxCandidates))
    let candidatePaths = Set(candidates.map { $0.document.url.standardizedFileURL.path })

    let bodiesByPath: [String: String] =
      (try? await pool.read { db in
        var map: [String: String] = [:]
        let rows = try Row.fetchAll(
          db,
          sql: """
            SELECT \(fullPathSQL) AS full_path, d.body
            FROM documents d
            JOIN workspaces w ON w.workspace_id = d.workspace_id
            WHERE \(fullPathSQL) IN (\(Array(repeating: "?", count: candidatePaths.count).joined(separator: ", ")))
            """,
          arguments: StatementArguments(Array(candidatePaths)))
        for row in rows {
          let path: String = row["full_path"]
          let body: String = row["body"]
          if map[path] == nil {
            map[path] = body
          }
        }
        return map
      }) ?? [:]

    var scored: [(result: WorkspaceSearchResult, similarity: Float)] = []
    for candidate in candidates {
      guard !Task.isCancelled else { break }
      let path = candidate.document.url.standardizedFileURL.path
      let sourceText: String
      if let body = bodiesByPath[path], let firstChunk = chunks(in: body).first?.text {
        sourceText = firstChunk
      } else if let snippet = candidate.snippet, !snippet.isEmpty {
        sourceText = "\(candidate.title)\n\(snippet)"
      } else {
        sourceText = candidate.title
      }
      guard let raw = try? await provider.embed(sourceText),
        let vector = Vector(raw),
        let similarity = query.cosine(with: vector),
        similarity >= minimumSimilarity
      else { continue }
      var reranked = candidate
      reranked.semanticSnippet = sourceText
      scored.append((reranked, similarity))
    }

    return scored.sorted { lhs, rhs in
      if lhs.similarity != rhs.similarity { return lhs.similarity > rhs.similarity }
      if lhs.result.updatedAt != rhs.result.updatedAt {
        return lhs.result.updatedAt > rhs.result.updatedAt
      }
      return lhs.result.document.url.path < rhs.result.document.url.path
    }.map(\.result)
  }

  static func fuse(
    lexical: [WorkspaceSearchResult], semantic: [WorkspaceSearchResult], limit: Int
  ) -> [WorkspaceSearchResult] {
    let k = 60
    var entries: [(result: WorkspaceSearchResult, score: Double)] = []
    var indices: [URL: Int] = [:]
    for ranking in [lexical, semantic] {
      var seen = Set<URL>()
      for result in ranking {
        let url = result.document.url.standardizedFileURL.resolvingSymlinksInPath()
        guard seen.insert(url).inserted else { continue }
        let contribution = 1.0 / Double(k + seen.count)
        if let index = indices[url] {
          entries[index].score += contribution
          entries[index].result.semanticSnippet = result.semanticSnippet
        } else {
          indices[url] = entries.count
          entries.append((result, contribution))
        }
      }
    }
    return entries.indices.sorted { lhs, rhs in
      if entries[lhs].score == entries[rhs].score { return lhs < rhs }
      return entries[lhs].score > entries[rhs].score
    }.prefix(limit).map { entries[$0].result }
  }
}
