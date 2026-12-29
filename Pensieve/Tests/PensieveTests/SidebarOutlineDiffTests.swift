import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import Pensieve

/// Pins W1-01: the sidebar publishes a flattened snapshot of the workspace tree
/// computed OFF the main actor. A 5k-node republish must never run the flatten
/// under `MainActor.assumeIsolated` — the probe seam below records every flatten
/// invocation the same way `OpenFileFastPathTests` probes `standardizeFileURL`.
/// A stale tree for a moment is legal; a beachball is not.
@MainActor
final class SidebarOutlineDiffTests: XCTestCase {
  func testNativeListDoesNotBuildEveryConditionalRowToDiscoverRowCounts() {
    let fixture = makeExpandedTree(folderCount: 50, documentsPerFolder: 100)
    let rows = flattenWorkspaceTree(fixture.tree, expandedNodeIDs: fixture.expandedNodeIDs)
    let probe = ListRowProbe()
    let host = NSHostingView(
      rootView: SidebarWorkspaceList(rows: rows) { row in
        probe.content(for: row)
      })
    host.frame = NSRect(x: 0, y: 0, width: 260, height: 500)
    // No NSWindow, ordering, desktop profile or native presentation. This still
    // reaches SwiftUI's actual OutlineListCoordinator and its row census.
    host.layoutSubtreeIfNeeded()

    let outline = findOutline(in: host)
    XCTAssertNotNil(outline, "the probe must reach the native outline, not just the flatten")
    XCTAssertEqual(outline?.numberOfRows, rows.count, "every flattened row must remain navigable")
    XCTAssertLessThan(
      probe.count, 100,
      "a 500pt list must not construct 5,050 conditional rows to count its children")
    // Ask AppKit for both ends of the list. Laziness must preserve real cells
    // and the ability to reach a document beyond the initial viewport.
    let firstCell = outline?.view(atColumn: 0, row: 0, makeIfNecessary: true)
    let lastCell = outline?.view(atColumn: 0, row: rows.count - 1, makeIfNecessary: true)
    firstCell?.layoutSubtreeIfNeeded()
    lastCell?.layoutSubtreeIfNeeded()
    XCTAssertNotNil(firstCell)
    XCTAssertNotNil(lastCell)
    XCTAssertGreaterThan(probe.count, 0, "real cell requests must evaluate row content")
    XCTAssertLessThan(probe.count, 100, "two cell requests must not realize the whole workspace")
    print("[pensieve-trace] native-sidebar rows=\(rows.count) rowBodies=\(probe.count)")
  }

  func testWorkspaceClickTransfersClipOnceAcrossNativeLists() async throws {
    let workspace = WorkspaceStore()
    let fixture = makeExpandedTree(folderCount: 2, documentsPerFolder: 100)
    workspace.expandedNodeIDs = fixture.expandedNodeIDs
    let rows = flattenWorkspaceTree(fixture.tree, expandedNodeIDs: workspace.expandedNodeIDs)
    let target = DocumentIdentity.file(URL(fileURLWithPath: "/workspace/folder-1/doc-27.md"))
    let source = SidebarViewport()
    let destination = SidebarViewport()

    func host(_ viewport: SidebarViewport, document: DocumentIdentity?) throws -> NSView {
      let host = NSHostingView(
        rootView: SidebarWorkspaceList(rows: rows) { row in
          Text(row.node.name)
            .background(
              SidebarClipProbe(
                viewport: viewport, workspace: workspace, list: .workspace,
                document: document, transfer: workspace.sidebarTransfer))
        })
      host.frame = NSRect(x: 0, y: 0, width: 260, height: 500)
      host.layoutSubtreeIfNeeded()
      let outline = try XCTUnwrap(findOutline(in: host))
      let cell = try XCTUnwrap(outline.view(atColumn: 0, row: 0, makeIfNecessary: true))
      cell.layoutSubtreeIfNeeded()
      outline.layoutSubtreeIfNeeded()
      return host
    }

    let first = try host(source, document: nil)
    defer { withExtendedLifetime(first) {} }
    let scroll = try XCTUnwrap(source.scroll)
    let table = try XCTUnwrap(scroll.documentView as? NSTableView)
    let clicked = table.rect(ofRow: 129).minY
    scroll.contentView.scroll(to: NSPoint(x: 0, y: clicked - 143))
    let start = scroll.contentView.bounds.minY
    XCTAssertGreaterThan(start, 1000)
    XCTAssertEqual(clicked - start, 143, accuracy: 1)
    workspace.sidebarTransfer = try XCTUnwrap(source.transfer(to: target, list: .workspace))
    let second = try host(destination, document: target)
    defer { withExtendedLifetime(second) {} }
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    let other = try XCTUnwrap(destination.scroll)
    XCTAssertFalse(scroll === other)
    XCTAssertEqual(other.contentView.bounds.minY, start, accuracy: 1)
    let destinationTable = try XCTUnwrap(other.documentView as? NSTableView)
    XCTAssertEqual(
      destinationTable.rect(ofRow: 129).minY - other.contentView.bounds.minY, 143, accuracy: 1)
    XCTAssertNil(workspace.sidebarTransfer)
    other.contentView.scroll(to: NSPoint(x: 0, y: 205))
    second.layoutSubtreeIfNeeded()
    await Task.yield()
    XCTAssertEqual(other.contentView.bounds.minY, 205, accuracy: 1)
    XCTAssertEqual(scroll.contentView.bounds.minY, start, accuracy: 1)
  }

