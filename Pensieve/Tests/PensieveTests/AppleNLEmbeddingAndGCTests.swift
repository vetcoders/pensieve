import Foundation
import GRDB
import PensieveMLXContract
import XCTest

@testable import Pensieve

@MainActor
final class AppleNLEmbeddingAndGCTests: XCTestCase {

  private actor CountingProvider: DocumentEmbeddingProviding {
    nonisolated let model: String
    nonisolated let recommendedMinimumSimilarity: Float
    nonisolated let supportsOnDemandRerank: Bool
    private(set) var inputs: [String] = []
    private let response: @Sendable (String) async throws -> [Float]

    init(
      model: String = "apple-nl-test:v1",
      recommendedMinimumSimilarity: Float = 0.25,
      supportsOnDemandRerank: Bool = false,
      response: @escaping @Sendable (String) async throws -> [Float] = { _ in [3, 4, 0, 0] }
    ) {
      self.model = model
      self.recommendedMinimumSimilarity = recommendedMinimumSimilarity
      self.supportsOnDemandRerank = supportsOnDemandRerank
      self.response = response
    }

    func embed(_ text: String) async throws -> [Float] {
      inputs.append(text)
      return try await response(text)
    }
  }

  private struct Sandbox {
    let root: URL
    var databaseURL: URL { root.appendingPathComponent("index.db") }

    init(prefix: String = "PensieveAppleNLGC") throws {
      root =
        FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        .standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func makeWorkspace(name: String) throws -> URL {
      let dir = root.appendingPathComponent(name, isDirectory: true).standardizedFileURL
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      return dir
    }

    func makeDocument(in workspace: URL, name: String, body: String, modifiedAt: Date? = nil)
      throws -> DocumentRef
    {
      let url = workspace.appendingPathComponent(name).standardizedFileURL
      try body.write(to: url, atomically: true, encoding: .utf8)
      if let modifiedAt {
        try FileManager.default.setAttributes(
          [.modificationDate: modifiedAt], ofItemAtPath: url.path)
      }
      return DocumentRef(id: url, rootURL: workspace, relativePath: name)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  // MARK: - Int8 Scalar Quantization Codec

  func testInt8QuantizationShrinksStorageFourXAndPreservesCosineFidelity() throws {
    let dimensions = [512, 768]
    for dim in dimensions {
      let vectorA: [Float] = (0..<dim).map { index in
        sin(Float(index) * 0.13) * 1.7 + cos(Float(index) * 0.07) * 0.4
      }
      let vectorB: [Float] = (0..<dim).map { index in
        sin(Float(index) * 0.13 + 0.35) * 1.2 - cos(Float(index) * 0.05) * 0.6
      }

      let float32Data = SemanticChunkIndex.encode(vectorA)
      let quantizedData = SemanticChunkIndex.encodeQuantizedInt8(vectorA)
      XCTAssertEqual(float32Data.count, dim * 4)
      XCTAssertEqual(quantizedData.count, 12 + dim)
      XCTAssertLessThan(Double(quantizedData.count), Double(float32Data.count) * 0.28)
      XCTAssertTrue(SemanticChunkIndex.isQuantizedInt8(quantizedData))
      XCTAssertFalse(SemanticChunkIndex.isQuantizedInt8(float32Data))

      let decodedA = try XCTUnwrap(SemanticChunkIndex.decode(quantizedData))
      let decodedB = try XCTUnwrap(
        SemanticChunkIndex.decode(SemanticChunkIndex.encodeQuantizedInt8(vectorB)))
      XCTAssertEqual(decodedA.count, dim)

      let exactA = try XCTUnwrap(SemanticChunkIndex.Vector(vectorA))
      let exactB = try XCTUnwrap(SemanticChunkIndex.Vector(vectorB))
      let approxA = try XCTUnwrap(SemanticChunkIndex.Vector(decodedA))
      let approxB = try XCTUnwrap(SemanticChunkIndex.Vector(decodedB))

      let selfCosine = try XCTUnwrap(exactA.cosine(with: approxA))
      XCTAssertGreaterThan(selfCosine, 0.999)

      let exactCross = try XCTUnwrap(exactA.cosine(with: exactB))
      let approxCross = try XCTUnwrap(approxA.cosine(with: approxB))
      XCTAssertEqual(approxCross, exactCross, accuracy: 0.002)
    }

    // Legacy Float32 decoding stays compatible alongside corrupted Int8 rejection.
    let legacy = SemanticChunkIndex.encode([1.5, -2.5, 0.25])
    XCTAssertEqual(SemanticChunkIndex.decode(legacy), [1.5, -2.5, 0.25])
    let validQuantized = SemanticChunkIndex.encodeQuantizedInt8([1.5, -2.5, 0.25])
    XCTAssertNil(SemanticChunkIndex.decode(Data(validQuantized.dropLast())))
    XCTAssertEqual(SemanticChunkIndex.encodeQuantizedInt8([]), Data())
    XCTAssertEqual(SemanticChunkIndex.encodeQuantizedInt8([.nan, 1]), Data())
  }

  func testChunkStoragePersistsInt8BlobsAndCompactsLegacyFloat32OnReuse() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "notes")
    let body = "# Kwantyzacja\n\nWektory Int8 zajmują cztery razy mniej miejsca w SQLite."
    let note = try sandbox.makeDocument(in: workspace, name: "q.md", body: body)
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.index(document: note, body: body)

    let rawVector = (0..<512).map { Float($0 % 17) / 16.0 - 0.5 }
    let provider = CountingProvider(model: "apple-nl-test:q8") { _ in rawVector }

    try await database.indexDocumentEmbeddings(
      workspaceID: wsID, relativePath: note.displayPath, markdown: body, provider: provider)

    let reader = try DatabaseQueue(path: sandbox.databaseURL.path)
    let rawStoredBlob = try await reader.read { db in
      try Data.fetchOne(db, sql: "SELECT embedding FROM document_chunks LIMIT 1")
    }
    let storedBlob = try XCTUnwrap(rawStoredBlob)
    XCTAssertTrue(SemanticChunkIndex.isQuantizedInt8(storedBlob))
    XCTAssertEqual(storedBlob.count, 12 + 512)

    // Simulate a pre-existing Float32 blob for the same model and chunk hash; re-indexing after
    // invalidating state should compact it to Int8 without invoking `provider.embed` again.
    let legacyFloat32 = SemanticChunkIndex.encode(rawVector)
    try await reader.write { db in
      try db.execute(
        sql: "UPDATE document_chunks SET embedding = ?", arguments: [legacyFloat32])
      try db.execute(sql: "DELETE FROM document_embedding_state")
    }
    let countBeforeReuse = await provider.inputs.count
    try await database.indexDocumentEmbeddings(
      workspaceID: wsID, relativePath: note.displayPath, markdown: body, provider: provider)
    let countAfterReuse = await provider.inputs.count
    XCTAssertEqual(countAfterReuse, countBeforeReuse)

    let rawCompactedBlob = try await reader.read { db in
      try Data.fetchOne(db, sql: "SELECT embedding FROM document_chunks LIMIT 1")
    }
    let compactedBlob = try XCTUnwrap(rawCompactedBlob)
    XCTAssertTrue(SemanticChunkIndex.isQuantizedInt8(compactedBlob))
    XCTAssertEqual(compactedBlob.count, 12 + 512)
  }

