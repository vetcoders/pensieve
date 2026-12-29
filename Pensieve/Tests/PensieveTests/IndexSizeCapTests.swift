import Darwin
import Foundation
import GRDB
import Synchronization
import XCTest

@testable import Pensieve

@MainActor
final class IndexSizeCapTests: XCTestCase {
  private nonisolated static let capBytes = 8 * 1024 * 1024
  private nonisolated static let oversizedSaveBytes = 12 * 1024 * 1024

  // MARK: - Finding 6: Save indexing cap, stale-row eviction, and exact-cap recovery

  func testSavingNew12MiBAdHocNoteSavesAndReopensWithoutSearchRow() async throws {
    let sandbox = try makeSandbox()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    defer { database.closeForTermination() }
    let bookmarks = BookmarkStore(
      defaults: makeEphemeralDefaults(prefix: "PensieveIndexCapNewAdHocBookmarks"))
    let readTracker = StagedReadTracker()
    let store = makeTestDocumentStore(
      indexDatabase: database,
      bookmarkStore: bookmarks,
      backgroundTextReader: { url in
        let result = await DocumentStore.readTextFromFileSystem(at: url)
        await readTracker.recordReadFinished()
        return result
      }
    )

    let noteURL = sandbox.root.appendingPathComponent("new-12mib-adhoc.md").standardizedFileURL
    let body12MiB = Self.makePaddedMarkdown(
      heading: "OversizedAdHocTitle",
      needle: "newtwelveadhocsaveneedle",
      exactByteCount: Self.oversizedSaveBytes
    )

    let saveState = AppState()
    saveState.documentSession = .untitled(title: "Untitled.md")
    saveState.documentSession.text = body12MiB
    saveState.documentSession.isDirty = true

    XCTAssertTrue(store.saveAs(appState: saveState, to: noteURL))
    XCTAssertNil(saveState.lastError)
    await database.drainPendingIndexWrites()

    let savedSize = try fileSize(at: noteURL)
    XCTAssertEqual(savedSize, Self.oversizedSaveBytes)

    // Reopen the 12 MiB note through DocumentStore and confirm full bytes load cleanly.
    let noteRef = DocumentRef(id: noteURL, isAdHoc: true)
    let reopenState = AppState()
    await loadDocument(noteRef, using: store, into: reopenState, readTracker: readTracker)
    XCTAssertNil(reopenState.lastError)
    XCTAssertEqual(reopenState.documentSession.text.utf8.count, Self.oversizedSaveBytes)
    XCTAssertTrue(reopenState.documentSession.text.hasPrefix("# OversizedAdHocTitle"))

    XCTAssertEqual(try documentRowCount(at: noteURL.path, in: sandbox.databaseURL), 0)
    XCTAssertEqual(try ftsMatchCount(for: "newtwelveadhocsaveneedle", in: sandbox.databaseURL), 0)
    XCTAssertTrue(database.search(query: "newtwelveadhocsaveneedle", documents: [noteRef]).isEmpty)
  }