  func testSidebarTransferRejectsWrongDocumentListAndSupersededClick() throws {
    let workspace = WorkspaceStore()
    let viewport = SidebarViewport()
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
    let table = NSTableView()
    scroll.documentView = table
    viewport.scroll = scroll
    let target = DocumentIdentity.untitled(UUID())
    let request = SidebarViewport.Transfer(
      destination: target, list: .workspace, offset: 320, rows: 80)
    workspace.sidebarTransfer = request
    viewport.restore(request, in: workspace, list: .search, document: target)
    viewport.restore(request, in: workspace, list: .workspace, document: nil)
    viewport.restore(request, in: workspace, list: .workspace, document: target)
    XCTAssertEqual(workspace.sidebarTransfer, request, "An empty list cannot consume the transfer")
    let next = SidebarViewport.Transfer(
      destination: target, list: .workspace, offset: 510, rows: 80)
    workspace.sidebarTransfer = next
    viewport.restore(request, in: workspace, list: .workspace, document: target)
    XCTAssertEqual(workspace.sidebarTransfer, next)
    workspace.expandedNodeIDs.insert("another-folder")
    XCTAssertNil(workspace.sidebarTransfer, "A new tree layout invalidates the old clip")
  }

  private func findOutline(in view: NSView) -> NSOutlineView? {
    if let outline = view as? NSOutlineView { return outline }
    for child in view.subviews {
      if let outline = findOutline(in: child) { return outline }
    }
    return nil
  }

  func testPublishDoesNotFlattenUnderMainActorAssumeIsolated() throws {
    let probe = FlattenProbe()
    let store = WorkspaceTreeSnapshotStore(flatten: probe.flatten)
    let fixture = makeExpandedTree(folderCount: 50, documentsPerFolder: 100)

    let start = ContinuousClock.now
    store.publish(
      tree: fixture.tree,
      expandedNodeIDs: fixture.expandedNodeIDs,
      includeForeignFiles: false
    )
    let elapsed = ContinuousClock.now - start

    XCTAssertEqual(
      probe.callCount,
      0,
      "publish must only record the request; flattening inline is the outline-diff beachball"
    )
    XCTAssertEqual(
      probe.mainActorAssumeIsolatedCallCount,
      0,
      "flatten ran under MainActor.assumeIsolated during publish — the walk is back on main"
    )
    XCTAssertLessThan(
      elapsed,
      .milliseconds(50),
      "5k-node publish must stay a store-and-trigger on the caller; elapsed \(elapsed)"
    )
  }

  func testFiveThousandNodeRepublishFlattensOffMainActor() async throws {
    let probe = FlattenProbe()
    let store = WorkspaceTreeSnapshotStore(flatten: probe.flatten)
    let fixture = makeExpandedTree(folderCount: 50, documentsPerFolder: 100)
    let expectedRowCount = 50 + 5_000

    store.publish(
      tree: fixture.tree,
      expandedNodeIDs: fixture.expandedNodeIDs,
      includeForeignFiles: false
    )

    try await waitForSnapshot(store, expectedRowCount: expectedRowCount)

    XCTAssertGreaterThan(probe.callCount, 0, "the republish must reach the flatten seam")
    XCTAssertEqual(
      probe.mainActorAssumeIsolatedCallCount,
      0,
      "flatten ran under MainActor.assumeIsolated \(probe.mainActorAssumeIsolatedCallCount)x "
        + "during a 5k-node republish — the outline-diff beachball is back"
    )
    XCTAssertEqual(
      store.rows,
      flattenWorkspaceTree(fixture.tree, expandedNodeIDs: fixture.expandedNodeIDs),
      "the published snapshot must equal the deterministic flatten of the republished tree"
    )
    print(
      "[pensieve-trace] sidebar-outline-diff nodes=\(expectedRowCount) "
        + "flattenCalls=\(probe.callCount) "
        + "mainActorAssumeIsolatedCalls=\(probe.mainActorAssumeIsolatedCallCount)"
    )
  }

