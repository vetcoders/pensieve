import GRDB
import PensieveMLXContract
import XCTest

@testable import Pensieve

@MainActor
final class SemanticSearchTests: XCTestCase {
  private actor Provider: DocumentEmbeddingProviding {
    nonisolated let model: String
    private(set) var inputs: [String] = []
    private let response: @Sendable (String) async throws -> [Float]

    init(
      model: String = "synthetic",
      response: @escaping @Sendable (String) async throws -> [Float] = { _ in [3, 4] }
    ) {
      self.model = model
      self.response = response
    }

    func embed(_ text: String) async throws -> [Float] {
      inputs.append(text)
      return try await response(text)
    }
  }

  private struct Session: OnDeviceMLXSessionProtocol {
    func events(for request: MLXRequest) -> AsyncThrowingStream<MLXEvent, any Error> {
      AsyncThrowingStream { stream in
        if case .embed(let text) = request.operation, text == "samodzielność",
          request.model == "simulated-model"
        {
          stream.yield(.embedding([3, 4]))
          stream.yield(.finished)
          stream.finish()
        } else {
          stream.finish(throwing: MLXServiceError.invalidRequest)
        }
      }
    }
  }

  private struct Fixture {
    let root: URL
    var databaseURL: URL { root.appendingPathComponent("index.db") }
    var workspaceID: String { WorkspaceIdentity.make(rootURL: root, bookmarkData: nil).workspaceID }

