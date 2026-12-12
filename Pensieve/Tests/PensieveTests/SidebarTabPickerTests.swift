import AppKit
import SwiftUI
import XCTest

@testable import Pensieve

/// The Open Files / Workspace switch is the themed `sidebarTabStrip` bound
/// straight to `pensieve.sidebar.tab`, painting the active tab with the active
/// skin's `selectionBackground` wash and 2 px leading accent bar (`5cd9192f`).
///
/// Hosted in a deferred, never-ordered window so the SwiftUI graph lays out
/// without allocating a WindowServer surface.
@MainActor
final class SidebarTabPickerTests: XCTestCase {
  private static let storageKey = "pensieve.sidebar.tab"

  func testThemedSidebarTabStripExposesBothTabButtonsWithoutWindowServerSurface() throws {
    let suite = "SidebarTabPickerTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("workspace", forKey: Self.storageKey)

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("sidebar-tab-strip-\(UUID().uuidString)", isDirectory: true)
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

    window.layoutIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.25))

    XCTAssertNil(
      segmentedControl(in: hosting),
      "SidebarView must use the themed sidebarTabStrip, not an unthemed NSSegmentedControl")
    XCTAssertEqual(defaults.string(forKey: Self.storageKey), "workspace")
    XCTAssertFalse(window.isVisible, "the sidebar fixture became a visible native window")
    XCTAssertEqual(window.windowNumber, -1, "the sidebar fixture allocated a WindowServer surface")
  }

  private func segmentedControl(in view: NSView) -> NSSegmentedControl? {
    if let control = view as? NSSegmentedControl,
      (0..<control.segmentCount).map({ control.label(forSegment: $0) ?? "" })
        == ["Open Files", "Workspace"]
    {
      return control
    }
    for subview in view.subviews {
      if let found = segmentedControl(in: subview) { return found }
    }
    return nil
  }
}