  func testBackToBackRepublishesCoalesceToLatestTree() async throws {
    let probe = FlattenProbe()
    let store = WorkspaceTreeSnapshotStore(flatten: probe.flatten)
    let stale = makeExpandedTree(folderCount: 50, documentsPerFolder: 100)
    let latest = makeExpandedTree(folderCount: 2, documentsPerFolder: 3)

    // No suspension between the two publishes: the pump can only take a request
    // after the main actor yields, so latest-wins must collapse the stale 5k
    // republish entirely instead of flattening it on the way to the new tree.
    store.publish(
      tree: stale.tree,
      expandedNodeIDs: stale.expandedNodeIDs,
      includeForeignFiles: false
    )
    store.publish(
      tree: latest.tree,
      expandedNodeIDs: latest.expandedNodeIDs,
      includeForeignFiles: false
    )

    try await waitForSnapshot(store, expectedRowCount: 2 + 6)

    XCTAssertEqual(probe.callCount, 1, "the superseded republish must never be flattened")
    XCTAssertEqual(probe.mainActorAssumeIsolatedCallCount, 0)
    XCTAssertEqual(
      store.rows,
      flattenWorkspaceTree(latest.tree, expandedNodeIDs: latest.expandedNodeIDs)
    )
  }

  func testRepublishingAnEmptyTreeClearsTheSnapshot() async throws {
    let store = WorkspaceTreeSnapshotStore()
    let fixture = makeExpandedTree(folderCount: 2, documentsPerFolder: 3)

    store.publish(
      tree: fixture.tree,
      expandedNodeIDs: fixture.expandedNodeIDs,
      includeForeignFiles: false
    )
    try await waitForSnapshot(store, expectedRowCount: 2 + 6)

    store.publish(tree: [], expandedNodeIDs: [], includeForeignFiles: false)
    try await waitForSnapshot(store, expectedRowCount: 0)

    XCTAssertTrue(store.rows.isEmpty)
  }

  /// Waits for the asynchronously published snapshot. The store is
  /// latest-wins and hops through a detached task, so assertions poll with a
  /// deadline instead of assuming a fixed number of runloop turns.
  private func waitForSnapshot(
    _ store: WorkspaceTreeSnapshotStore,
    expectedRowCount: Int,
    timeout: Duration = .seconds(5)
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while store.rows.count != expectedRowCount {
      guard ContinuousClock.now < deadline else {
        XCTFail(
          "snapshot never published \(expectedRowCount) rows "
            + "(have \(store.rows.count)) within \(timeout)"
        )
        return
      }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  /// A fully expanded forest of `folderCount` folders with
  /// `documentsPerFolder` markdown documents each, so every node is visible and
  /// the flatten walks the whole tree.
  private func makeExpandedTree(
    folderCount: Int,
    documentsPerFolder: Int
  ) -> (tree: [WorkspaceNode], expandedNodeIDs: Set<WorkspaceNode.ID>) {
    var expandedNodeIDs: Set<WorkspaceNode.ID> = []
    let tree: [WorkspaceNode] = (0..<folderCount).map { folderIndex in
      let folderID = "folder-\(folderIndex)"
      expandedNodeIDs.insert(folderID)
      let children: [WorkspaceNode] = (0..<documentsPerFolder).map { documentIndex in
        WorkspaceNode(
          id: "\(folderID)/doc-\(documentIndex)",
          name: "doc-\(documentIndex).md",
          kind: .document,
          url: URL(fileURLWithPath: "/workspace/\(folderID)/doc-\(documentIndex).md"),
          children: nil
        )
      }
      return WorkspaceNode(
        id: folderID,
        name: folderID,
        kind: .folder,
        url: URL(fileURLWithPath: "/workspace/\(folderID)"),
        children: children
      )
    }
    return (tree, expandedNodeIDs)
  }
}

@MainActor
private final class ListRowProbe {
  var count = 0

  @ViewBuilder
  func content(for row: FlattenedWorkspaceRow) -> some View {
    let _ = record()
    // Match the shipped workspaceRowView's conditional result shape.
    if row.node.kind == .document {
      Button(row.node.name) {}.onHover { _ in }
    } else if row.node.kind == .foreignFile {
      Text(row.node.name)
    } else {
      Button(row.node.name) {}
    }
  }

  private func record() { count += 1 }
}

/// Records how often and on which thread the snapshot store invokes its flatten
/// closure. `@unchecked` because the counters are NSLock-guarded and the probe
/// deliberately crosses the actor boundary the store is supposed to use.
private final class FlattenProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCallCount = 0
  private var recordedMainActorAssumeIsolatedCallCount = 0

  var callCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return recordedCallCount
  }

  var mainActorAssumeIsolatedCallCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return recordedMainActorAssumeIsolatedCallCount
  }

  func flatten(
    _ roots: [WorkspaceNode],
    _ expandedNodeIDs: Set<WorkspaceNode.ID>,
    _ includeForeignFiles: Bool
  ) -> [FlattenedWorkspaceRow] {
    lock.lock()
    recordedCallCount += 1
    lock.unlock()
    // A1: the 5k-node walk must not be reachable via MainActor.assumeIsolated.
    // Thread.isMainThread is the cheap guard; assumeIsolated is the actual
    // isolation proof — it only succeeds when flatten is already on MainActor.
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        lock.lock()
        recordedMainActorAssumeIsolatedCallCount += 1
        lock.unlock()
      }
    }
    return flattenWorkspaceTree(
      roots,
      expandedNodeIDs: expandedNodeIDs,
      includeForeignFiles: includeForeignFiles
    )
  }
}