  // MARK: - Apple NL Provider, Fallbacks, Polish Support & Cache

  func testAppleNLProviderDefaultsToNilInsideXCTestAndFallbacksGracefullyWhenAssetsMissing()
    async throws
  {
    XCTAssertNil(
      AppleNLEmbeddingProvider.ifAvailable(),
      "default availability must stay nil in XCTest to avoid background ANE churn in unrelated tests"
    )

    // Probe 1: Contextual assets absent, local sentence fallback available.
    let fallbackProbe = AppleNLEmbeddingProvider.AvailabilityProbe(
      isRunningTests: { false },
      contextualModelAvailable: { nil },
      sentenceFallbackAvailable: { 1 }
    )
    let fallbackProvider = try XCTUnwrap(
      AppleNLEmbeddingProvider.make(allowInTests: true, probe: fallbackProbe))
    XCTAssertEqual(fallbackProvider.backendKind, .sentenceEnglishFallback)
    XCTAssertEqual(fallbackProvider.model, "apple-nl-sentence:en:r1")
    XCTAssertEqual(
      fallbackProvider.recommendedMinimumSimilarity,
      AppleNLEmbeddingProvider.sentenceFallbackMinimumSimilarity)

    // Probe 2: Neither contextual nor sentence assets available -> returns nil -> pure FTS5.
    let unavailableProbe = AppleNLEmbeddingProvider.AvailabilityProbe(
      isRunningTests: { false },
      contextualModelAvailable: { nil },
      sentenceFallbackAvailable: { nil }
    )
    XCTAssertNil(AppleNLEmbeddingProvider.make(allowInTests: true, probe: unavailableProbe))

    // Probe 3: Contextual assets available -> selects multilingual Latin contextual backend.
    let contextualProbe = AppleNLEmbeddingProvider.AvailabilityProbe(
      isRunningTests: { false },
      contextualModelAvailable: { ("test-latin-id", 2) },
      sentenceFallbackAvailable: { 1 }
    )
    let contextualProvider = try XCTUnwrap(
      AppleNLEmbeddingProvider.make(allowInTests: true, probe: contextualProbe))
    XCTAssertEqual(contextualProvider.backendKind, .contextualLatin)
    XCTAssertEqual(contextualProvider.model, "apple-nl-contextual:test-latin-id:r2")
    XCTAssertEqual(
      contextualProvider.recommendedMinimumSimilarity,
      AppleNLEmbeddingProvider.contextualMinimumSimilarity)

    // Empty input throws explicit error rather than producing zero vectors.
    do {
      _ = try await fallbackProvider.embed("   \n\t  ")
      XCTFail("expected AppleNLEmbeddingError.emptyInput")
    } catch let error as AppleNLEmbeddingError {
      XCTAssertEqual(error, .emptyInput)
    }
  }

