import Foundation
import GRDB
import XCTest

@testable import Pensieve

@MainActor
final class SearchBM25AndGCTests: XCTestCase {
  private struct Sandbox {
    let root: URL
    var databaseURL: URL { root.appendingPathComponent("index.db") }

    init(prefix: String = "PensieveBM25GC") throws {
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
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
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

  // MARK: - Canonical Polish Folding, Multi-ł & Fenced Headings

  func testCanonicalPolishFoldingHandlesDiacriticsAndManyLStrokesInO1() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "pl-notes")
    let body = """
      # Łódź i źródło wielokształtności

      Zażółć gęślą jaźń. Szczegółowy przełącznik dla pól półkuli w samodzielności.
      """
    let note = try sandbox.makeDocument(in: workspace, name: "lodz.md", body: body)

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.index(document: note, body: body)

    for query in [
      "lodz", "zazolc", "zrodlo", "wieloksztaltnosci", "szczegolowy przelacznik",
      "polkuli", "samodzielnosc", "Łódź",
    ] {
      let hits = database.search(query: query, documents: [note])
      XCTAssertEqual(hits.map(\.document), [note], "FTS5 must match Polish query '\(query)'")
      XCTAssertNotNil(
        hits.first?.snippet ?? (hits.first?.matchKind == .title ? "title" : nil),
        "match must produce a snippet or title match for '\(query)'")
      let json = try await WorkspaceSearchTool.workspaceSearchInBackground(
        query: query, documents: [note], database: database)
      XCTAssertTrue(
        json.contains("lodz.md"), "workspace_search JSON must include hit for '\(query)'")
    }
  }

  func testMarkdownHeadingExtractionIgnoresFencedCodeBlocksAndFrontmatter() {
    let markdown = """
      ---
      # yaml comment is not a heading
      title: Frontmatter
      ---

      ```bash
      # shell comment inside backtick fence
      ## another comment
      echo ok
      ```

      ~~~python
      # python comment inside tilde fence
      ~~~

      # Real Document Title

      Intro text.

      ## Real Section ##

      ### Nested Heading
      """

    XCTAssertEqual(
      SearchQueryEngine.extractTitle(fromMarkdown: markdown, fallback: "fallback"),
      "Real Document Title")
    XCTAssertEqual(
      SearchQueryEngine.extractMarkdownHeadings(from: markdown),
      "Real Document Title\nReal Section\nNested Heading")
  }

  // MARK: - BM25 Column Weights, Inflection Stemming & Coverage Ranking

