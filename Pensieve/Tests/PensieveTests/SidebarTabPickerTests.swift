import AppKit
import SwiftUI
import XCTest

@testable import Pensieve

/// The Open Files / Workspace switch is the system segmented control bound
/// straight to the persisted tab (`pensieve.sidebar.tab`): the stored choice
/// selects its segment on first draw, and a click on a segment is what gets
/// stored. A hand-built strip with its own opaque fill sat on top of the
/// sidebar glass instead of in it.
///
/// Hosted in a deferred, never-ordered window — the isolation the toolbar rig
/// keeps — so the real SwiftUI graph lays out without a WindowServer surface.
@MainActor
final class SidebarTabPickerTests: XCTestCase {
  private static let storageKey = "pensieve.sidebar.tab"

  func testTheSegmentedSwitchReadsAndWritesTheStoredSidebarTab() throws {
    let suite = "SidebarTabPickerTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("workspace", forKey: Self.storageKey)

    // The explorer (and its switch) only renders once there is workspace
    // content; an empty root is enough.
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("sidebar-tab-picker-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let appState = AppState(defaults: defaults)
    appState.workspaceRoots = [WorkspaceRoot(id: root.standardizedFileURL)]
    let controller = AppController(appState: appState)
    let themeManager = ThemeManager(defaults: defaults)

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 280, height: 700),
      styleMask: [.titled, .resizable],
      backing: .buffered,
      defer: true)
    window.isReleasedWhenClosed = false
    let hosting = NSHostingView(
      rootView: SidebarView()
        .environment(appState)
        .environmentObject(controller)
        .environmentObject(themeManager)
        .defaultAppStorage(defaults))
    window.contentView = hosting
    defer {
      window.contentView = nil
      window.close()
    }
    settle(window)

    let picker = try XCTUnwrap(
      sidebarTabControl(in: hosting),
      "no segmented Open Files / Workspace control in the sidebar")
    XCTAssertEqual(
      picker.selectedSegment, 1, "the stored Workspace tab did not select its segment")

    picker.selectedSegment = 0
    picker.sendAction(picker.action, to: picker.target)
    settle(window)

    XCTAssertEqual(
      defaults.string(forKey: Self.storageKey), "openFiles",
      "choosing a segment did not reach the persisted sidebar tab")
    XCTAssertFalse(window.isVisible, "the sidebar fixture became a visible native window")
    XCTAssertEqual(window.windowNumber, -1, "the sidebar fixture allocated a WindowServer surface")
  }

  private func settle(_ window: NSWindow) {
    window.layoutIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
  }

  private func sidebarTabControl(in view: NSView) -> NSSegmentedControl? {
    if let control = view as? NSSegmentedControl,
      (0..<control.segmentCount).map({ control.label(forSegment: $0) ?? "" })
        == ["Open Files", "Workspace"]
    {
      return control
    }
    for subview in view.subviews {
      if let found = sidebarTabControl(in: subview) { return found }
    }
    return nil
  }
}