  func testGrowingIndexedNoteTo12MiBDropsStaleSearchRowAndShrinkingTo8MiBRestoresSearch()
    async throws
  {
    let sandbox = try makeSandbox()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    defer { database.closeForTermination() }
    let bookmarks = BookmarkStore(
      defaults: makeEphemeralDefaults(prefix: "PensieveIndexCapGrowShrinkBookmarks"))
    let readTracker = StagedReadTracker()
    let store = makeTestDocumentStore(
      indexDatabase: database,
      bookmarkStore: bookmarks,
      backgroundTextReader: { url in
        let result = await DocumentStore.readTextFromFileSystem(at: url)
        await readTracker.recordReadFinished()
        return result
      }
    )

    // 1. Seed a previously indexed note below the 8 MiB cap.
    let noteURL = sandbox.root.appendingPathComponent("grow-and-shrink.md").standardizedFileURL
    let smallBody = "# SmallNote\n\noldbelowcapsearchneedle lives here\n"
    try smallBody.write(to: noteURL, atomically: true, encoding: .utf8)
    let noteRef = DocumentRef(id: noteURL, isAdHoc: true)

    let appState = AppState()
    store.load(ref: noteRef, into: appState)
    appState.documentSession.isDirty = true
    store.save(appState: appState)
    await database.drainPendingIndexWrites()

    XCTAssertEqual(try documentRowCount(at: noteURL.path, in: sandbox.databaseURL), 1)
    XCTAssertEqual(
      database.search(query: "oldbelowcapsearchneedle", documents: [noteRef]).map(\.document),
      [noteRef])

    // 2. Grow the note to 12 MiB and save: file saves & reopens, stale search row disappears.
    let grown12MiB = Self.makePaddedMarkdown(
      heading: "GrownOversizedNote",
      needle: "growntwelveoversizedneedle",
      exactByteCount: Self.oversizedSaveBytes
    )
    appState.documentSession.text = grown12MiB
    appState.documentSession.isDirty = true
    store.save(appState: appState)
    XCTAssertNil(appState.lastError)
    await database.drainPendingIndexWrites()

    let grownSize = try fileSize(at: noteURL)
    XCTAssertEqual(grownSize, Self.oversizedSaveBytes)

    let reopenState = AppState()
    await loadDocument(noteRef, using: store, into: reopenState, readTracker: readTracker)
    XCTAssertNil(reopenState.lastError)
    XCTAssertEqual(reopenState.documentSession.text.utf8.count, Self.oversizedSaveBytes)

    XCTAssertEqual(
      try documentRowCount(at: noteURL.path, in: sandbox.databaseURL), 0,
      "growing a previously indexed note past 8 MiB must remove its search row")
    XCTAssertEqual(try ftsMatchCount(for: "oldbelowcapsearchneedle", in: sandbox.databaseURL), 0)
    XCTAssertTrue(
      database.search(query: "oldbelowcapsearchneedle", documents: [noteRef]).isEmpty,
      "the old search term must disappear after the note exceeds the cap")
    XCTAssertTrue(
      database.search(query: "growntwelveoversizedneedle", documents: [noteRef]).isEmpty)

    // 3. Shrink the note to exactly 8 MiB and save: new search term must appear.
    let exact8MiB = Self.makePaddedMarkdown(
      heading: "ShrunkExactBoundary",
      needle: "shrunkexacteightmibneedle",
      exactByteCount: Self.capBytes
    )
    appState.documentSession.text = exact8MiB
    appState.documentSession.isDirty = true
    store.save(appState: appState)
    XCTAssertNil(appState.lastError)
    await database.drainPendingIndexWrites()

    let shrunkSize = try fileSize(at: noteURL)
    XCTAssertEqual(shrunkSize, Self.capBytes)
    XCTAssertEqual(try documentRowCount(at: noteURL.path, in: sandbox.databaseURL), 1)
    XCTAssertEqual(
      database.search(query: "shrunkexacteightmibneedle", documents: [noteRef]).map(\.document),
      [noteRef],
      "shrinking the note back to exactly 8 MiB must restore search indexing")
  }

  func testSaveIndexingEnforces8MiBCapOnUTF8BytesRatherThanCharacterCount() async throws {
    let sandbox = try makeSandbox()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    defer { database.closeForTermination() }
    let bookmarks = BookmarkStore(
      defaults: makeEphemeralDefaults(prefix: "PensieveIndexCapUTF8Bookmarks"))
    let store = makeTestDocumentStore(indexDatabase: database, bookmarkStore: bookmarks)

    let noteURL = sandbox.root.appendingPathComponent("multibyte-utf8.md").standardizedFileURL
    try "# UTF8Note\n\nutf8priorindexedneedle\n".write(
      to: noteURL, atomically: true, encoding: .utf8)
    let noteRef = DocumentRef(id: noteURL, isAdHoc: true)

    let appState = AppState()
    store.load(ref: noteRef, into: appState)
    appState.documentSession.isDirty = true
    store.save(appState: appState)
    await database.drainPendingIndexWrites()
    XCTAssertEqual(
      database.search(query: "utf8priorindexedneedle", documents: [noteRef]).map(\.document),
      [noteRef])

    // 2,100,000 four-byte UTF-8 scalars = 8,400,000 UTF-8 bytes (> 8 MiB), while Character.count
    // is 2.1M and UTF-16 code units are 4.2M (both far below 8,388,608).
    let multibyteBody =
      "# UTF8OverCap\n\nutf8overcapneedle " + String(repeating: "😀", count: 2_100_000)
    XCTAssertLessThan(multibyteBody.count, Self.capBytes)
    XCTAssertLessThan(multibyteBody.utf16.count, Self.capBytes)
    XCTAssertGreaterThan(multibyteBody.utf8.count, Self.capBytes)

    appState.documentSession.text = multibyteBody
    appState.documentSession.isDirty = true
    store.save(appState: appState)
    await database.drainPendingIndexWrites()

    XCTAssertEqual(try documentRowCount(at: noteURL.path, in: sandbox.databaseURL), 0)
    XCTAssertTrue(database.search(query: "utf8priorindexedneedle", documents: [noteRef]).isEmpty)
    XCTAssertTrue(database.search(query: "utf8overcapneedle", documents: [noteRef]).isEmpty)
  }

