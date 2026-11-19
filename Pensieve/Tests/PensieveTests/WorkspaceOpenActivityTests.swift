import Synchronization
import XCTest

@testable import Pensieve

/// Regression guards for the open-flow activity presentation: EVERY exit from the
/// background workspace build must tear the `.opening`/`.indexing` spinner down.
/// Before the generation-guarded terminal clear, two real routes left the sidebar
/// stuck on "Opening Workspace" forever:
///   1. an ad-hoc file opened mid-walk fails `matchesCurrentWorkspace` → bare return;
///   2. `refresh(force:)` (file create, exclusion edit, trash/delete) cancels the build task via
///      `applyRefresh` without ever owning the activity display.
@MainActor
final class WorkspaceOpenActivityTests: XCTestCase {
  func testOversizedPresentationCacheIsNotDecodedOnTheOpeningThread() throws {
    let folder = try makeTemporaryFolder()
    let support = try makeTemporaryFolder(prefix: "PensieveOversizedCacheTests")
    defer {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: support)
    }
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    let store = WorkspaceCacheStore(baseDirectory: support)
    let cacheURL = store.workspaceScansURL(for: identity)
    try FileManager.default.createDirectory(
      at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0, count: 65_537).write(to: cacheURL)

    XCTAssertNil(try store.readWorkspaceScans(for: identity))
  }

  /// Until 2026-11-19 a tree past the launch budget was not cached at all, so a large workspace
  /// paid the full validation walk before its sidebar showed anything, on every open. Such a tree
  /// is now cached for the off-main decode, while the launch-path read still refuses it.
  func testWorkspaceTreeOverTheLaunchBudgetIsCachedForTheDeferredDecode() throws {
    let folder = try makeTemporaryFolder()
    let support = try makeTemporaryFolder(prefix: "PensieveOversizedCacheWriteTests")
    defer {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: support)
    }
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    let store = WorkspaceCacheStore(baseDirectory: support)
    let scans = [WorkspaceScan(documents: [], rootNode: Self.oversizedRoot(at: folder))]
    try store.writeWorkspaceScans(scans, for: identity)

    let cacheURL = store.workspaceScansURL(for: identity)
    let byteCount = try XCTUnwrap(
      try cacheURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    XCTAssertGreaterThan(byteCount, WorkspaceCacheStore.synchronousPresentationCacheBudget)
    XCTAssertNil(
      try store.readWorkspaceScans(for: identity),
      "the launch path must still refuse to decode a cache past its budget")
    XCTAssertTrue(store.hasDeferredWorkspaceScans(for: identity))
    let decoded = try XCTUnwrap(try store.readDeferredWorkspaceScans(for: identity))
    XCTAssertEqual(decoded.first?.rootNode.children?.count, 1_000)
  }

  /// The synchronous open path encodes on the main actor, so it writes only what the launch path
  /// can read back synchronously, and it never drops a large cache an off-main writer left.
  func testLaunchBudgetWriteSkipsALargeTreeAndKeepsTheDeferredCache() throws {
    let folder = try makeTemporaryFolder()
    let support = try makeTemporaryFolder(prefix: "PensieveLaunchBudgetWriteTests")
    defer {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: support)
    }
    let identity = WorkspaceIdentity.make(rootURL: folder, bookmarkData: nil)
    let store = WorkspaceCacheStore(baseDirectory: support)
    let scans = [WorkspaceScan(documents: [], rootNode: Self.oversizedRoot(at: folder))]

    try store.writeWorkspaceScansWithinLaunchBudget(scans, for: identity)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: store.workspaceScansURL(for: identity).path))

    try store.writeWorkspaceScans(scans, for: identity)
    try store.writeWorkspaceScansWithinLaunchBudget(scans, for: identity)
    XCTAssertTrue(store.hasDeferredWorkspaceScans(for: identity))
  }

  func testColdStartPublishesALargeCachedWorkspaceBeforeValidationWalkFinishes() async throws {
    let folder = try makeTemporaryFolder()
    let support = try makeTemporaryFolder(prefix: "PensieveLargeCachedWorkspaceTests")
    defer {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: support)
    }
    // Enough notes that the presentation cache cannot take the synchronous launch path.
    let noteCount = 400
    for index in 0..<noteCount {
      let name = String(format: "note-%04d-with-a-name-long-enough-to-grow-the-cache.md", index)
      try "# Note \(index)".write(
        to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    let store = WorkspaceCacheStore(baseDirectory: support)
    let substrate = WorkspaceSubstrate(store: store)
    let bookmarkStore = try temporaryBookmarkStore()
    let indexDatabase = IndexDatabase(
      databaseURL: support.appendingPathComponent("index.db", isDirectory: false))

    let warmState = AppState()
    let warmManager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: indexDatabase,
      bookmarkStore: bookmarkStore,
      workspaceSubstrate: substrate
    )
    warmManager.openInBackground(url: folder, into: warmState)
    await warmManager.waitForPendingWorkspaceBuild()
    await warmManager.waitForPendingIndexUpdate()
    let cacheBytes = try XCTUnwrap(Self.presentationCacheByteCount(under: support))
    XCTAssertGreaterThan(
      cacheBytes, WorkspaceCacheStore.synchronousPresentationCacheBudget,
      "the fixture must exercise the deferred decode, not the synchronous restore")

    let scanStarted = DispatchSemaphore(value: 0)
    let releaseScan = DispatchSemaphore(value: 0)
    defer { releaseScan.signal() }
    let coldState = AppState()
    let coldManager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: indexDatabase,
      bookmarkStore: bookmarkStore,
      workspaceBuilder: { roots, exclusions in
        scanStarted.signal()
        releaseScan.wait()
        return WorkspaceScanner.defaultBuilder(roots, exclusions)
      },
      workspaceSubstrate: substrate
    )

    coldManager.openInBackground(url: folder, into: coldState)
    XCTAssertTrue(
      coldState.documents.isEmpty,
      "a cache past the launch budget must not be decoded on the opening thread")
    XCTAssertEqual(scanStarted.wait(timeout: .now() + 1), .success)

    let deadline = ContinuousClock.now + .seconds(5)
    while coldState.documents.count < noteCount, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(
      coldState.documents.count, noteCount,
      "a large cached workspace must be usable while the validation walk is still blocked")
    XCTAssertNil(
      coldState.workspaceActivity,
      "stale-while-revalidate must not cover cached content with an opening spinner")

    releaseScan.signal()
    await coldManager.waitForPendingWorkspaceBuild()
    XCTAssertEqual(
      coldState.documents.count, noteCount,
      "the fresh walk must still publish after the deferred cache")
  }

  private static func oversizedRoot(at folder: URL) -> WorkspaceNode {
    let children = (0..<1_000).map { index in
      WorkspaceNode(
        id: "\(folder.path)/very-long-document-name-\(index)-for-presentation-cache.md",
        name: "very-long-document-name-\(index)-for-presentation-cache.md",
        kind: .foreignFile,
        url: nil,
        children: nil)
    }
    return WorkspaceNode(
      id: folder.path, name: "root", kind: .folder, url: folder, children: children)
  }

  private static func presentationCacheByteCount(under support: URL) -> Int? {
    let workspaces = support.appendingPathComponent("Workspaces", isDirectory: true)
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: workspaces, includingPropertiesForKeys: nil)
    else { return nil }
    return entries.lazy
      .map { $0.appendingPathComponent("workspace-tree.plist", isDirectory: false) }
      .compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
      .first
  }

  func testColdStartPublishesCachedWorkspaceBeforeValidationWalkFinishes() async throws {
    let folder = try makeTemporaryFolder()
    let support = try makeTemporaryFolder(prefix: "PensieveCachedWorkspaceSupportTests")
    defer {
      try? FileManager.default.removeItem(at: folder)
      try? FileManager.default.removeItem(at: support)
    }
    let noteURL = folder.appendingPathComponent("instant.md")
    try "# Cached immediately".write(to: noteURL, atomically: true, encoding: .utf8)

    let store = WorkspaceCacheStore(baseDirectory: support)
    let substrate = WorkspaceSubstrate(store: store)
    let bookmarkStore = try temporaryBookmarkStore()
    let indexDatabase = IndexDatabase(
      databaseURL: support.appendingPathComponent("index.db", isDirectory: false))

    let warmState = AppState()
    let warmManager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: indexDatabase,
      bookmarkStore: bookmarkStore,
      workspaceSubstrate: substrate
    )
    warmManager.open(url: folder, into: warmState)
    await warmManager.waitForPendingIndexUpdate()

    let scanStarted = DispatchSemaphore(value: 0)
    let releaseScan = DispatchSemaphore(value: 0)
    let coldState = AppState()
    let coldManager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: indexDatabase,
      bookmarkStore: bookmarkStore,
      workspaceBuilder: { roots, exclusions in
        scanStarted.signal()
        releaseScan.wait()
        return WorkspaceScanner.defaultBuilder(roots, exclusions)
      },
      workspaceSubstrate: substrate
    )

    let startedAt = ContinuousClock.now
    coldManager.openInBackground(url: folder, into: coldState)
    XCTAssertEqual(scanStarted.wait(timeout: .now() + 1), .success)
    let elapsedToUsableWorkspace = ContinuousClock.now - startedAt
    XCTAssertLessThan(
      elapsedToUsableWorkspace,
      .milliseconds(100),
      "the cached workspace must become usable in a fraction of a second"
    )
    XCTAssertEqual(
      coldState.documents.map(\.url),
      [noteURL.standardizedFileURL],
      "a cached workspace must be usable before background validation finishes"
    )
    XCTAssertNil(
      coldState.workspaceActivity,
      "stale-while-revalidate must not cover cached content with an opening spinner"
    )

    releaseScan.signal()
    await coldManager.waitForPendingWorkspaceBuild()
  }

  func testWorkspaceMismatchMidWalkClearsOpeningActivity() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try "# Alpha".write(
      to: folder.appendingPathComponent("alpha.md"), atomically: true, encoding: .utf8)
    let adHocURL = folder.appendingPathComponent("outside.md")
    try "# Outside".write(to: adHocURL, atomically: true, encoding: .utf8)

    let appState = AppState()
    let gate = DispatchSemaphore(value: 0)
    let manager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: IndexDatabase(
        databaseURL: folder.appendingPathComponent("index.db", isDirectory: false)),
      bookmarkStore: try temporaryBookmarkStore(),
      workspaceBuilder: { roots, exclusions in
        gate.wait()
        return WorkspaceScanner.defaultBuilder(roots, exclusions)
      },
      workspaceSubstrate: WorkspaceSubstrate(store: WorkspaceCacheStore(baseDirectory: folder))
    )

    manager.openInBackground(url: folder, into: appState)
    XCTAssertEqual(
      appState.workspaceActivity?.kind, .opening,
      "background open should present the honest .opening state while the walk runs")

    // The user opens an ad-hoc file while the walk is still in flight: the build's
    // captured openFile set no longer matches, so the task bails on the mismatch guard.
    appState.openFiles.append(DocumentRef(id: adHocURL.standardizedFileURL, isAdHoc: true))
    gate.signal()
    await manager.waitForPendingWorkspaceBuild()

    XCTAssertNil(
      appState.workspaceActivity,
      "a workspace-mismatch bailout must clear the activity — not leave 'Opening Workspace' stuck"
    )
  }

  func testRefreshCancellingBackgroundOpenClearsOpeningActivity() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try "# Alpha".write(
      to: folder.appendingPathComponent("alpha.md"), atomically: true, encoding: .utf8)

    let appState = AppState()
    let gate = DispatchSemaphore(value: 0)
    let walkCounter = WalkCallCounter()
    let manager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: IndexDatabase(
        databaseURL: folder.appendingPathComponent("index.db", isDirectory: false)),
      bookmarkStore: try temporaryBookmarkStore(),
      // Block ONLY the cold-open walk; the refresh below re-walks synchronously on the
      // main actor and must not deadlock against the gate.
      workspaceBuilder: { roots, exclusions in
        if walkCounter.increment() == 1 {
          gate.wait()
        }
        return WorkspaceScanner.defaultBuilder(roots, exclusions)
      },
      workspaceSubstrate: WorkspaceSubstrate(store: WorkspaceCacheStore(baseDirectory: folder))
    )

    manager.openInBackground(url: folder, into: appState)
    XCTAssertEqual(appState.workspaceActivity?.kind, .opening)

    try FileManager.default.removeItem(at: folder.appendingPathComponent("alpha.md"))

    // A forced refresh (file create / exclusion edit / trash-delete) cancels the in-flight build via
    // applyRefresh without taking over the activity presentation.
    manager.refresh(into: appState, force: true)
    gate.signal()
    await manager.waitForPendingWorkspaceBuild()
    await manager.waitForPendingIndexUpdate()

    XCTAssertNil(
      appState.workspaceActivity,
      "a build cancelled by refresh must clear the activity — not leave 'Opening Workspace' stuck"
    )
  }

  func testCompletedBackgroundOpenStillEndsWithNoActivity() async throws {
    let folder = try makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try "# Alpha".write(
      to: folder.appendingPathComponent("alpha.md"), atomically: true, encoding: .utf8)

    let appState = AppState()
    let manager = FolderManager(
      metadataStore: temporaryMetadataStore(),
      indexDatabase: IndexDatabase(
        databaseURL: folder.appendingPathComponent("index.db", isDirectory: false)),
      bookmarkStore: try temporaryBookmarkStore(),
      workspaceSubstrate: WorkspaceSubstrate(store: WorkspaceCacheStore(baseDirectory: folder))
    )

    manager.openInBackground(url: folder, into: appState)
    await manager.waitForPendingWorkspaceBuild()
    await manager.waitForPendingIndexUpdate()

    XCTAssertNil(appState.workspaceActivity)
    XCTAssertEqual(appState.allDocuments.count, 1)
  }

  private func makeTemporaryFolder(prefix: String = "PensieveOpenActivityTests") throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private func temporaryMetadataStore() -> WorkspaceMetadataStore {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "PensieveOpenActivityMetadataTests-\(UUID().uuidString)", isDirectory: true)
    return WorkspaceMetadataStore(
      metadataURL: folder.appendingPathComponent("workspace.json", isDirectory: false))
  }

  private func temporaryBookmarkStore() throws -> BookmarkStore {
    BookmarkStore(defaults: makeEphemeralDefaults(prefix: "PensieveOpenActivityBookmarkTests"))
  }
}

/// Thread-safe walk counter for the `@Sendable` builder closure (mirrors the pattern in
/// `IndexDatabaseV2StatsTests`).
private final class WalkCallCounter: Sendable {
  private struct State: Sendable {
    var count = 0
  }
  private let state = Mutex(State())

  @discardableResult
  func increment() -> Int {
    return state.withLock { state in
      state.count += 1
      return state.count
    }
  }
}
