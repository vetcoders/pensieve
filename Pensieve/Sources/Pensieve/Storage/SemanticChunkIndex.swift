import Accelerate
import CryptoKit
import Foundation
import GRDB

enum SemanticChunkIndex {
  struct Chunk: Sendable {
    let text: String
    let hash: String

    init(text: String) {
      self.text = text
      hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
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

  static func encode(_ values: [Float]) -> Data {
    values.map { $0.bitPattern.littleEndian }.withUnsafeBytes { Data($0) }
  }

  static func decode(_ data: Data) -> [Float]? {
    let stride = MemoryLayout<UInt32>.stride
    guard !data.isEmpty, data.count.isMultiple(of: stride) else { return nil }
    return data.withUnsafeBytes { bytes in
      Swift.stride(from: 0, to: bytes.count, by: stride).map { offset in
        let word = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        return Float(bitPattern: UInt32(littleEndian: word))
      }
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
    let model = provider.model
    let snapshot = try await pool.read { db -> (Int64, [Int: ExistingChunk])? in
      guard
        let id = try Int64.fetchOne(
          db, sql: "SELECT id FROM documents WHERE workspace_id = ? AND path = ? AND body = ?",
          arguments: [workspaceID, path, markdown])
      else { return nil }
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
      return (id, existing)
    }
    guard let (id, existing) = snapshot else { return }

    let chunks = chunks(in: markdown)
    var rows: [(index: Int, chunk: Chunk, embedding: Data)] = []
    for (index, chunk) in chunks.enumerated() {
      try Task.checkCancellation()
      try checkWrite()
      if let stored = existing[index], stored.hash == chunk.hash,
        let embedding = stored.embedding, let decoded = decode(embedding), Vector(decoded) != nil
      {
        rows.append((index, chunk, embedding))
        continue
      }
      let vector = try await provider.embed(chunk.text)
      guard Vector(vector) != nil else { throw Failure.invalidEmbedding }
      rows.append((index, chunk, encode(vector)))
    }
    try Task.checkCancellation()
    let prepared = rows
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
      try db.execute(
        sql: "DELETE FROM document_chunks WHERE document_id = ? AND chunk_index >= ?",
        arguments: [id, chunks.count])
      try db.execute(
        sql: """
          INSERT INTO document_embedding_state (document_id, embedding_model)
          VALUES (?, ?)
          ON CONFLICT(document_id) DO UPDATE SET embedding_model = excluded.embedding_model
          WHERE embedding_model != excluded.embedding_model
          """,
        arguments: [id, model])
    }
  }

  private struct PendingDocument: Sendable {
    let id: Int64
    let workspaceID: String
    let path: String
  }

  static func backfill(
    documents: [DocumentRef], provider: any DocumentEmbeddingProviding,
    scope: (predicate: String, arguments: StatementArguments), pool: DatabasePool,
    checkWrite: @escaping @Sendable () throws -> Void
  ) async throws {
    let paths = Set(documents.map { $0.url.standardizedFileURL.path })
    let model = provider.model
    let pending = try await pool.read { db in
      var arguments = scope.arguments
      arguments += [model]
      let cursor = try Row.fetchCursor(
        db,
        sql: """
          SELECT d.id, d.workspace_id, d.path, \(fullPathSQL) AS full_path
          FROM documents d JOIN workspaces w ON w.workspace_id = d.workspace_id
          LEFT JOIN document_embedding_state s ON s.document_id = d.id
          WHERE \(scope.predicate) AND s.embedding_model IS NOT ?
          ORDER BY d.mtime DESC, d.id
          """,
        arguments: arguments)
      var pending: [PendingDocument] = []
      while let row = try cursor.next() {
        guard paths.contains(row["full_path"]) else { continue }
        pending.append(
          PendingDocument(id: row["id"], workspaceID: row["workspace_id"], path: row["path"]))
      }
      return pending
    }
    for document in pending {
      try Task.checkCancellation()
      try checkWrite()
      guard
        let body = try await pool.read({ db in
          try String.fetchOne(
            db,
            sql: """
              SELECT d.body FROM documents d
              LEFT JOIN document_embedding_state s ON s.document_id = d.id
              WHERE d.id = ? AND s.embedding_model IS NOT ?
              """,
            arguments: [document.id, model])
        })
      else { continue }
      try await update(
        workspaceID: document.workspaceID, path: document.path, markdown: body,
        provider: provider, pool: pool, checkWrite: checkWrite)
    }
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
