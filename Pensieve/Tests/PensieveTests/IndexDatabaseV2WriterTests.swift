import GRDB
import XCTest

@testable import Pensieve

@MainActor
final class IndexDatabaseV2WriterTests: XCTestCase {
  func testFolderManagerColdScanWritesWorkspaceAndDocumentsRows() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let nested = folder.appendingPathComponent("Nested", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

    let alphaBody = "# Alpha Title\n\nalpha body"
    let betaBody = "beta body without heading"
    let alphaURL = folder.appendingPathComponent("alpha.md")
    let betaURL = nested.appendingPathComponent("beta.markdown")
    try alphaBody.write(to: alphaURL, atomically: true, encoding: .utf8)
    try betaBody.write(to: betaURL, atomically: true, encoding: .utf8)

    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    let appState = AppState()
    let indexDatabase = IndexDatabase(databaseURL: databaseURL)
    let manager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: indexDatabase,
      bookmarkStore: temporaryBookmarkStore(),
      workspaceSubstrate: WorkspaceSubstrate(store: WorkspaceCacheStore(baseDirectory: folder))
    )

    manager.openInBackground(url: folder, into: appState)
    await manager.waitForPendingWorkspaceBuild()
    await manager.waitForPendingWorkspaceIndexWrite()

    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: appState.bookmarkData)
    let workspaces = try readWorkspaces(at: databaseURL)
    XCTAssertEqual(workspaces.count, 1)
    XCTAssertEqual(workspaces.first?.workspaceID, identity.workspaceID)
    XCTAssertEqual(workspaces.first?.canonicalPath, folder.standardizedFileURL.path)
    XCTAssertEqual(workspaces.first?.bookmarkHash, identity.rootBookmarkHash)
    XCTAssertEqual(workspaces.first?.status, "active")
    XCTAssertEqual(workspaces.first?.firstSeenAt, workspaces.first?.lastSeenAt)

    let documents = try readDocuments(at: databaseURL)
    XCTAssertEqual(Set(documents.map(\.path)), ["alpha.md", "Nested/beta.markdown"])
    let alpha = try XCTUnwrap(documents.first { $0.path == "alpha.md" })
    XCTAssertEqual(alpha.workspaceID, identity.workspaceID)
    XCTAssertEqual(alpha.title, "Alpha Title")
    XCTAssertEqual(alpha.body, alphaBody)
    XCTAssertEqual(alpha.mtime, try fileMTime(alphaURL))
    XCTAssertEqual(alpha.size, try fileSize(alphaURL))
    XCTAssertEqual(alpha.isAdHoc, 0)
    XCTAssertGreaterThan(alpha.indexedAt, 0)
    XCTAssertTrue(workspaces.contains { $0.workspaceID == alpha.workspaceID })

    let beta = try XCTUnwrap(documents.first { $0.path == "Nested/beta.markdown" })
    XCTAssertEqual(beta.title, "beta")
    XCTAssertEqual(beta.body, betaBody)
  }

  func testIndexDatabaseV2WriterUpdatesExistingDocumentRows() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    let noteURL = folder.appendingPathComponent("note.md")
    try "old body".write(to: noteURL, atomically: true, encoding: .utf8)

    let database = IndexDatabase(databaseURL: databaseURL)
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: 10)
    )

    try "# New Title\n\nnew body with more bytes".write(
      to: noteURL, atomically: true, encoding: .utf8)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: 20)
    )

    let documents = try readDocuments(at: databaseURL)
    XCTAssertEqual(documents.count, 1)
    let row = try XCTUnwrap(documents.first)
    XCTAssertEqual(row.path, "note.md")
    XCTAssertEqual(row.title, "New Title")
    XCTAssertEqual(row.body, "# New Title\n\nnew body with more bytes")
    XCTAssertEqual(row.mtime, try fileMTime(noteURL))
    XCTAssertEqual(row.size, try fileSize(noteURL))
    XCTAssertEqual(row.indexedAt, 20)
  }

  func testIndexDatabaseV2WriterInsertsNewDocumentsOnRescan() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    try "alpha body".write(
      to: folder.appendingPathComponent("alpha.md"), atomically: true, encoding: .utf8)

    let database = IndexDatabase(databaseURL: databaseURL)
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: 30)
    )

    try "# Beta\n\nbeta body".write(
      to: folder.appendingPathComponent("beta.md"), atomically: true, encoding: .utf8)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: 40)
    )

    let documents = try readDocuments(at: databaseURL)
    XCTAssertEqual(Set(documents.map(\.path)), ["alpha.md", "beta.md"])
    XCTAssertEqual(documents.first { $0.path == "beta.md" }?.title, "Beta")
  }

  func testIndexDatabaseV2WriterDeletesMissingDocumentsOnRescan() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    let alphaURL = folder.appendingPathComponent("alpha.md")
    let betaURL = folder.appendingPathComponent("beta.md")
    try "alpha body".write(to: alphaURL, atomically: true, encoding: .utf8)
    try "beta body".write(to: betaURL, atomically: true, encoding: .utf8)

    let database = IndexDatabase(databaseURL: databaseURL)
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: 50)
    )

    try FileManager.default.removeItem(at: betaURL)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: 60)
    )

    let documents = try readDocuments(at: databaseURL)
    XCTAssertEqual(documents.map(\.path), ["alpha.md"])
    XCTAssertEqual(documents.first?.body, "alpha body")
  }

  /// A parent root whose every document lies under a newly mounted child root gets NO
  /// DocumentRefs from the scanner (the child's subtree is excluded from the parent's walk), so
  /// the parent never entered the per-workspace write loop and its old row for the same file
  /// survived next to the child's — a duplicate search hit. Fails without the mounted-root
  /// cleanup in `upsertWorkspace`: two rows remain, one under each workspace_id.
  func testIndexDatabaseV2WriterTombstonesParentRowsWhenAllItsDocumentsMoveToANestedRoot()
    async throws
  {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    let parentRoot = folder.appendingPathComponent("vibecrafted", isDirectory: true)
    let childRoot = parentRoot.appendingPathComponent("artifacts", isDirectory: true)
    try FileManager.default.createDirectory(at: childRoot, withIntermediateDirectories: true)
    try "child-artifact-token".write(
      to: childRoot.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)

    let database = IndexDatabase(databaseURL: databaseURL)
    try await writeCurrentScan(
      root: parentRoot,
      database: database,
      identity: WorkspaceIdentity.make(rootURL: parentRoot, bookmarkData: nil),
      lastSeenAt: Date(timeIntervalSince1970: 70)
    )
    let parentID = WorkspaceIdentity.make(rootURL: parentRoot, bookmarkData: nil).workspaceID
    XCTAssertEqual(
      try readDocuments(at: databaseURL).map { "\($0.workspaceID)|\($0.path)" },
      ["\(parentID)|artifacts/report.md"])

    let roots = [parentRoot.standardizedFileURL, childRoot.standardizedFileURL]
    let documents = WorkspaceScanner.build(rootURLs: roots, exclusions: []).flatMap(\.documents)
    XCTAssertEqual(documents.count, 1, "the scanner gives the parent root no documents")
    let appState = AppState()
    await database.upsertWorkspace(
      identity: WorkspaceIdentity.make(roots: roots, bookmarkData: nil),
      roots: roots,
      lastSeenAt: Date(timeIntervalSince1970: 80),
      documents: documents,
      appState: appState
    )
    XCTAssertNil(appState.lastError)

    let childID = WorkspaceIdentity.make(rootURL: childRoot, bookmarkData: nil).workspaceID
    XCTAssertEqual(
      try readDocuments(at: databaseURL).map { "\($0.workspaceID)|\($0.path)" },
      ["\(childID)|report.md"],
      "the parent's stale row is tombstoned; only the child root owns the file")
  }

  /// "Racily clean": a row whose body was read in the SAME second as the file's mtime cannot see
  /// a later same-size write within that second — whole-second mtime and size are unchanged. The
  /// stat-only skip in `prepareWorkspaceWritePlan` used to trust such a row forever, so the
  /// rescan below kept the stale body. Fails without the `indexed_at > mtime` condition: the
  /// stored body stays "aaaa".
  func testIndexDatabaseV2WriterRereadsASameSizeEditMadeInTheSecondTheRowWasRead() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    let noteURL = folder.appendingPathComponent("note.md")
    // A whole second well in the past, so the `now - mtime >= 2` settle check passes.
    let second = TimeInterval(Int(Date().timeIntervalSince1970) - 60)

    try "aaaa".write(to: noteURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: second + 0.2)], ofItemAtPath: noteURL.path)

    let database = IndexDatabase(databaseURL: databaseURL)
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    // The first index read happened inside the mtime's second.
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date(timeIntervalSince1970: second + 0.5)
    )
    XCTAssertEqual(try readDocuments(at: databaseURL).first?.body, "aaaa")

    // Same size, same whole-second mtime: only the content tells this edit apart.
    try "bbbb".write(to: noteURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: second + 0.7)], ofItemAtPath: noteURL.path)
    try await writeCurrentScan(
      root: folder,
      database: database,
      identity: identity,
      lastSeenAt: Date()
    )

    let row = try XCTUnwrap(try readDocuments(at: databaseURL).first)
    XCTAssertEqual(row.mtime, Int(second))
    XCTAssertEqual(row.body, "bbbb", "a same-size edit within the read's second is re-read")
  }

  /// What `AppController.reindexCreatedDocument(at:)` does after a document is created inside an
  /// already indexed workspace, driven through the same `IndexDatabase` call with the ref built
  /// by `appState.documentRef(for:)` for a file inside the mounted root. The new file is indexed
  /// AND its three siblings keep their rows and stay searchable. It used to go through
  /// `reindexInBackground(documents: [ref])`, which replaces the workspace and left only the new
  /// file in the index; with that call this test finds one row and no sibling.
  func testIndexingACreatedDocumentKeepsItsSiblingsIndexedAndSearchable() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let databaseURL = folder.appendingPathComponent("index.db", isDirectory: false)
    let root = folder.appendingPathComponent("workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in ["alpha", "beta", "gamma"] {
      try "siblingtoken \(name)only".write(
        to: root.appendingPathComponent("\(name).md"), atomically: true, encoding: .utf8)
    }

    // The workspace commit path, as a normal open runs it: rows under the per-root workspace id.
    let database = IndexDatabase(databaseURL: databaseURL)
    let identity = WorkspaceIdentity.make(rootURL: root, bookmarkData: nil)
    try await writeCurrentScan(
      root: root, database: database, identity: identity, lastSeenAt: Date())
    XCTAssertEqual(
      try readDocuments(at: databaseURL).map(\.path), ["alpha.md", "beta.md", "gamma.md"],
      "fixture precondition: the three siblings are indexed")

    let createdURL = root.appendingPathComponent("Untitled.md").standardizedFileURL
    try "createdtoken".write(to: createdURL, atomically: true, encoding: .utf8)
    let appState = AppState()
    appState.workspaceRoots = [WorkspaceRoot(id: root.standardizedFileURL)]
    let ref = appState.documentRef(for: createdURL)
    XCTAssertFalse(ref.isAdHoc, "fixture precondition: the created file is a workspace document")
    XCTAssertEqual(ref.rootURL?.standardizedFileURL, root.standardizedFileURL)

    let didWrite = await database.indexCreatedDocumentInBackground(ref, appState: appState)
    XCTAssertTrue(didWrite, "fixture precondition: the created document's index write committed")
    XCTAssertNil(appState.lastError)

    XCTAssertEqual(
      try readDocuments(at: databaseURL).map(\.path),
      ["Untitled.md", "alpha.md", "beta.md", "gamma.md"],
      "the created file is indexed and no sibling row is tombstoned")
    let scope =
      WorkspaceScanner.build(rootURLs: [root.standardizedFileURL], exclusions: [])
      .flatMap(\.documents)
    func names(_ query: String) -> Set<String> {
      Set(database.search(query: query, documents: scope).map(\.document.url.lastPathComponent))
    }
    XCTAssertEqual(names("createdtoken"), ["Untitled.md"])
    XCTAssertEqual(
      names("siblingtoken"), ["alpha.md", "beta.md", "gamma.md"],
      "creating a document must not drop its siblings from search")
  }

  // MARK: - Helpers

  private func writeCurrentScan(
    root: URL,
    database: IndexDatabase,
    identity: WorkspaceIdentity,
    lastSeenAt: Date
  ) async throws {
    let documents = WorkspaceScanner.build(rootURLs: [root], exclusions: [])
      .flatMap(\.documents)
    let appState = AppState()
    await database.upsertWorkspace(
      identity: identity,
      roots: [root.standardizedFileURL],
      lastSeenAt: lastSeenAt,
      documents: documents,
      appState: appState
    )
    XCTAssertNil(appState.lastError)
  }

  private func makeTemporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensieveIndexV2WriterTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private func temporaryMetadataStore() -> WorkspaceMetadataStore {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "PensieveIndexV2MetadataTests-\(UUID().uuidString)",
        isDirectory: true
      )
    return WorkspaceMetadataStore(
      metadataURL: folder.appendingPathComponent("workspace.json", isDirectory: false))
  }

  private func temporaryBookmarkStore() -> BookmarkStore {
    BookmarkStore(defaults: makeEphemeralDefaults(prefix: "PensieveIndexV2BookmarkTests"))
  }

  private func readWorkspaces(at databaseURL: URL) throws -> [WorkspaceRow] {
    let queue = try DatabaseQueue(path: databaseURL.path)
    return try queue.read { db in
      try WorkspaceRow.fetchAll(
        db,
        sql: """
          SELECT workspace_id, canonical_path, volume_resource_id, bookmark_hash,
                 first_seen_at, last_seen_at, status
          FROM workspaces
          ORDER BY workspace_id
          """)
    }
  }

  private func readDocuments(at databaseURL: URL) throws -> [DocumentRow] {
    let queue = try DatabaseQueue(path: databaseURL.path)
    return try queue.read { db in
      try DocumentRow.fetchAll(
        db,
        sql: """
          SELECT workspace_id, path, title, body, mtime, size, is_ad_hoc, indexed_at
          FROM documents
          ORDER BY path
          """)
    }
  }

  private func fileMTime(_ url: URL) throws -> Int {
    let date = try url.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate
    return Int(try XCTUnwrap(date).timeIntervalSince1970)
  }

  private func fileSize(_ url: URL) throws -> Int {
    try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
  }
}

private struct WorkspaceRow: FetchableRecord {
  var workspaceID: String
  var canonicalPath: String
  var volumeResourceID: String?
  var bookmarkHash: String?
  var firstSeenAt: Int
  var lastSeenAt: Int
  var status: String

  init(row: Row) throws {
    workspaceID = row["workspace_id"]
    canonicalPath = row["canonical_path"]
    volumeResourceID = row["volume_resource_id"]
    bookmarkHash = row["bookmark_hash"]
    firstSeenAt = row["first_seen_at"]
    lastSeenAt = row["last_seen_at"]
    status = row["status"]
  }
}

private struct DocumentRow: FetchableRecord {
  var workspaceID: String
  var path: String
  var title: String
  var body: String
  var mtime: Int
  var size: Int
  var isAdHoc: Int
  var indexedAt: Int

  init(row: Row) throws {
    workspaceID = row["workspace_id"]
    path = row["path"]
    title = row["title"]
    body = row["body"]
    mtime = row["mtime"]
    size = row["size"]
    isAdHoc = row["is_ad_hoc"]
    indexedAt = row["indexed_at"]
  }
}
