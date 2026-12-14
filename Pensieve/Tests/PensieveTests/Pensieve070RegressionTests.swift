import AppKit
import GRDB
import XCTest

@testable import Pensieve

@MainActor
final class Pensieve070RegressionTests: XCTestCase {
  private struct SQLiteFixture {
    let root: URL
    var databaseURL: URL { root.appendingPathComponent("index.db") }

    init() throws {
      root =
        FileManager.default.temporaryDirectory
        .appendingPathComponent("Pensieve070Regression-\(UUID())", isDirectory: true)
        .standardizedFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  func testB2V3PurgesLegacyOrphanRowsAndPreservesValidDocumentsAndRevisionsTrigger() throws {
    let fixture = try SQLiteFixture()
    defer { fixture.cleanup() }

    var config = Configuration()
    config.foreignKeysEnabled = false
    let seedQueue = try DatabaseQueue(path: fixture.databaseURL.path, configuration: config)
    try IndexDatabase.makeMigrator().migrate(seedQueue, upTo: "b2_v2_external_content_fts")

    try seedQueue.write { db in
      try db.execute(
        sql: """
          INSERT INTO workspaces (workspace_id, canonical_path, first_seen_at, last_seen_at, status)
          VALUES ('valid-ws', '/tmp/valid-ws', 100, 200, 'active');

          INSERT INTO documents (id, workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES (1, 'valid-ws', 'keep.md', 'Keep', 'kept body', 200, 9, 0, 200);

          INSERT INTO document_revisions (document_id, revision_at, body_hash)
          VALUES (1, 200, 'rev-keep');

          INSERT INTO document_chunks (document_id, chunk_index, chunk_text, chunk_hash)
          VALUES (1, 0, 'kept body', 'hash-keep');

          INSERT INTO scan_sessions (
            workspace_id, started_at, finished_at, trigger,
            scanner_version, fingerprint_hash, file_count, folder_count, duration_ms
          ) VALUES ('valid-ws', 100, 200, 'cold_scan', 2, 'fp-valid', 1, 1, 10);

          INSERT INTO workspace_stats (
            workspace_id, file_count, folder_count, last_scan_at, last_indexed_at, index_health
          ) VALUES ('valid-ws', 1, 1, 200, 200, 'green');

          INSERT INTO workspace_stats (
            workspace_id, file_count, folder_count, last_scan_at, last_indexed_at, index_health
          ) VALUES ('0b5116086ad0eb78', 12485, 412, 1783887526, 1783887526, 'green');

          INSERT INTO scan_sessions (
            workspace_id, started_at, finished_at, trigger,
            scanner_version, fingerprint_hash, file_count, folder_count, duration_ms
          ) VALUES ('0b5116086ad0eb78', 1783887500, 1783887526, 'cold_scan', 2, 'fp-orphan', 12485, 412, 26000);

          INSERT INTO documents (id, workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at)
          VALUES (99, 'orphan-doc-ws', 'ghost.md', 'Ghost', 'orphan body', 100, 11, 0, 100);

          INSERT INTO document_revisions (document_id, revision_at, body_hash)
          VALUES (99, 100, 'rev-orphan-doc');

          INSERT INTO document_chunks (document_id, chunk_index, chunk_text, chunk_hash)
          VALUES (99, 0, 'orphan chunk', 'hash-orphan-doc');

          INSERT INTO document_revisions (document_id, revision_at, body_hash)
          VALUES (777, 100, 'rev-dangling');

          INSERT INTO document_chunks (document_id, chunk_index, chunk_text, chunk_hash)
          VALUES (777, 0, 'dangling chunk', 'hash-dangling');
          """)
    }

    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let state = AppState()
    database.open(into: state)
    XCTAssertNil(state.lastError)
    XCTAssertNil(state.currentError)

    let verifyQueue = try DatabaseQueue(path: fixture.databaseURL.path)
    try verifyQueue.read { db in
      let fkViolations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
      XCTAssertTrue(fkViolations.isEmpty, "Expected zero FK violations after b2_v3 migration")

      let applied = try String.fetchOne(
        db,
        sql:
          "SELECT identifier FROM grdb_migrations WHERE identifier = 'b2_v3_document_chunk_embeddings'"
      )
      XCTAssertEqual(applied, "b2_v3_document_chunk_embeddings")

      XCTAssertEqual(
        try String.fetchAll(db, sql: "SELECT workspace_id FROM workspace_stats"), ["valid-ws"])
      XCTAssertEqual(
        try String.fetchAll(db, sql: "SELECT workspace_id FROM scan_sessions"), ["valid-ws"])
      XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM documents"), [1])
      XCTAssertEqual(
        try Int.fetchAll(db, sql: "SELECT document_id FROM document_revisions"), [1])
      XCTAssertEqual(
        try Int.fetchAll(db, sql: "SELECT document_id FROM document_chunks"), [1])
    }

    try verifyQueue.write { db in
      try db.execute(sql: "DELETE FROM documents WHERE id = 1")
      XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM document_revisions"), 0)
      XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM document_chunks"), 0)
    }
  }

  func testStatsAndScanSessionWritersSkipMissingWorkspaceParentWithoutError() async throws {
    let fixture = try SQLiteFixture()
    defer { fixture.cleanup() }

    let database = IndexDatabase(databaseURL: fixture.databaseURL)
    let state = AppState()
    database.open(into: state)
    XCTAssertNil(state.lastError)

    let started = Date(timeIntervalSince1970: 1_000)
    let finished = Date(timeIntervalSince1970: 1_001)
    await database.appendScanSession(
      workspaceID: "missing-workspace",
      trigger: "cold_scan",
      startedAt: started,
      finishedAt: finished,
      scannerVersion: 2,
      fingerprintHash: "fp",
      fileCount: 3,
      folderCount: 1,
      durationMs: 1_000,
      appState: state
    )
    await database.refreshWorkspaceStats(
      workspaceID: "missing-workspace",
      fileCount: 3,
      folderCount: 1,
      fingerprintMatches: true,
      appState: state
    )

    XCTAssertNil(state.lastError)
    XCTAssertNil(state.currentError)

    let verifyQueue = try DatabaseQueue(path: fixture.databaseURL.path)
    try await verifyQueue.read { db in
      XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM scan_sessions"), 0)
      XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workspace_stats"), 0)
    }
  }

  func testAssertWindowChromeRestoresOpaqueTitlebarForNativeLiquidGlassPocketAndTabInset() {
    let sceneWindow = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
      styleMask: WindowChromeRecipe.documentStyleMask,
      backing: .buffered,
      defer: true
    )
    sceneWindow.isReleasedWhenClosed = false
    sceneWindow.titlebarAppearsTransparent = true
    defer { sceneWindow.close() }

    XCTAssertTrue(sceneWindow.styleMask.contains(.fullSizeContentView))
    XCTAssertTrue(sceneWindow.titlebarAppearsTransparent)

    let firstCorrected = WindowChromeRecipe.assertWindowChrome(on: sceneWindow, for: .graphite)
    XCTAssertTrue(firstCorrected)
    if WindowChromeRecipe.webContentInsetsOwnedByOS {
      XCTAssertFalse(
        sceneWindow.titlebarAppearsTransparent,
        "Scene window must keep non-transparent titlebar so native scrolling Liquid Glass and WebKit pocket stay active"
      )
    }

    let steadyStateCorrected = WindowChromeRecipe.assertWindowChrome(
      on: sceneWindow, for: .graphite)
    XCTAssertFalse(steadyStateCorrected, "Steady-state chrome pass must report no mutation")

    let tabAccessory = NSTitlebarAccessoryViewController()
    tabAccessory.layoutAttribute = .bottom
    tabAccessory.view = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 36))
    sceneWindow.addTitlebarAccessoryViewController(tabAccessory)
    XCTAssertEqual(WindowChromeRecipe.belowToolbarChromeHeight(in: sceneWindow), 36)
    XCTAssertEqual(
      WindowChromeRecipe.sidebarBelowToolbarInset(
        in: sceneWindow, floatingSidebarClearsTabBar: true),
      0,
      "Tahoe floating sidebar capsule must not add a 36 pt gap under the traffic lights")
    XCTAssertEqual(
      WindowChromeRecipe.sidebarBelowToolbarInset(
        in: sceneWindow, floatingSidebarClearsTabBar: false),
      36,
      "Pre-26 full-width tab bar still clears the sidebar header")
  }

  func testToggleSidebarFlipsWindowSidebarVisibilityState() {
    let state = AppState()
    let controller = AppController(appState: state, importsFoldersInBackground: false)
    XCTAssertTrue(state.sidebarVisible)
    controller.toggleSidebar()
    XCTAssertFalse(state.sidebarVisible)
    controller.toggleSidebar()
    XCTAssertTrue(state.sidebarVisible)
  }
}