  func testAppleNLProviderCacheIsBoundedAndReusesQuantizedVectors() async throws {
    let callCounter = CountingProvider(model: "custom-nl") { text in
      let seed = Float(text.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 97 + 1)
      return [seed, seed * 0.5, -seed * 0.25, 1.0]
    }
    let provider = AppleNLEmbeddingProvider(
      backendKind: .custom,
      model: "apple-nl-custom-cache-test",
      cacheCapacity: 2,
      idleUnloadDelay: .zero,
      customEmbed: { text in try await callCounter.embed(text) }
    )

    let first = try await provider.embed("pierwsza notatka")
    let firstAgain = try await provider.embed("  pierwsza notatka \n")
    let callsAfterRepeat = await callCounter.inputs.count
    XCTAssertEqual(callsAfterRepeat, 1)
    let v1 = try XCTUnwrap(SemanticChunkIndex.Vector(first))
    let v2 = try XCTUnwrap(SemanticChunkIndex.Vector(firstAgain))
    XCTAssertGreaterThan(try XCTUnwrap(v1.cosine(with: v2)), 0.999)

    _ = try await provider.embed("druga notatka")
    _ = try await provider.embed("trzecia notatka")
    let cachedCount = await provider.cachedEntryCount
    XCTAssertEqual(cachedCount, 2, "LRU cache must stay strictly bounded by cacheCapacity")
  }

  func testAppleNLLiveMultilingualEmbeddingRanksPolishNotesWhenAssetsPresent() async throws {
    guard let provider = AppleNLEmbeddingProvider.ifAvailable(allowInTests: true) else {
      throw XCTSkip("No local Apple NaturalLanguage embedding assets available on this host")
    }
    defer { Task { await provider.unload() } }

    let vetText =
      "Pacjent pies rasy labrador zgłosił się do kliniki weterynaryjnej z gorączką i kaszlem."
    let recipeText =
      "Przepis na ciasto czekoladowe: wymieszaj mąkę, kakao, cukier, masło i maliny."
    let sqliteText =
      "SQLite WAL checkpoints and incremental vacuum return freed pages back to the filesystem."

    let rawQuery = try await provider.embed("opieka medyczna nad psem u weterynarza")
    let rawVet = try await provider.embed(vetText)
    let rawRecipe = try await provider.embed(recipeText)
    let rawSqlite = try await provider.embed(sqliteText)
    let queryVec = try XCTUnwrap(SemanticChunkIndex.Vector(rawQuery))
    let vetVec = try XCTUnwrap(SemanticChunkIndex.Vector(rawVet))
    let recipeVec = try XCTUnwrap(SemanticChunkIndex.Vector(rawRecipe))
    let sqliteVec = try XCTUnwrap(SemanticChunkIndex.Vector(rawSqlite))

    let vetScore = try XCTUnwrap(queryVec.cosine(with: vetVec))
    let recipeScore = try XCTUnwrap(queryVec.cosine(with: recipeVec))
    let sqliteScore = try XCTUnwrap(queryVec.cosine(with: sqliteVec))

    XCTAssertTrue(vetScore.isFinite)
    if provider.backendKind == .contextualLatin {
      XCTAssertGreaterThan(
        vetScore, recipeScore,
        "multilingual Apple NLContextualEmbedding must rank related Polish vet note above recipe")
      XCTAssertGreaterThan(
        vetScore, sqliteScore,
        "multilingual Apple NLContextualEmbedding must rank related Polish vet note above SQLite note"
      )
      XCTAssertGreaterThanOrEqual(vetScore, provider.recommendedMinimumSimilarity)
    }

    await provider.unload()
    let reloaded = try await provider.embed("krótka notatka po unload")
    XCTAssertFalse(reloaded.isEmpty)
  }