  func testBM25WeightsTitleAndHeadingsAboveBodyMentions() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "weights")
    let older = Date(timeIntervalSince1970: 1_700_000_000)
    let newer = Date(timeIntervalSince1970: 1_700_100_000)

    let bodyOnly = try sandbox.makeDocument(
      in: workspace, name: "body.md",
      body: "# General Log\n\nLong filler " + String(repeating: "context ", count: 80)
        + "compaction telemetry notes.",
      modifiedAt: newer)
    let headingDoc = try sandbox.makeDocument(
      in: workspace, name: "heading.md",
      body: "# Storage\n\n## Compaction Telemetry\n\nDetails about SQLite pages.",
      modifiedAt: older)
    let titleDoc = try sandbox.makeDocument(
      in: workspace, name: "title.md",
      body: "# Compaction Telemetry\n\nShort summary.",
      modifiedAt: older)

    let docs = [bodyOnly, headingDoc, titleDoc]
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    await database.reindexInBackground(documents: docs)

    let hits = await database.searchInBackground(query: "compaction telemetry", documents: docs)
    XCTAssertEqual(hits.map(\.document), [titleDoc, headingDoc, bodyOnly])
  }

  func testPolishInflectionAndNaturalQuestionsMatchViaStage2BM25AndCoverage() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "pl-bm25")

    let configDoc = try sandbox.makeDocument(
      in: workspace, name: "configuration.md",
      body: """
        # Konfiguracja skanerów

        Zarządzanie skanerami odbywa się przez plik konfiguracyjny w katalogu głównym projektu.
        """)
    let spamDoc = try sandbox.makeDocument(
      in: workspace, name: "spam.md",
      body: "# Notatki\n\n" + String(repeating: "plik ", count: 60))
    let nukeDoc = try sandbox.makeDocument(
      in: workspace, name: "nuke.md",
      body: """
        # Czyszczenie środowiska

        Skrypt usuwa ciasteczka przeglądarki i zapieczętowane sekrety w klastrze testowym.
        """)
    let trashDoc = try sandbox.makeDocument(
      in: workspace, name: "bugmap.md",
      body: """
        # Bugmap P0

        ## Pasek boczny i kosz

        Po przeniesieniu pliku do kosza element nie znika z paska bocznego aż do odświeżenia.
        """)
    let itermDoc = try sandbox.makeDocument(
      in: workspace, name: "hammerspoon.md",
      body: """
        # Terminal URL Schemes

        Click terminal links in iTerm2 to open new tabs through custom URL scheme handlers.
        """)

    let docs = [configDoc, spamDoc, nukeDoc, trashDoc, itermDoc]
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    await database.reindexInBackground(documents: docs)

    // Polish grammatical inflection (Stage 2a stemmed AND).
    let configHits = await database.searchInBackground(
      query: "zarządzaniu skanerami w plikach konfiguracyjnych", documents: docs)
    XCTAssertEqual(configHits.first?.document, configDoc)
    XCTAssertNotNil(configHits.first?.snippet)

    // Multi-concept coverage beats single-term spam (spamDoc repeats "plik" 60x).
    let nukeHits = await database.searchInBackground(
      query: "czyszczenie ciasteczek i zapieczętowanych sekretów", documents: docs)
    XCTAssertEqual(nukeHits.first?.document, nukeDoc)

    // Natural Polish question with stopwords stripped.
    let trashHits = await database.searchInBackground(
      query: "dlaczego pliki nie znikają z paska bocznego po przeniesieniu do kosza",
      documents: docs)
    XCTAssertEqual(trashHits.first?.document, trashDoc)
    XCTAssertFalse(
      trashHits.contains { $0.document == spamDoc },
      "1-term repetition must fail minimumShouldMatch and not pollute multi-concept queries")

    // Natural English question through Ask `workspace_search` too.
    let askJSON = try await WorkspaceSearchTool.workspaceSearchInBackground(
      query: "how do I click terminal links in iTerm2 to open tabs via URL schemes",
      documents: docs, database: database)
    XCTAssertTrue(askJSON.contains("hammerspoon.md"))
  }

  func testCompoundIdentifierQueriesStayStrictAndNeverRelaxToOr() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "strict-ids")

    let survivor = try sandbox.makeDocument(
      in: workspace, name: "survivor.md", body: "survivor-token stays active")
    let symbol = try sandbox.makeDocument(
      in: workspace, name: "identity.md",
      body: "Call BookmarkStore.replaceWorkspace when roots change.")

    let docs = [survivor, symbol]
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    await database.reindexInBackground(documents: docs)

    XCTAssertTrue(
      database.search(query: "doomed-token", documents: docs).isEmpty,
      "hyphenated identifier must never relax to OR matching 'token' in survivor-token")
    XCTAssertEqual(
      database.search(query: "BookmarkStore.replaceWorkspace", documents: docs).map(\.document),
      [symbol])
  }

  func testFTS5ReservedOperatorsInQueriesDoNotFail() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "operators")
    let doc = try sandbox.makeDocument(
      in: workspace, name: "logic.md", body: "NOT AND OR NEAR operator safety check")
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    await database.reindexInBackground(documents: [doc])

    let hits = database.search(query: "NOT OR NEAR operator", documents: [doc])
    XCTAssertEqual(hits.map(\.document), [doc])
  }

  // MARK: - Migrations (b2_v3 / b2_v5 / b2_v6) & Legacy Vector Purge

  func testForwardMigrationPurgesAllEmbeddedChunksWhilePreservingNullRowsAndCascade() throws {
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
            (1, ?, 'legacy.md', 'Legacy', '# Nagłówek\n\nold body', 100, 20, 0, 100),
            (2, ?, 'apple.md', 'Apple', 'new body', 100, 8, 0, 100),
            (3, ?, 'null.md', 'Null', 'null body', 100, 9, 0, 100)
          """,
        arguments: [wsID, wsID, wsID])

      let blob = Data(repeating: 0x2A, count: 64)
      try db.execute(
        sql: """
          INSERT INTO document_chunks
            (document_id, chunk_index, chunk_text, chunk_hash, embedding, embedding_model, updated_at)
          VALUES
            (1, 0, 'old body', 'h1', ?, 'BAAI/bge-small-en-v1.5', 100),
            (2, 0, 'new body', 'h2', ?, 'apple-nl-contextual:latin:r1', 100),
            (3, 0, 'null body', 'h3', NULL, NULL, NULL)
          """,
        arguments: [blob, blob])
      try db.execute(
        sql: """
          INSERT INTO document_embedding_state
            (document_id, embedding_model, content_hash, document_mtime, status)
          VALUES
            (1, 'BAAI/bge-small-en-v1.5', 'c1', 100, 'indexed'),
            (2, 'apple-nl-contextual:latin:r1', 'c2', 100, 'indexed')
          """)
    }

    let appState = AppState()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open(into: appState)
    XCTAssertNil(appState.lastError)

    try writer.read { db in
      let embeddedChunks = try Int.fetchOne(
        db,
        sql: """
          SELECT COUNT(*) FROM document_chunks
          WHERE embedding IS NOT NULL OR embedding_model IS NOT NULL
          """)
      let states = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM document_embedding_state")
      let nullChunks = try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM document_chunks WHERE embedding_model IS NULL")
      let migratedHeadings = try String.fetchOne(
        db, sql: "SELECT headings FROM documents WHERE id = 1")

      XCTAssertEqual(embeddedChunks, 0, "b2_v5 + b2_v6 must purge both BAAI and Apple NL vectors")
      XCTAssertEqual(states, 0, "b2_v6 must clear document_embedding_state")
      XCTAssertEqual(nullChunks, 1, "scaffolding null-embedding rows stay intact for cascade test")
      XCTAssertEqual(migratedHeadings, "Nagłówek")
    }

    // Rebuilt FTS5 immediately serves Polish folded queries over migrated rows.
    let legacyRef = DocumentRef(
      id: workspace.appendingPathComponent("legacy.md"), rootURL: workspace,
      relativePath: "legacy.md")
    XCTAssertEqual(
      database.search(query: "naglowek", documents: [legacyRef]).map(\.document), [legacyRef])

    // Deleting the document still cascades to `document_chunks`.
    try writer.write { db in
      try db.execute(sql: "DELETE FROM documents WHERE id = 3")
      XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM document_chunks"), 0)
    }
  }

  // MARK: - Workspace GC, Controlled VACUUM & Oversized Dump Guard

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
          VALUES (?, 0, 'legacy', 'lh', ?, 'BAAI/bge-small-en-v1.5', 50)
          """,
        arguments: [activeDocID, Data(repeating: 0x01, count: 16)])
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

  func testWorkspaceCloseMaintenanceRunsAutomaticGCAndReclaimsFreelist() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let missingDir = sandbox.root.appendingPathComponent("removed-vault", isDirectory: true)

    let database = IndexDatabase(
      databaseURL: sandbox.databaseURL,
      automaticWorkspaceGCOnMaintenance: true
    )
    database.open()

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

  func testControlledFullVacuumReclaimsLegacyDatabaseAfterPurgingBAAIEmbeddings() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "legacy-vacuum")
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    // Stand up a legacy database with `auto_vacuum = 0` (pre-hygiene) and large BAAI vectors.
    let legacyPool = try DatabasePool(path: sandbox.databaseURL.path)
    try IndexDatabase.makeMigrator().migrate(legacyPool, upTo: "b2_v4_embedding_state_dedup")
    let blob = Data(repeating: 0x3F, count: 768 * 4)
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
            VALUES (1, ?, ?, ?, ?, 'BAAI/bge-small-en-v1.5', 100)
            """,
          arguments: [index, chunkBody, "hash-\(index)", blob])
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

  func testWorkspaceGCKeepsMergedRegistryRowBesidePerRootOwner() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let rootA = try sandbox.makeWorkspace(name: "root-a")
    let rootB = try sandbox.makeWorkspace(name: "root-b")
    let note = try sandbox.makeDocument(in: rootA, name: "keep.md", body: "keep merged registry")

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open()
    database.index(document: note, body: "keep merged registry")

    let perRootID = WorkspaceIdentity.make(rootURL: rootA, bookmarkData: nil).workspaceID
    let mergedID = WorkspaceIdentity.make(roots: [rootA, rootB], bookmarkData: nil).workspaceID
    XCTAssertNotEqual(perRootID, mergedID)

    let writer = try DatabaseQueue(path: sandbox.databaseURL.path)
    try await writer.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, 10, 40, 'active')
          """,
        arguments: [mergedID, rootA.path])
      try db.execute(
        sql: """
          INSERT INTO scan_sessions
            (workspace_id, started_at, finished_at, trigger, scanner_version)
          VALUES (?, 10, 20, 'cold', 1)
          """,
        arguments: [mergedID])
    }

    let report = await database.garbageCollectWorkspaces(activeRootURLs: [rootA, rootB])
    XCTAssertEqual(report.removedDuplicateWorkspaces, 0)

    let remaining = try await writer.read { db in
      try String.fetchAll(db, sql: "SELECT workspace_id FROM workspaces ORDER BY workspace_id")
    }
    XCTAssertTrue(remaining.contains(perRootID))
    XCTAssertTrue(remaining.contains(mergedID), "merged registry metadata must survive per-root GC")
    database.closeForTermination()
  }

  func testWorkspaceGCRevalidatesLiveRootsOpenedAfterThePassWasScheduled() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let rootA = try sandbox.makeWorkspace(name: "root-a")
    let rootB = try sandbox.makeWorkspace(name: "late-temp")
    let noteA = try sandbox.makeDocument(in: rootA, name: "a.md", body: "alpha token")
    let noteB = try sandbox.makeDocument(in: rootB, name: "b.md", body: "bravo token")

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open()
    database.index(document: noteA, body: "alpha token")
    database.index(document: noteB, body: "bravo token")

    let identityB = WorkspaceIdentity.make(rootURL: rootB, bookmarkData: nil)
    _ = await database.upsertWorkspace(
      identity: identityB, roots: [rootB], documents: [noteB], appState: nil)

    let report = await database.garbageCollectWorkspaces(activeRootURLs: [rootA])
    XCTAssertEqual(report.removedTemporaryWorkspaces, 0)
    XCTAssertEqual(
      database.search(query: "bravo", documents: [noteB]).map(\.document), [noteB],
      "a root that became live before the GC writer ran must stay searchable")
    database.closeForTermination()
  }

  func testDeltaRemovesSearchRowWhenAModifiedFileExceedsTheSizeCap() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "size-cap")
    let note = try sandbox.makeDocument(in: workspace, name: "note.md", body: "oldmarker stays")

    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    database.open()
    database.index(document: note, body: "oldmarker stays")
    XCTAssertEqual(database.search(query: "oldmarker", documents: [note]).map(\.document), [note])

    let oversized = String(repeating: "x", count: 8 * 1024 * 1024 + 64)
    try oversized.write(to: note.url, atomically: true, encoding: .utf8)
    let didWrite = await database.updateSearchIndexInBackground(
      upserting: [note], deletingPaths: [])
    XCTAssertTrue(didWrite)
    XCTAssertTrue(
      database.search(query: "oldmarker", documents: [note]).isEmpty,
      "an oversized replacement must drop the previous search row")

    try "freshmarker returns".write(to: note.url, atomically: true, encoding: .utf8)
    let restored = await database.updateSearchIndexInBackground(
      upserting: [note], deletingPaths: [])
    XCTAssertTrue(restored)
    XCTAssertEqual(
      database.search(query: "freshmarker", documents: [note]).map(\.document), [note])
    database.closeForTermination()
  }

  func testIndexDatabaseSkipsMultiMegabyteDumpFilesFromIngestion() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let workspace = try sandbox.makeWorkspace(name: "dump-guard")
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    let small = try sandbox.makeDocument(
      in: workspace, name: "small.md", body: "searchable small token")
    let giantBody = String(repeating: "x", count: 8 * 1024 * 1024 + 1024)
    let giant = try sandbox.makeDocument(in: workspace, name: "giant.txt", body: giantBody)

    _ = await database.reindexInBackground(documents: [small, giant])

    XCTAssertEqual(
      database.search(query: "searchable", documents: [small, giant]).map(\.document),
      [small])
    XCTAssertTrue(database.search(query: "xxxx", documents: [small, giant]).isEmpty)
    database.closeForTermination()
  }
}