    init() throws {
      root =
        FileManager.default.temporaryDirectory
        .appendingPathComponent("PensieveSemanticSearch-\(UUID())", isDirectory: true)
        .standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func document(_ path: String, body: String) throws -> DocumentRef {
      let url = root.appendingPathComponent(path)
      try body.write(to: url, atomically: true, encoding: .utf8)
      return DocumentRef(id: url, rootURL: root, relativePath: path)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  func testForwardMigrationRetainsExistingChunksAndCleansUpOnDocumentDelete() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let note = try fixture.document("prior.md", body: "prior content")
    let writer = try DatabaseQueue(path: fixture.databaseURL.path)
    try IndexDatabase.makeMigrator().migrate(writer, upTo: "b2_v2_external_content_fts")
    try writer.write { [workspaceID = fixture.workspaceID, path = fixture.root.path] db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, 0, 0, 'active')
          """,
        arguments: [workspaceID, path])
      try db.execute(
        sql: """
          INSERT INTO documents (id, workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES (42, ?, 'prior.md', 'prior', 'prior content', 0, 13, 0, 0)
          """,
        arguments: [workspaceID])
      try db.execute(
        sql: """
          INSERT INTO document_chunks (document_id, chunk_index, chunk_text, chunk_hash)
          VALUES (42, 0, 'first legacy chunk', 'hash0'), (42, 0, 'duplicate', 'hash0'),
                 (42, 1, 'second legacy chunk', 'hash1')
          """)
    }

    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let state = AppState()
    database.open(into: state)
    XCTAssertNil(state.lastError)
    try writer.read { db in
      let texts = try String.fetchAll(
        db, sql: "SELECT chunk_text FROM document_chunks ORDER BY chunk_index")
      let legacyCount = try Int.fetchOne(
        db,
        sql: """
          SELECT COUNT(*) FROM document_chunks
          WHERE embedding IS NULL AND embedding_model IS NULL AND updated_at IS NULL
          """)
      let version = try String.fetchOne(
        db,
        sql:
          "SELECT identifier FROM grdb_migrations WHERE identifier = 'b2_v3_document_chunk_embeddings'"
      )
      XCTAssertEqual(texts, ["first legacy chunk", "second legacy chunk"])
      XCTAssertEqual(legacyCount, 2)
      XCTAssertEqual(version, "b2_v3_document_chunk_embeddings")
    }
    XCTAssertThrowsError(
      try writer.write { db in
        try db.execute(
          sql: """
            INSERT INTO document_chunks (document_id, chunk_index, chunk_text, chunk_hash)
            VALUES (42, 0, 'repeat', 'hash0')
            """)
      })
    XCTAssertEqual(database.search(query: "prior content", documents: [note]).count, 1)
    database.updateSearchIndex(upserting: [], deletingPaths: [note.url.path])
    let count = try writer.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM document_chunks")
    }
    XCTAssertEqual(count, 0)
    XCTAssertTrue(database.search(query: "prior content", documents: [note]).isEmpty)
  }

  func testIncrementalEditReusesThreeVectorsAndRemovesTrailingSlot() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let provider = Provider()
    let paragraphs = ["Jeden", "Dwa", "Trzy", "Cztery"].map {
      "\($0) " + String(repeating: "akapit ", count: 165)
    }
    let original = paragraphs.joined(separator: "\n\n")
    let note = try fixture.document("notes.md", body: original)
    database.index(document: note, body: original)
    func index(_ body: String, provider: Provider) async throws {
      try await database.indexDocumentEmbeddings(
        workspaceID: fixture.workspaceID, relativePath: note.displayPath, markdown: body,
        provider: provider)
    }
    try await index(original, provider: provider)
    let firstInputs = await provider.inputs
    XCTAssertEqual(firstInputs, paragraphs.map { $0.trimmingCharacters(in: .whitespaces) })

    var revisedParagraphs = paragraphs
    revisedParagraphs[1] = "Zmieniony " + paragraphs[1]
    let revised = revisedParagraphs.joined(separator: "\n\n")
    database.index(document: note, body: revised)
    XCTAssertTrue(try database.semanticSearch(queryVector: [3, 4], documents: [note]).isEmpty)
    XCTAssertEqual(database.search(query: "Zmieniony", documents: [note]).count, 1)
    try await index(revised, provider: provider)
    let secondInputs = await provider.inputs
    XCTAssertEqual(
      Array(secondInputs.dropFirst(4)), [revisedParagraphs[1].trimmingCharacters(in: .whitespaces)])

    let shortened = revisedParagraphs.prefix(3).joined(separator: "\n\n")
    database.index(document: note, body: shortened)
    try await index(shortened, provider: provider)
    let thirdInputs = await provider.inputs
    XCTAssertEqual(thirdInputs, secondInputs)
    let reader = try DatabaseQueue(path: fixture.databaseURL.path)
    let remaining = try await reader.read { db in
      try Int.fetchAll(db, sql: "SELECT chunk_index FROM document_chunks ORDER BY chunk_index")
    }
    XCTAssertEqual(remaining, [0, 1, 2])

    let newModel = Provider(model: "other-model")
    try await index(shortened, provider: newModel)
    let newModelInputs = await newModel.inputs
    XCTAssertEqual(newModelInputs.count, 3)
  }

  func testSemanticOnlyHitRRFAndToolWindow() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let query = "hipoautonomia floty"
    let concept = "samodzielność agentów bez zbędnych pytań"
    let preceding = String(repeating: "słownik drukarski ", count: 160)
    let conceptBody = preceding + "\n\n## Praktyka\n\n" + concept
    let titleBody = "# Hipoautonomia floty\n\nDziennik"
    let pathBody = "# Glosariusz\n\nalfabet"
    let conceptNote = try fixture.document("praktyka.md", body: conceptBody)
    let titleNote = try fixture.document("dziennik.md", body: titleBody)
    let pathNote = try fixture.document("hipoautonomia floty.md", body: pathBody)
    let documents = [conceptNote, titleNote, pathNote]
    let provider = Provider { text in
      if text == query || text.contains(concept) { return [8, 0] }
      return text == titleBody ? [3, 4] : [0, 9]
    }
    for (document, body) in zip(documents, [conceptBody, titleBody, pathBody]) {
      database.index(document: document, body: body)
      try await database.indexDocumentEmbeddings(
        workspaceID: fixture.workspaceID, relativePath: document.displayPath, markdown: body,
        provider: provider)
    }
    let lexical = await database.searchInBackground(query: query, documents: documents)
    XCTAssertEqual(lexical.map(\.document), [titleNote, pathNote])
    let semantic = try database.semanticSearch(queryVector: [8, 0], documents: documents)
    XCTAssertEqual(semantic.map(\.document), [conceptNote, titleNote])
    XCTAssertEqual(semantic.first?.matchKind, .body)
    XCTAssertTrue(semantic.first?.snippet?.contains(concept) == true)
    XCTAssertTrue(try database.semanticSearch(queryVector: [8, 0], documents: [pathNote]).isEmpty)

    let hybrid = await database.hybridSearchInBackground(
      query: query, documents: documents, embeddingProvider: provider)
    XCTAssertEqual(hybrid.map(\.document), [titleNote, conceptNote, pathNote])
    XCTAssertEqual(hybrid.map(\.matchKind), [.title, .body, .path])
    let json = try await WorkspaceSearchTool.workspaceSearchInBackground(
      query: query, documents: documents, database: database, embeddingProvider: provider)
    let payload = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let matches = try XCTUnwrap(payload["matches"] as? [[String: String]])
    let window = try XCTUnwrap(matches.first { $0["title"] == conceptNote.title }?["snippet"])
    XCTAssertTrue(window.contains(concept), window)
    XCTAssertLessThanOrEqual(window.count, 320)
  }

  func testUnavailableAndInterruptedEmbeddersFallBackToExactLexicalOutput() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let body = "# Lexical signal\n\nPlain Markdown"
    let note = try fixture.document("signal.md", body: body)
    database.index(document: note, body: body)
    let fallback = try await WorkspaceSearchTool.workspaceSearchInBackground(
      query: "Lexical signal", documents: [note], database: database, embeddingProvider: nil)
    for error in [MLXServiceError.modelUnavailable, .interrupted] {
      let provider = Provider { _ in throw error }
      let result = try await WorkspaceSearchTool.workspaceSearchInBackground(
        query: "Lexical signal", documents: [note], database: database, embeddingProvider: provider)
      XCTAssertEqual(result, fallback)
      let inputs = await provider.inputs
      XCTAssertEqual(inputs, ["Lexical signal"])
    }
  }

  func testOlderInferenceCannotOverwriteNewerDocumentVectors() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let previous = "Previous revision"
    let latest = "New revision"
    let note = try fixture.document("revisions.md", body: previous)
    let workspaceID = fixture.workspaceID
    database.index(document: note, body: previous)
    let newerProvider = Provider { _ in [0, 1] }
    let olderProvider = Provider { _ in
      await database.index(document: note, body: latest)
      try await database.indexDocumentEmbeddings(
        workspaceID: workspaceID, relativePath: note.displayPath, markdown: latest,
        provider: newerProvider)
      return [1, 0]
    }
    try await database.indexDocumentEmbeddings(
      workspaceID: workspaceID, relativePath: note.displayPath, markdown: previous,
      provider: olderProvider)
    let latestResults = try database.semanticSearch(queryVector: [0, 1], documents: [note])
    XCTAssertEqual(latestResults.first?.snippet, latest)
    XCTAssertTrue(try database.semanticSearch(queryVector: [1, 0], documents: [note]).isEmpty)
  }

  func testFusionDeduplicatesCanonicalURLAndPreservesLexicalPathMatch() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let note = try fixture.document("note.md", body: "the semantic body")
    let alias = fixture.root.appendingPathComponent("alias.md")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: note.url)
    let lexical = WorkspaceSearchResult(
      document: note, displayPath: note.displayPath, matchKind: .path, score: 1,
      updatedAt: .distantPast)
    let semantic = WorkspaceSearchResult(
      document: DocumentRef(id: alias, rootURL: fixture.root, relativePath: "alias.md"),
      displayPath: "alias.md", snippet: "the semantic body", matchKind: .body, score: 0,
      updatedAt: .distantPast, semanticSnippet: "the semantic body")
    let results = SemanticChunkIndex.fuse(lexical: [lexical], semantic: [semantic], limit: 5)
    XCTAssertEqual(results.map(\.document), [note])
    XCTAssertEqual(results.first?.matchKind, .path)
    XCTAssertEqual(results.first?.semanticSnippet, "the semantic body")
  }

  func testAskBackfillsAlreadyIndexedWorkspace() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let body = "samodzielność agentów bez zbędnych pytań"
    let note = try fixture.document("praktyka.md", body: body)
    database.index(document: note, body: body)
    let provider = Provider()
    let query = "hipoautonomia floty"
    let first = await database.hybridSearchInBackground(
      query: query, documents: [note], embeddingProvider: provider)
    XCTAssertTrue(first.isEmpty)

    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while try database.semanticSearch(queryVector: [3, 4], documents: [note]).isEmpty,
      clock.now < deadline
    {
      try await Task.sleep(for: .milliseconds(10))
    }
    let next = await database.hybridSearchInBackground(
      query: query, documents: [note], embeddingProvider: provider)
    XCTAssertEqual(next.map(\.document), [note])
    let inputs = await provider.inputs
    XCTAssertEqual(inputs.filter { $0 == body }.count, 1)
    database.closeForTermination()
  }

  func testDefaultAdapterUsesInjectedSessionWithoutBundledXPC() async throws {
    let provider = DefaultMLXEmbeddingProvider(session: Session(), model: "simulated-model")
    let vector = try await provider.embed("samodzielność")
    XCTAssertEqual(vector, [3, 4])
  }

  func testCodecAndCosineForExtremeAndInvalidVectors() throws {
    let bytes = Data([0, 0, 128, 63, 0, 0, 0, 192])
    XCTAssertEqual(SemanticChunkIndex.encode([1, -2]), bytes)
    XCTAssertEqual(SemanticChunkIndex.decode(bytes), [1, -2])
    XCTAssertNil(SemanticChunkIndex.decode(Data(bytes.dropFirst())))
    for input: [Float] in [[], [0, 0], [.infinity], [.nan]] {
      XCTAssertNil(SemanticChunkIndex.Vector(input))
    }
    let query = try XCTUnwrap(SemanticChunkIndex.Vector([3, 4]))
    let unit = try XCTUnwrap(SemanticChunkIndex.Vector([0.6, 0.8]))
    let negative = try XCTUnwrap(SemanticChunkIndex.Vector([-6, -8]))
    let extreme = try XCTUnwrap(SemanticChunkIndex.Vector([.greatestFiniteMagnitude, 0]))
    let tiny = try XCTUnwrap(SemanticChunkIndex.Vector([.leastNonzeroMagnitude, 0]))
    XCTAssertEqual(try XCTUnwrap(query.cosine(with: unit)), 1, accuracy: 0.000_001)
    XCTAssertEqual(try XCTUnwrap(query.cosine(with: negative)), -1, accuracy: 0.000_001)
    XCTAssertEqual(try XCTUnwrap(extreme.cosine(with: tiny)), 1, accuracy: 0.000_001)
    let mismatched = try XCTUnwrap(SemanticChunkIndex.Vector([1]))
    XCTAssertNil(query.cosine(with: mismatched))
  }

  func testChunkerRespectsHeadingsAndBoundsOversizedUnicode() {
    let heading = SemanticChunkIndex.chunks(in: "Intro\n\n## Heading\n\nNext paragraph")
    XCTAssertEqual(heading.map(\.text), ["Intro", "## Heading\n\nNext paragraph"])
    let unicode = "a" + String(repeating: "\u{0301}", count: 17_000)
    let first = SemanticChunkIndex.chunks(in: unicode)
    XCTAssertTrue(first.allSatisfy { $0.text.utf8.count <= 16_000 && $0.hash.count == 64 })
    XCTAssertEqual(first.map(\.hash), SemanticChunkIndex.chunks(in: unicode).map(\.hash))
    XCTAssertEqual(first.map(\.text).joined(), unicode)
  }

  func testBackfillRespectsBudgetPacingAndDeduplicatesAcrossPasses() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let docs = try (0..<5).map { index in
      let body = "# Note \(index)\n\nParagraph \(index) content"
      let ref = try fixture.document("note-\(index).md", body: body)
      database.index(document: ref, body: body)
      return ref
    }

    let pool = try DatabasePool(path: fixture.databaseURL.path)
    let provider = Provider()
    let budget = SemanticChunkIndex.BackfillBudget(
      maxDocumentsPerPass: 2,
      maxChunksPerPass: 10,
      maxDocumentBytes: 64 * 1024,
      maxChunksPerDocument: 16,
      maxQueueFetchCount: 50,
      batchDocumentSize: 1,
      interBatchDelay: .milliseconds(5),
      interChunkDelay: .zero,
      thermalPauseDuration: .zero,
      maxThermalRetries: 0,
      lowPowerDelayMultiplier: 2
    )

    let first = try await SemanticChunkIndex.backfill(
      documents: docs,
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(first.processedDocuments, 2)
    XCTAssertEqual(first.embeddedChunks, 2)
    XCTAssertTrue(first.stoppedForBudget)

    let second = try await SemanticChunkIndex.backfill(
      documents: docs,
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(second.processedDocuments, 2)
    XCTAssertTrue(second.stoppedForBudget)

    let third = try await SemanticChunkIndex.backfill(
      documents: docs,
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(third.processedDocuments, 1)
    XCTAssertFalse(third.stoppedForBudget)

    // Fourth pass must see zero pending documents (indexed docs are never re-embedded).
    let inputsBeforeFourth = await provider.inputs.count
    let fourth = try await SemanticChunkIndex.backfill(
      documents: docs,
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(fourth.processedDocuments, 0)
    let inputsAfterFourth = await provider.inputs.count
    XCTAssertEqual(inputsAfterFourth, inputsBeforeFourth)
  }

  func testBackfillPausesOnSeriousThermalStateAndScalesDownForLowPowerMode() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let docs = try (0..<4).map { index in
      let body = "Body \(index)"
      let ref = try fixture.document("thermal-\(index).md", body: body)
      database.index(document: ref, body: body)
      return ref
    }
    let pool = try DatabasePool(path: fixture.databaseURL.path)
    let provider = Provider()
    let budget = SemanticChunkIndex.BackfillBudget(
      maxDocumentsPerPass: 4,
      maxChunksPerPass: 16,
      maxDocumentBytes: 64 * 1024,
      maxChunksPerDocument: 16,
      maxQueueFetchCount: 50,
      batchDocumentSize: 2,
      interBatchDelay: .milliseconds(2),
      interChunkDelay: .zero,
      thermalPauseDuration: .milliseconds(5),
      maxThermalRetries: 1,
      lowPowerDelayMultiplier: 2
    )

    let hotReport = try await SemanticChunkIndex.backfill(
      documents: docs,
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .serious },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertTrue(hotReport.stoppedForThermalState)
    XCTAssertEqual(hotReport.processedDocuments, 0)
    let inputsWhileHot = await provider.inputs
    XCTAssertTrue(inputsWhileHot.isEmpty, "serious thermal state must not invoke MLX embed")

    let lowPowerReport = try await SemanticChunkIndex.backfill(
      documents: docs,
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { true }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(
      lowPowerReport.processedDocuments, 2,
      "low power mode must halve per-pass document budget from 4 to 2")
    XCTAssertTrue(lowPowerReport.stoppedForBudget)
  }

  func testBackfillSkipsOversizedEmptyAndFailedDocumentsWithoutLooping() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let oversizedBody = String(repeating: "word ", count: 600)
    let oversized = try fixture.document("oversized.md", body: oversizedBody)
    let empty = try fixture.document("empty.md", body: "   \n  ")
    let failing = try fixture.document("failing.md", body: "bad payload")
    let healthy = try fixture.document("healthy.md", body: "valid content")

    for (doc, body) in [
      (oversized, oversizedBody), (empty, "   \n  "), (failing, "bad payload"),
      (healthy, "valid content"),
    ] {
      database.index(document: doc, body: body)
    }

    let pool = try DatabasePool(path: fixture.databaseURL.path)
    let provider = Provider { text in
      if text == "bad payload" { throw MLXServiceError.inferenceFailed }
      return [1, 2]
    }
    let budget = SemanticChunkIndex.BackfillBudget(
      maxDocumentsPerPass: 10,
      maxChunksPerPass: 32,
      maxDocumentBytes: 512,
      maxChunksPerDocument: 8,
      maxQueueFetchCount: 50,
      batchDocumentSize: 4,
      interBatchDelay: .zero,
      interChunkDelay: .zero,
      thermalPauseDuration: .zero,
      maxThermalRetries: 0,
      lowPowerDelayMultiplier: 1
    )

    let first = try await SemanticChunkIndex.backfill(
      documents: [oversized, empty, failing, healthy],
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(first.skippedOversized, 1)
    XCTAssertEqual(first.skippedEmpty, 1)
    XCTAssertEqual(first.failedDocuments, 1)
    XCTAssertEqual(first.processedDocuments, 1)

    let inputsAfterFirst = await provider.inputs
    XCTAssertFalse(inputsAfterFirst.contains { $0.contains("word word") })

    // Second pass must NOT revisit oversized, empty, failed, or healthy documents.
    let second = try await SemanticChunkIndex.backfill(
      documents: [oversized, empty, failing, healthy],
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      budget: budget,
      thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
        thermalState: { .nominal },
        isLowPowerModeEnabled: { false }
      ),
      checkWrite: {}
    )
    XCTAssertEqual(second, SemanticChunkIndex.BackfillReport())
    let inputsAfterSecond = await provider.inputs
    XCTAssertEqual(inputsAfterSecond, inputsAfterFirst)
  }

  func testIndexDatabaseSkipsMultiMegabyteDumpFilesFromIngestion() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let small = try fixture.document("small.md", body: "searchable small token")
    let giantBody = String(repeating: "x", count: 8 * 1024 * 1024 + 1024)
    let giant = try fixture.document("giant.txt", body: giantBody)

    _ = await database.reindexInBackground(documents: [small, giant])
    await database.waitForPendingSemanticBackfill()

    XCTAssertEqual(
      database.search(query: "searchable", documents: [small, giant]).map(\.document),
      [small])
    XCTAssertTrue(database.search(query: "xxxx", documents: [small, giant]).isEmpty)
    database.closeForTermination()
  }

  func testConcurrentBackfillOnSamePoolIsSingleFlight() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let note = try fixture.document("singleflight.md", body: "concurrent backfill guard")
    database.index(document: note, body: "concurrent backfill guard")
    let pool = try DatabasePool(path: fixture.databaseURL.path)

    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let provider = Provider { _ in
      entered.continuation.yield()
      for await _ in release.stream { break }
      return [1, 2]
    }

    let firstTask = Task {
      try await SemanticChunkIndex.backfill(
        documents: [note],
        provider: provider,
        scope: ("1 = 1", []),
        pool: pool,
        budget: SemanticChunkIndex.BackfillBudget(
          maxDocumentsPerPass: 4,
          maxChunksPerPass: 8,
          maxDocumentBytes: 64 * 1024,
          maxChunksPerDocument: 16,
          maxQueueFetchCount: 50,
          batchDocumentSize: 4,
          interBatchDelay: .zero,
          interChunkDelay: .zero,
          thermalPauseDuration: .zero,
          maxThermalRetries: 0,
          lowPowerDelayMultiplier: 1
        ),
        thermalEnvironment: SemanticChunkIndex.ThermalEnvironment(
          thermalState: { .nominal },
          isLowPowerModeEnabled: { false }
        ),
        checkWrite: {}
      )
    }

    for await _ in entered.stream { break }
    let secondReport = try await SemanticChunkIndex.backfill(
      documents: [note],
      provider: provider,
      scope: ("1 = 1", []),
      pool: pool,
      checkWrite: {}
    )
    XCTAssertTrue(
      secondReport.stoppedForConcurrency,
      "concurrent backfill on the same DatabasePool must be rejected by single-flight guard")

    release.continuation.yield()
    release.continuation.finish()
    let firstReport = try await firstTask.value
    XCTAssertEqual(firstReport.processedDocuments, 1)
    XCTAssertFalse(firstReport.stoppedForConcurrency)
  }
}