  func testPolishDiacriticsAndLStrokeMatchInFTSAndWorkspaceSearchTool() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "pl-notes")
    let body = "# Łódź i źródło\n\nZażółć gęślą jaźń w notatce o samodzielności."
    let note = try sandbox.makeDocument(in: workspace, name: "lodz.md", body: body)

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.index(document: note, body: body)

    for query in ["lodz", "zazolc", "zrodlo", "samodzielnosc", "Łódź"] {
      let hits = database.search(query: query, documents: [note])
      XCTAssertEqual(hits.map(\.document), [note], "FTS5 must match Polish query '\(query)'")
      let json = try await WorkspaceSearchTool.workspaceSearchInBackground(
        query: query, documents: [note], database: database, embeddingProvider: nil)
      XCTAssertTrue(
        json.contains("lodz.md"), "workspace_search JSON must include hit for '\(query)'")
    }
  }

  func testOnDemandRerankImprovesColdCacheHybridOrderWithoutBackfill() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "cold-rerank")
    let weak = try sandbox.makeDocument(
      in: workspace, name: "weak.md", body: "# Notes\n\nraport kwartalny o sprzedaży detalicznej")
    let strong = try sandbox.makeDocument(
      in: workspace, name: "strong.md",
      body: "# Architektura\n\nraport techniczny o optymalizacji zapytań SQLite i indeksów")

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.index(document: weak, body: "# Notes\n\nraport kwartalny o sprzedaży detalicznej")
    database.index(
      document: strong,
      body: "# Architektura\n\nraport techniczny o optymalizacji zapytań SQLite i indeksów")

    // Zero chunks are pre-cached; provider supports on-demand reranking and strongly favors `strong`.
    let provider = CountingProvider(
      model: "apple-nl-rerank-test",
      recommendedMinimumSimilarity: 0.5,
      supportsOnDemandRerank: true
    ) { text in
      if text == "raport" || text.contains("SQLite") {
        return [1, 0, 0, 0]
      }
      return [0, 1, 0, 0]
    }

    let results = await database.hybridSearchInBackground(
      query: "raport", documents: [weak, strong], limit: 2, embeddingProvider: provider)
    XCTAssertEqual(results.first?.document, strong)
    database.cancelSemanticBackfill()
  }

  // MARK: - No Default MLX Embedding Provider Wiring

  func testDefaultEmbeddingProvidersNeverWireDefaultMLXEmbeddingProvider() async throws {
    let dbDefault = IndexDatabase.defaultSemanticEmbeddingProvider(allowInTests: true)
    let toolDefault = WorkspaceSearchTool.defaultEmbeddingProvider(allowInTests: true)
    XCTAssertFalse(
      dbDefault is DefaultMLXEmbeddingProvider,
      "IndexDatabase must never default to DefaultMLXEmbeddingProvider")
    XCTAssertFalse(
      toolDefault is DefaultMLXEmbeddingProvider,
      "WorkspaceSearchTool must never default to DefaultMLXEmbeddingProvider")

    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "no-mlx")
    let note = try sandbox.makeDocument(
      in: workspace, name: "note.md", body: "# Local\n\nOnly FTS5 and Apple NL")
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)

    let didReindex = await database.reindexInBackground(documents: [note])
    XCTAssertTrue(didReindex)
    await database.waitForPendingSemanticBackfill()

    _ = try await WorkspaceSearchTool.workspaceSearchInBackground(
      query: "Local", documents: [note], database: database)
    await database.waitForPendingSemanticBackfill()

    let reader = try DatabaseQueue(path: sandbox.databaseURL.path)
    let legacyMLXCount = try await reader.read { db in
      try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM document_chunks WHERE embedding_model = ?",
        arguments: [DefaultMLXEmbeddingProvider.defaultModel]) ?? 0
    }
    XCTAssertEqual(legacyMLXCount, 0)
  }

  func testBackfillSkipsNonExistentWorkspaceDirectories() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let ghostRoot = sandbox.root.appendingPathComponent("deleted-dir", isDirectory: true)
    let ghostURL = ghostRoot.appendingPathComponent("ghost.md")
    let ghostRef = DocumentRef(id: ghostURL, rootURL: ghostRoot, relativePath: "ghost.md")

    let provider = CountingProvider()
    let database = IndexDatabase(
      databaseURL: sandbox.databaseURL,
      semanticBackfillCooldown: 0,
      defaultEmbeddingProvider: { provider }
    )
    database.index(document: ghostRef, body: "ghost content")
    _ = await database.indexInBackground(document: ghostRef, body: "ghost content updated")
    await database.waitForPendingSemanticBackfill()

    let inputs = await provider.inputs
    XCTAssertTrue(
      inputs.isEmpty,
      "semantic backfill must never embed documents belonging to non-existent directories")
  }

  // MARK: - Legacy BAAI/bge-small-en-v1.5 Purge Migration

  func testMigrationB2V5PurgesLegacyBAAIEmbeddingsWhilePreservingAppleNLAndNullChunks() throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "migrate")
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    let writer = try DatabaseQueue(path: sandbox.databaseURL.path)
    try IndexDatabase.makeMigrator().migrate(writer, upTo: "b2_v4_embedding_state_dedup")
    try writer.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, 100, 100, 'active')
          """,
        arguments: [wsID, workspace.path])
      try db.execute(
        sql: """
          INSERT INTO documents (id, workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES
            (1, ?, 'legacy.md', 'Legacy', 'old body', 100, 8, 0, 100),
            (2, ?, 'apple.md', 'Apple', 'new body', 100, 8, 0, 100),
            (3, ?, 'null.md', 'Null', 'null body', 100, 9, 0, 100)
          """,
        arguments: [wsID, wsID, wsID])

      let legacyBlob = SemanticChunkIndex.encode([1, 2, 3, 4])
      let appleBlob = SemanticChunkIndex.encodeQuantizedInt8([1, 2, 3, 4])
      try db.execute(
        sql: """
          INSERT INTO document_chunks
            (document_id, chunk_index, chunk_text, chunk_hash, embedding, embedding_model, updated_at)
          VALUES
            (1, 0, 'old body', 'h1', ?, ?, 100),
            (2, 0, 'new body', 'h2', ?, 'apple-nl-contextual:latin:r1', 100),
            (3, 0, 'null body', 'h3', NULL, NULL, NULL)
          """,
        arguments: [legacyBlob, DefaultMLXEmbeddingProvider.defaultModel, appleBlob])
      try db.execute(
        sql: """
          INSERT INTO document_embedding_state
            (document_id, embedding_model, content_hash, document_mtime, status)
          VALUES
            (1, ?, 'c1', 100, 'indexed'),
            (2, 'apple-nl-contextual:latin:r1', 'c2', 100, 'indexed')
          """,
        arguments: [DefaultMLXEmbeddingProvider.defaultModel])
    }

    let appState = AppState()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open(into: appState)
    XCTAssertNil(appState.lastError)

    try writer.read { db in
      let remainingLegacyChunks = try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM document_chunks WHERE embedding_model = ?",
        arguments: [DefaultMLXEmbeddingProvider.defaultModel])
      let remainingLegacyStates = try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM document_embedding_state WHERE embedding_model = ?",
        arguments: [DefaultMLXEmbeddingProvider.defaultModel])
      let remainingAppleChunks = try Int.fetchOne(
        db,
        sql: """
          SELECT COUNT(*) FROM document_chunks
          WHERE embedding_model = 'apple-nl-contextual:latin:r1'
          """
      )
      let remainingNullChunks = try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM document_chunks WHERE embedding_model IS NULL")

      XCTAssertEqual(remainingLegacyChunks, 0)
      XCTAssertEqual(remainingLegacyStates, 0)
      XCTAssertEqual(remainingAppleChunks, 1)
      XCTAssertEqual(remainingNullChunks, 1)
    }
  }

  // MARK: - Workspace GC (Deduplication, Missing, Temporary) & Storage Budget

  func testWorkspaceGCDeduplicatesCanonicalPathsAndRemovesMissingAndTemporaryWorkspaces()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let activeDir = try sandbox.makeWorkspace(name: "active-vault")
    let symlinkDir = sandbox.root.appendingPathComponent("active-vault-link", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: activeDir)
    let staleTempDir = try sandbox.makeWorkspace(name: "stale-temp-workspace")
    let missingDir = sandbox.root.appendingPathComponent("never-existed", isDirectory: true)

    let activeNote = try sandbox.makeDocument(
      in: activeDir, name: "keep.md", body: "# Active\n\nkeep this note")
    let staleTempNote = try sandbox.makeDocument(
      in: staleTempDir, name: "temp.md", body: "# Temp\n\nremove me")

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open()
    database.index(document: activeNote, body: "# Active\n\nkeep this note")
    database.index(document: staleTempNote, body: "# Temp\n\nremove me")

    let activeID = WorkspaceIdentity.make(rootURL: activeDir, bookmarkData: nil).workspaceID

    // Inject duplicates (same path with stale ID + symlink alias) and a missing directory workspace,
    // plus a post-migration legacy BAAI chunk row.
    let writer = try DatabaseQueue(path: sandbox.databaseURL.path)
    try await writer.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES
            ('dup-same-path', ?, 10, 20, 'active'),
            ('dup-symlink', ?, 10, 30, 'active'),
            ('missing-ws', ?, 10, 40, 'active')
          """,
        arguments: [activeDir.path, symlinkDir.path, missingDir.path])
      try db.execute(
        sql: """
          INSERT INTO documents (workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES
            ('dup-same-path', 'keep.md', 'Dup', 'dup body', 20, 8, 0, 20),
            ('dup-symlink', 'keep.md', 'Sym', 'sym body', 30, 8, 0, 30),
            ('missing-ws', 'gone.md', 'Gone', 'gone body', 40, 9, 0, 40)
          """)
      try db.execute(
        sql: """
          INSERT INTO scan_sessions
            (workspace_id, started_at, finished_at, trigger, scanner_version)
          VALUES ('missing-ws', 10, 20, 'cold', 1)
          """)
      try db.execute(
        sql: """
          INSERT INTO workspace_stats
            (workspace_id, file_count, folder_count, index_health)
          VALUES ('missing-ws', 1, 0, 'green')
          """)
      let activeDocID = try XCTUnwrap(
        try Int64.fetchOne(
          db, sql: "SELECT id FROM documents WHERE workspace_id = ? LIMIT 1",
          arguments: [activeID]))
      try db.execute(
        sql: """
          INSERT INTO document_chunks
            (document_id, chunk_index, chunk_text, chunk_hash, embedding, embedding_model, updated_at)
          VALUES (?, 0, 'legacy', 'lh', ?, ?, 50)
          """,
        arguments: [
          activeDocID, SemanticChunkIndex.encode([1, 2]),
          DefaultMLXEmbeddingProvider.defaultModel,
        ])
    }

    let report = await database.garbageCollectWorkspaces(activeRootURLs: [activeDir])
    XCTAssertEqual(report.purgedLegacyChunks, 1)
    XCTAssertEqual(report.removedDuplicateWorkspaces, 2)
    XCTAssertEqual(report.removedMissingWorkspaces, 1)
    XCTAssertEqual(report.removedTemporaryWorkspaces, 1)

    let remainingWorkspaceIDs = try await writer.read { db in
      try String.fetchAll(db, sql: "SELECT workspace_id FROM workspaces ORDER BY workspace_id")
    }
    XCTAssertEqual(remainingWorkspaceIDs, [activeID])

    let remainingSearch = database.search(query: "keep", documents: [activeNote])
    XCTAssertEqual(remainingSearch.map(\.document), [activeNote])
  }

  func testChunkStorageBudgetPrunesOldestInactiveWorkspacesFirstAndStopsWithoutThrashing()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let oldDir = try sandbox.makeWorkspace(name: "ws-old")
    let midDir = try sandbox.makeWorkspace(name: "ws-mid")
    let activeDir = try sandbox.makeWorkspace(name: "ws-active")

    let payload = String(repeating: "semantic chunk payload ", count: 35)
    let oldDoc = try sandbox.makeDocument(
      in: oldDir, name: "old.md", body: payload + "old",
      modifiedAt: Date(timeIntervalSince1970: 100))
    let midDoc = try sandbox.makeDocument(
      in: midDir, name: "mid.md", body: payload + "mid",
      modifiedAt: Date(timeIntervalSince1970: 200))
    let activeDoc1 = try sandbox.makeDocument(
      in: activeDir, name: "a1.md", body: payload + "a1",
      modifiedAt: Date(timeIntervalSince1970: 300))
    let activeDoc2 = try sandbox.makeDocument(
      in: activeDir, name: "a2.md", body: payload + "a2",
      modifiedAt: Date(timeIntervalSince1970: 400))

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    let oldID = WorkspaceIdentity.make(rootURL: oldDir, bookmarkData: nil).workspaceID
    let midID = WorkspaceIdentity.make(rootURL: midDir, bookmarkData: nil).workspaceID
    let activeID = WorkspaceIdentity.make(rootURL: activeDir, bookmarkData: nil).workspaceID

    for (doc, text) in [
      (oldDoc, payload + "old"), (midDoc, payload + "mid"), (activeDoc1, payload + "a1"),
      (activeDoc2, payload + "a2"),
    ] {
      database.index(document: doc, body: text)
    }

    let pool = try DatabasePool(path: sandbox.databaseURL.path)
    try await pool.write { db in
      try db.execute(
        sql: "UPDATE workspaces SET last_seen_at = 100 WHERE workspace_id = ?", arguments: [oldID])
      try db.execute(
        sql: "UPDATE workspaces SET last_seen_at = 200 WHERE workspace_id = ?", arguments: [midID])
      try db.execute(
        sql: "UPDATE workspaces SET last_seen_at = 300 WHERE workspace_id = ?",
        arguments: [activeID])
    }

    let vector = (0..<512).map { Float($0 % 13) / 12.0 + 0.1 }
    let provider = CountingProvider(model: "apple-nl-budget:r1") { _ in vector }

    for (wsID, doc, text) in [
      (oldID, oldDoc, payload + "old"), (midID, midDoc, payload + "mid"),
      (activeID, activeDoc1, payload + "a1"),
    ] {
      try await database.indexDocumentEmbeddings(
        workspaceID: wsID, relativePath: doc.displayPath, markdown: text, provider: provider)
    }

    let bytesForThreeChunks = try await pool.read { db in
      try SemanticChunkIndex.estimatedChunkTableBytes(in: db)
    }
    let singleChunkBytes = bytesForThreeChunks / 3
    // Allow room for 2 chunks -> must prune `ws-old` (oldest inactive) first while keeping `ws-mid`
    // and `ws-active` intact.
    let twoChunkLimit = singleChunkBytes * 2 + 128

    let pruneReport = try await pool.write { db in
      try SemanticChunkIndex.enforceStorageBudget(
        maxBytes: twoChunkLimit, activeWorkspaceIDs: [activeID], in: db)
    }
    XCTAssertEqual(pruneReport.prunedInactiveWorkspaces, 1)
    XCTAssertEqual(pruneReport.prunedActiveDocuments, 0)
    XCTAssertLessThanOrEqual(pruneReport.bytesAfter, twoChunkLimit)

    let remainingWorkspaces = try await pool.read { db in
      try String.fetchAll(
        db,
        sql: """
          SELECT DISTINCT d.workspace_id
          FROM document_chunks c JOIN documents d ON d.id = c.document_id
          """)
    }
    XCTAssertFalse(remainingWorkspaces.contains(oldID), "oldest inactive workspace must be evicted")
    XCTAssertTrue(remainingWorkspaces.contains(activeID), "active workspace must be preserved")

    // Now test Tier 2 + backfill hard stop: cap smaller than a single chunk must stop backfill
    // immediately (`stoppedForStorageBudget = true`) without embedding `activeDoc2` in a thrash loop.
    let tinyBudget = SemanticChunkIndex.BackfillBudget(
      maxDocumentsPerPass: 10,
      maxChunksPerPass: 32,
      maxDocumentBytes: 64 * 1024,
      maxChunksPerDocument: 16,
      maxQueueFetchCount: 50,
      batchDocumentSize: 4,
      interBatchDelay: .zero,
      interChunkDelay: .zero,
      thermalPauseDuration: .zero,
      maxThermalRetries: 0,
      lowPowerDelayMultiplier: 1,
      maxChunkTableBytes: singleChunkBytes / 2,
      maxWorkspaceDocuments: 100
    )
    let embedsBeforeTiny = await provider.inputs.count
    let tinyReport = try await SemanticChunkIndex.backfill(
      documents: [activeDoc1, activeDoc2],
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: tinyBudget,
      thermalEnvironment: .init(thermalState: { .nominal }, isLowPowerModeEnabled: { false }),
      checkWrite: {}
    )
    XCTAssertTrue(tinyReport.stoppedForStorageBudget)
    XCTAssertEqual(tinyReport.processedDocuments, 0)
    let embedsAfterTiny = await provider.inputs.count
    XCTAssertEqual(embedsAfterTiny, embedsBeforeTiny)

    // Workspace document count cap stops massive folders (e.g. 319k docs) before querying SQLite.
    let capBudget = SemanticChunkIndex.BackfillBudget(
      maxDocumentsPerPass: 10,
      maxChunksPerPass: 32,
      maxDocumentBytes: 64 * 1024,
      maxChunksPerDocument: 16,
      maxQueueFetchCount: 50,
      batchDocumentSize: 4,
      interBatchDelay: .zero,
      interChunkDelay: .zero,
      thermalPauseDuration: .zero,
      maxThermalRetries: 0,
      lowPowerDelayMultiplier: 1,
      maxChunkTableBytes: 64 * 1024 * 1024,
      maxWorkspaceDocuments: 1
    )
    let capReport = try await SemanticChunkIndex.backfill(
      documents: [activeDoc1, activeDoc2],
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: capBudget,
      thermalEnvironment: .init(thermalState: { .nominal }, isLowPowerModeEnabled: { false }),
      checkWrite: {}
    )
    XCTAssertTrue(capReport.stoppedForWorkspaceSizeLimit)
    XCTAssertEqual(capReport.processedDocuments, 0)
  }

  func testWorkspaceCloseMaintenanceRunsAutomaticGCAndReclaimsFreelist() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let missingDir = sandbox.root.appendingPathComponent("removed-vault", isDirectory: true)

    let database = IndexDatabase(
      databaseURL: sandbox.databaseURL,
      automaticWorkspaceGCOnMaintenance: true
    )
    database.open()

    // Populate many rows under a missing workspace so deleting it creates a large freelist.
    let bigBody = String(repeating: "reclaimable maintenance payload ", count: 500)
    for index in 0..<80 {
      let ref = DocumentRef(
        id: missingDir.appendingPathComponent("doc-\(index).md"),
        rootURL: missingDir,
        relativePath: "doc-\(index).md"
      )
      database.index(document: ref, body: "\(bigBody) \(index)")
    }

    let sizeBefore =
      (try? FileManager.default.attributesOfItem(atPath: sandbox.databaseURL.path)[.size] as? Int64)
      ?? 0
    await database.performMaintenanceInBackground(reason: .workspaceClose)

    let reader = try DatabaseQueue(path: sandbox.databaseURL.path)
    let remainingWorkspaces = try await reader.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workspaces") ?? -1
    }
    XCTAssertEqual(remainingWorkspaces, 0)

    let sizeAfter =
      (try? FileManager.default.attributesOfItem(atPath: sandbox.databaseURL.path)[.size] as? Int64)
      ?? 0
    XCTAssertLessThan(sizeAfter, sizeBefore)
  }

  func testBackfillTreatsAppleNLAssetsUnavailableAsTransientErrorWithoutMarkingFailed() async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "transient-nl")
    let note = try sandbox.makeDocument(in: workspace, name: "a.md", body: "Notatka testowa")
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.index(document: note, body: "Notatka testowa")

    let pool = try DatabasePool(path: sandbox.databaseURL.path)
    let provider = CountingProvider(model: "apple-nl-transient") { _ in
      throw AppleNLEmbeddingError.assetsUnavailable
    }
    let report = try await SemanticChunkIndex.backfill(
      documents: [note],
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      thermalEnvironment: .init(thermalState: { .nominal }, isLowPowerModeEnabled: { false }),
      checkWrite: {}
    )
    XCTAssertEqual(report.failedDocuments, 0)
    XCTAssertEqual(report.processedDocuments, 0)

    let stateRows = try await pool.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM document_embedding_state") ?? -1
    }
    XCTAssertEqual(
      stateRows, 0,
      "transient assetsUnavailable must not permanently poison document_embedding_state as failed")
  }

  func testControlledFullVacuumReclaimsLegacyDatabaseAfterPurgingBAAIEmbeddings() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "legacy-vacuum")
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    // Stand up a legacy database with `auto_vacuum = 0` (pre-hygiene) and large BAAI vectors.
    let legacyPool = try DatabasePool(path: sandbox.databaseURL.path)
    try IndexDatabase.makeMigrator().migrate(legacyPool, upTo: "b2_v4_embedding_state_dedup")
    let blob = SemanticChunkIndex.encode([Float](repeating: 0.25, count: 768))
    let chunkBody = String(repeating: "legacy baai bloat ", count: 80)
    try await legacyPool.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, 100, 100, 'active')
          """,
        arguments: [wsID, workspace.path])
      try db.execute(
        sql: """
          INSERT INTO documents (id, workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES (1, ?, 'bloat.md', 'Bloat', 'body', 100, 4, 0, 100)
          """,
        arguments: [wsID])
      for index in 0..<450 {
        try db.execute(
          sql: """
            INSERT INTO document_chunks
              (document_id, chunk_index, chunk_text, chunk_hash, embedding, embedding_model, updated_at)
            VALUES (1, ?, ?, ?, ?, ?, 100)
            """,
          arguments: [
            index, chunkBody, "hash-\(index)", blob, DefaultMLXEmbeddingProvider.defaultModel,
          ])
      }
    }
    try await legacyPool.barrierWriteWithoutTransaction { db in
      _ = try db.checkpoint(.truncate)
    }
    try legacyPool.close()

    let sizeBefore =
      (try? FileManager.default.attributesOfItem(atPath: sandbox.databaseURL.path)[.size] as? Int64)
      ?? 0
    XCTAssertGreaterThan(sizeBefore, 1_500_000)

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open()
    let gcReport = await database.garbageCollectWorkspaces(
      activeRootURLs: [workspace], reclaimDiskSpace: true, allowFullVacuum: true)
    XCTAssertTrue(gcReport.performedFullVacuum)
    XCTAssertTrue(gcReport.reclaimedFreePages)

    let sizeAfter =
      (try? FileManager.default.attributesOfItem(atPath: sandbox.databaseURL.path)[.size] as? Int64)
      ?? 0
    XCTAssertLessThan(
      sizeAfter, sizeBefore / 2,
      "controlled VACUUM must reclaim disk space freed by purging legacy BAAI vectors")
  }
}