  // MARK: - Finding 6: Full reindex bypasses stat shortcut for seeded oversized only document

  func testFullReindexRemovesSeededOversizedOnlyDocumentBypassingStatShortcut() async throws {
    let sandbox = try makeSandbox()
    let workspace = try sandbox.makeWorkspace(name: "oversized-only-root")
    let oversizedBytes = Self.capBytes + 64
    let oversizedBody = Self.makePaddedMarkdown(
      heading: "SeededOversizedOnly",
      needle: "seededoversizedonlyneedle",
      exactByteCount: oversizedBytes
    )
    let modifiedTimestamp = 1_700_000_000
    let onlyURL = workspace.appendingPathComponent("only.md").standardizedFileURL
    try oversizedBody.write(to: onlyURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: TimeInterval(modifiedTimestamp))],
      ofItemAtPath: onlyURL.path)

    let onDiskSize = try fileSize(at: onlyURL)
    XCTAssertEqual(onDiskSize, oversizedBytes)
    let onlyRef = DocumentRef(id: onlyURL, rootURL: workspace, relativePath: "only.md")

    // Stand up a migrated database and seed the oversized row with exact matching size/mtime
    // and `indexed_at > mtime` so the unchanged-file stat shortcut would match if checked first.
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    defer { database.closeForTermination() }
    database.open()

    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID
    let seeder = try DatabaseQueue(path: sandbox.databaseURL.path)
    try await seeder.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, ?, ?, 'active')
          """,
        arguments: [wsID, workspace.path, modifiedTimestamp, modifiedTimestamp])
      try db.execute(
        sql: """
          INSERT INTO documents
            (workspace_id, path, title, headings, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES (?, 'only.md', 'SeededOversizedOnly', 'SeededOversizedOnly', ?, ?, ?, 0, ?)
          """,
        arguments: [wsID, oversizedBody, modifiedTimestamp, onDiskSize, modifiedTimestamp + 100])
    }
    try seeder.close()

    XCTAssertEqual(try documentRowCount(at: onlyURL.path, in: sandbox.databaseURL), 1)
    XCTAssertEqual(
      database.search(query: "seededoversizedonlyneedle", documents: [onlyRef]).map(\.document),
      [onlyRef],
      "fixture precondition: seeded oversized row must produce a search hit before reindex")

    let didReindex = await database.reindexInBackground(documents: [onlyRef])
    XCTAssertTrue(didReindex)

    XCTAssertEqual(
      try documentRowCount(at: onlyURL.path, in: sandbox.databaseURL), 0,
      "full reindex must remove the seeded oversized row even when it is the root's only document")
    XCTAssertEqual(try ftsMatchCount(for: "seededoversizedonlyneedle", in: sandbox.databaseURL), 0)
    XCTAssertTrue(database.search(query: "seededoversizedonlyneedle", documents: [onlyRef]).isEmpty)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: onlyURL.path),
      "removing the search row must leave the file on disk intact")
    XCTAssertEqual(try fileSize(at: onlyURL), oversizedBytes)
  }

  // MARK: - Finding 6: Migrations purge oversized bodies (understated size) and bound backfill

  func testUpgradingPreBM25DatabasePurgesOversizedBodyWithUnderstatedSizeAndKeepsExact8MiB()
    throws
  {
    let sandbox = try makeSandbox()
    let workspace = try sandbox.makeWorkspace(name: "pre-bm25-upgrade")
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    let exactBody = Self.makePaddedMarkdown(
      heading: "BoundaryExactHeading",
      needle: "prebm25exactboundaryneedle",
      exactByteCount: Self.capBytes
    )
    let overByOneBody = Self.makePaddedMarkdown(
      heading: "OversizedPlusOneHeading",
      needle: "prebm25overbyoneneedle",
      exactByteCount: Self.capBytes + 1
    )

    let seeder = try DatabaseQueue(path: sandbox.databaseURL.path)
    try IndexDatabase.makeMigrator().migrate(seeder, upTo: "b2_v5_purge_legacy_mlx_embeddings")
    try seeder.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, 100, 100, 'active')
          """,
        arguments: [wsID, workspace.path])
      // Exact 8 MiB row keeps accurate size; 8 MiB + 1 byte row carries an understated `size`
      // to exercise the body-byte (`octet_length(body)`) check during migration.
      try db.execute(
        sql: """
          INSERT INTO documents (id, workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES
            (1, ?, 'exact.md', 'BoundaryExactHeading', ?, 100, ?, 0, 100),
            (2, ?, 'over.md', 'OversizedPlusOneHeading', ?, 100, 128, 0, 100)
          """,
        arguments: [wsID, exactBody, Self.capBytes, wsID, overByOneBody])
    }
    try seeder.close()

    let appState = AppState()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    defer { database.closeForTermination() }
    database.open(into: appState)
    XCTAssertNil(appState.lastError)

    let reader = try DatabaseQueue(path: sandbox.databaseURL.path)
    defer { try? reader.close() }
    let remainingPaths = try reader.read { db in
      try String.fetchAll(db, sql: "SELECT path FROM documents ORDER BY path")
    }
    let backfilledHeadings = try reader.read { db in
      try String.fetchOne(db, sql: "SELECT headings FROM documents WHERE path = 'exact.md'")
    }
    XCTAssertEqual(remainingPaths, ["exact.md"])
    XCTAssertEqual(backfilledHeadings, "BoundaryExactHeading")
    XCTAssertEqual(try ftsMatchCount(for: "prebm25overbyoneneedle", in: sandbox.databaseURL), 0)

    let exactRef = DocumentRef(
      id: workspace.appendingPathComponent("exact.md").standardizedFileURL,
      rootURL: workspace,
      relativePath: "exact.md")
    let overRef = DocumentRef(
      id: workspace.appendingPathComponent("over.md").standardizedFileURL,
      rootURL: workspace,
      relativePath: "over.md")
    XCTAssertEqual(
      database.search(query: "prebm25exactboundaryneedle", documents: [exactRef, overRef])
        .map(\.document),
      [exactRef])
    XCTAssertTrue(
      database.search(query: "prebm25overbyoneneedle", documents: [exactRef, overRef]).isEmpty)
  }

  func testUpgradingAlreadyBM25DatabasePurgesOversizedBodyWithUnderstatedSizeAndKeepsExact8MiB()
    throws
  {
    let sandbox = try makeSandbox()
    let workspace = try sandbox.makeWorkspace(name: "post-bm25-upgrade")
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    let exactBody = Self.makePaddedMarkdown(
      heading: "PostV6ExactHeading",
      needle: "postbm25exactboundaryneedle",
      exactByteCount: Self.capBytes
    )
    let overByOneBody = Self.makePaddedMarkdown(
      heading: "PostV6OverHeading",
      needle: "postbm25overbyoneneedle",
      exactByteCount: Self.capBytes + 1
    )

    let seeder = try DatabaseQueue(path: sandbox.databaseURL.path)
    try IndexDatabase.makeMigrator().migrate(seeder, upTo: "b2_v6_canonical_folded_bm25_fts")
    try seeder.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES (?, ?, 100, 100, 'active')
          """,
        arguments: [wsID, workspace.path])
      try db.execute(
        sql: """
          INSERT INTO documents
            (id, workspace_id, path, title, headings, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES
            (1, ?, 'exact.md', 'PostV6ExactHeading', 'PostV6ExactHeading', ?, 100, ?, 0, 100),
            (2, ?, 'over.md', 'PostV6OverHeading', 'PostV6OverHeading', ?, 100, 64, 0, 100)
          """,
        arguments: [wsID, exactBody, Self.capBytes, wsID, overByOneBody])
    }
    try seeder.close()

    // Confirm both rows are present in FTS5 before the v7 purge migration runs.
    XCTAssertEqual(
      try ftsMatchCount(for: "postbm25exactboundaryneedle", in: sandbox.databaseURL), 1)
    XCTAssertEqual(try ftsMatchCount(for: "postbm25overbyoneneedle", in: sandbox.databaseURL), 1)

    let appState = AppState()
    let database = IndexDatabase(databaseURL: sandbox.databaseURL)
    defer { database.closeForTermination() }
    database.open(into: appState)
    XCTAssertNil(appState.lastError)

    let reader = try DatabaseQueue(path: sandbox.databaseURL.path)
    defer { try? reader.close() }
    let remainingPaths = try reader.read { db in
      try String.fetchAll(db, sql: "SELECT path FROM documents ORDER BY path")
    }
    XCTAssertEqual(remainingPaths, ["exact.md"])
    XCTAssertEqual(
      try ftsMatchCount(for: "postbm25overbyoneneedle", in: sandbox.databaseURL), 0,
      "follow-up migration must remove the oversized row from both documents and contentless FTS5")

    let exactRef = DocumentRef(
      id: workspace.appendingPathComponent("exact.md").standardizedFileURL,
      rootURL: workspace,
      relativePath: "exact.md")
    let overRef = DocumentRef(
      id: workspace.appendingPathComponent("over.md").standardizedFileURL,
      rootURL: workspace,
      relativePath: "over.md")
    XCTAssertEqual(
      database.search(query: "postbm25exactboundaryneedle", documents: [exactRef, overRef])
        .map(\.document),
      [exactRef])
    XCTAssertTrue(
      database.search(query: "postbm25overbyoneneedle", documents: [exactRef, overRef]).isEmpty)
  }

  func testLegacyBM25HeadingBackfillBoundsPeakMemoryAcrossHundredsOfLargeBodies() async throws {
    let sandbox = try makeSandbox()
    let workspace = try sandbox.makeWorkspace(name: "legacy-backfill-memory")
    let wsID = WorkspaceIdentity.make(rootURL: workspace, bookmarkData: nil).workspaceID

    // 250 legacy documents × 1 MiB = 250 MiB total. Under the old LIMIT 500 `Row.fetchAll`,
    // all 250 rows materialized in memory at once while every heading UPDATE executed.
    let documentCount = 250
    let bodyBytes = 1024 * 1024
    let databaseURL = sandbox.databaseURL

    try await Task.detached(priority: .userInitiated) {
      let seeder = try DatabaseQueue(path: databaseURL.path)
      try IndexDatabase.makeMigrator().migrate(seeder, upTo: "b2_v5_purge_legacy_mlx_embeddings")
      try seeder.write { db in
        try db.execute(
          sql: """
            INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
            VALUES (?, ?, 100, 100, 'active')
            """,
          arguments: [wsID, workspace.path])
        for index in 0..<documentCount {
          try autoreleasepool {
            let body = makePaddedMarkdownFixture(
              heading: "LegacyHeading\(index)",
              needle: "legacybackfillneedle\(index)",
              exactByteCount: bodyBytes
            )
            try db.execute(
              sql: """
                INSERT INTO documents
                  (workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
                VALUES (?, ?, ?, ?, 100, ?, 0, 100)
                """,
              arguments: [wsID, "doc-\(index).md", "LegacyHeading\(index)", body, bodyBytes])
          }
        }
      }
      try seeder.close()
      malloc_zone_pressure_relief(nil, 0)
    }.value

    let measurement = try await Task.detached(priority: .userInitiated) {
      try measureLegacyBackfillMigration(at: databaseURL)
    }.value

    print(
      "BM25 heading backfill footprint delta: \(measurement.backfillDelta) bytes "
        + "across \(measurement.updateCount) updates"
    )
    XCTAssertEqual(measurement.updateCount, documentCount)
    XCTAssertLessThan(
      measurement.backfillDelta, 128 * 1024 * 1024,
      "heading backfill over 250 × 1 MiB rows must materialize one body at a time, not batch 250+ MiB"
    )

    let reader = try DatabaseQueue(path: databaseURL.path)
    defer { try? reader.close() }
    let firstHeading = try await reader.read { db in
      try String.fetchOne(db, sql: "SELECT headings FROM documents WHERE path = 'doc-0.md'")
    }
    let lastHeading = try await reader.read { db in
      try String.fetchOne(
        db, sql: "SELECT headings FROM documents WHERE path = 'doc-\(documentCount - 1).md'")
    }
    XCTAssertEqual(firstHeading, "LegacyHeading0")
    XCTAssertEqual(lastHeading, "LegacyHeading\(documentCount - 1)")
    XCTAssertEqual(try ftsMatchCount(for: "legacybackfillneedle0", in: databaseURL), 1)
    XCTAssertEqual(
      try ftsMatchCount(for: "legacybackfillneedle\(documentCount - 1)", in: databaseURL), 1)
  }

  // MARK: - Helpers

  private struct Sandbox {
    let root: URL
    var databaseURL: URL { root.appendingPathComponent("index.db") }

    func makeWorkspace(name: String) throws -> URL {
      let dir = root.appendingPathComponent(name, isDirectory: true).standardizedFileURL
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      return dir
    }
  }

  private func makeSandbox() throws -> Sandbox {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensieveIndexSizeCap-\(UUID().uuidString)", isDirectory: true)
      .standardizedFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return Sandbox(root: root)
  }

  private func fileSize(at url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap((attributes[.size] as? NSNumber)?.intValue)
  }

  private nonisolated static func makePaddedMarkdown(
    heading: String, needle: String, exactByteCount: Int
  ) -> String {
    makePaddedMarkdownFixture(
      heading: heading, needle: needle, exactByteCount: exactByteCount)
  }

  private func loadDocument(
    _ ref: DocumentRef,
    using store: DocumentStore,
    into appState: AppState,
    readTracker: StagedReadTracker
  ) async {
    let targetReadCount = await readTracker.completedReads + 1
    store.load(ref: ref, into: appState)
    guard appState.documentIsLoading else { return }
    await readTracker.waitForCompletedReads(targetReadCount)
    while appState.documentIsLoading {
      await Task.yield()
    }
  }

  private func documentRowCount(at fullPath: String, in databaseURL: URL) throws -> Int {
    let queue = try DatabaseQueue(path: databaseURL.path)
    defer { try? queue.close() }
    return try queue.read { db in
      try Int.fetchOne(
        db,
        sql: """
          SELECT COUNT(*) FROM documents d
          JOIN workspaces w ON w.workspace_id = d.workspace_id
          WHERE (w.canonical_path || '/' || d.path) = ?
             OR (d.workspace_id = '__adhoc__' AND d.path = ?)
          """,
        arguments: [fullPath, fullPath]
      ) ?? 0
    }
  }

  private func ftsMatchCount(for token: String, in databaseURL: URL) throws -> Int {
    let queue = try DatabaseQueue(path: databaseURL.path)
    defer { try? queue.close() }
    return try queue.read { db in
      try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM document_fts WHERE document_fts MATCH ?",
        arguments: [token]
      ) ?? 0
    }
  }

}

/// File-level so a detached task can return it. A nested struct of the
/// `@MainActor` test case stays actor-isolated, and the region checker then
/// rejects `Task.detached { Self.measure... }`.
private struct BackfillMeasurement: Sendable {
  let updateCount: Int
  let backfillDelta: UInt64
}

private nonisolated func measureLegacyBackfillMigration(at databaseURL: URL) throws
  -> BackfillMeasurement
{
  let probe = BackfillMemoryProbe()
  let baseline = BackfillMemoryProbe.physicalFootprint()
  var configuration = Configuration()
  configuration.prepareDatabase { db in
    db.trace { event in
      if String(describing: event).contains("UPDATE documents SET headings") {
        probe.recordUpdate(footprint: BackfillMemoryProbe.physicalFootprint())
      }
    }
  }
  let migrationQueue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
  defer { try? migrationQueue.close() }
  try IndexDatabase.makeMigrator().migrate(migrationQueue)
  let snapshot = probe.snapshot()
  let delta = snapshot.peakFootprint > baseline ? snapshot.peakFootprint - baseline : 0
  return BackfillMeasurement(updateCount: snapshot.updateCount, backfillDelta: delta)
}

private func makePaddedMarkdownFixture(
  heading: String, needle: String, exactByteCount: Int
) -> String {
  let prefix = "# \(heading)\n\n\(needle) "
  precondition(exactByteCount >= prefix.utf8.count)
  return prefix + String(repeating: " ", count: exactByteCount - prefix.utf8.count)
}

private actor StagedReadTracker {
  private(set) var completedReads = 0
  private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

  func recordReadFinished() {
    completedReads += 1
    let ready = waiters.filter { $0.target <= completedReads }
    waiters.removeAll { $0.target <= completedReads }
    for waiter in ready {
      waiter.continuation.resume()
    }
  }

  func waitForCompletedReads(_ target: Int) async {
    guard completedReads < target else { return }
    await withCheckedContinuation { continuation in
      waiters.append((target: target, continuation: continuation))
    }
  }
}

private final class BackfillMemoryProbe: Sendable {
  private struct State: Sendable {
    var updateCount = 0
    var peakFootprint: UInt64 = 0
  }

  private let state = Mutex(State())

  func recordUpdate(footprint: UInt64) {
    state.withLock { state in
      state.updateCount += 1
      if footprint > state.peakFootprint {
        state.peakFootprint = footprint
      }
    }
  }

  func snapshot() -> (updateCount: Int, peakFootprint: UInt64) {
    state.withLock { ($0.updateCount, $0.peakFootprint) }
  }

  static func physicalFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    precondition(status == KERN_SUCCESS, "Cannot measure the test process's physical footprint")
    return info.phys_footprint
  }
}
