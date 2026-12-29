import AppKit
import Foundation
import XCTest

@testable import Pensieve

@MainActor
final class AskSaveAsNoteGuardTests: XCTestCase {
  func testHasOpenDocumentBlocksCleanCurrentWindowAcrossDirectSymlinkAliasAndCaseVariant()
    throws
  {
    let fixture = try Fixture()
    defer { fixture.cleanup() }

    let registry = DocumentWindowRegistry(scheduleLauncherWindowSweep: { _ in })

    XCTAssertTrue(registry.hasOpenDocument(at: fixture.noteURL, including: fixture.noteURL))
    XCTAssertTrue(registry.hasOpenDocument(at: fixture.symlinkURL, including: fixture.noteURL))
    XCTAssertTrue(registry.hasOpenDocument(at: fixture.aliasURL, including: fixture.noteURL))

    if fixture.isCaseInsensitiveVolume {
      XCTAssertTrue(
        registry.hasOpenDocument(at: fixture.caseVariantURL, including: fixture.noteURL),
        "case variant of an open file must resolve to the same file identity")
    }

    XCTAssertEqual(try String(contentsOf: fixture.noteURL, encoding: .utf8), "disk bytes")
  }

  func testHasOpenDocumentBlocksDirtyDocumentInAnotherWindowAcrossDirectSymlinkAliasAndCaseVariant()
    throws
  {
    let fixture = try Fixture()
    defer { fixture.cleanup() }

    let defaults = makeEphemeralDefaults(prefix: "pensieve.tests.save-as-note-other-window")
    let otherState = AppState(defaults: defaults)
    let adHocRef = DocumentRef(id: fixture.noteURL, isAdHoc: true)
    otherState.documentSession = DocumentSession(document: adHocRef, text: "unsaved editor text")
    otherState.documentSession.isDirty = true

    let registry = DocumentWindowRegistry(scheduleLauncherWindowSweep: { _ in })
    let otherController = AppController(
      appState: otherState,
      folderManager: FolderManager(
        metadataStore: WorkspaceMetadataStore(
          metadataURL: fixture.base.appendingPathComponent("workspace.json"))),
      documentStore: makeTestDocumentStore(),
      documentWindowRegistry: registry)
    let otherWindow = NSWindow(
      contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
    otherWindow.isReleasedWhenClosed = false
    defer {
      registry.unregisterController(for: otherWindow)
      otherWindow.close()
    }
    registry.registerController(otherController, for: otherWindow)

    XCTAssertTrue(registry.hasOpenDocument(at: fixture.noteURL, including: nil))
    XCTAssertTrue(registry.hasOpenDocument(at: fixture.symlinkURL, including: nil))
    XCTAssertTrue(registry.hasOpenDocument(at: fixture.aliasURL, including: nil))

    if fixture.isCaseInsensitiveVolume {
      XCTAssertTrue(
        registry.hasOpenDocument(at: fixture.caseVariantURL, including: nil),
        "case variant of a document open in another window must be blocked")
    }

    XCTAssertEqual(otherState.documentSession.text, "unsaved editor text")
    XCTAssertEqual(try String(contentsOf: fixture.noteURL, encoding: .utf8), "disk bytes")
  }

  func testHasOpenDocumentAllowsClosedDestinationAndReleasesAfterWindowCloses() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }

    let closedURL = fixture.base.appendingPathComponent("closed.md")
    try "closed file".write(to: closedURL, atomically: true, encoding: .utf8)

    let defaults = makeEphemeralDefaults(prefix: "pensieve.tests.save-as-note-closed")
    let state = AppState(defaults: defaults)
    state.documentSession = DocumentSession(
      document: DocumentRef(id: fixture.noteURL, isAdHoc: true), text: "open text")

    let registry = DocumentWindowRegistry(scheduleLauncherWindowSweep: { _ in })
    let controller = AppController(
      appState: state,
      folderManager: FolderManager(
        metadataStore: WorkspaceMetadataStore(
          metadataURL: fixture.base.appendingPathComponent("workspace.json"))),
      documentStore: makeTestDocumentStore(),
      documentWindowRegistry: registry)
    let window = NSWindow(
      contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    registry.registerController(controller, for: window)

    XCTAssertFalse(
      registry.hasOpenDocument(at: closedURL, including: fixture.noteURL),
      "a closed sibling file must be allowed as an export destination")
    XCTAssertFalse(
      registry.hasOpenDocument(
        at: fixture.base.appendingPathComponent("new-note.md"), including: fixture.noteURL),
      "a brand-new closed destination must be allowed")

    registry.unregisterController(for: window)
    XCTAssertFalse(
      registry.hasOpenDocument(at: fixture.noteURL, including: nil),
      "after the window closes, the destination is no longer open")
  }

  private struct Fixture {
    let base: URL
    let noteURL: URL
    let symlinkURL: URL
    let aliasURL: URL
    let caseVariantURL: URL
    let isCaseInsensitiveVolume: Bool

    init() throws {
      base = FileManager.default.temporaryDirectory.appendingPathComponent(
        "PensieveSaveAsNoteGuard-\(UUID().uuidString)", isDirectory: true
      ).resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

      noteURL = base.appendingPathComponent("note.md")
      try "disk bytes".write(to: noteURL, atomically: true, encoding: .utf8)

      symlinkURL = base.appendingPathComponent("note-link.md")
      try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: noteURL)

      aliasURL = base.appendingPathComponent("note-alias.md")
      let bookmark = try noteURL.bookmarkData(
        options: .suitableForBookmarkFile,
        includingResourceValuesForKeys: nil,
        relativeTo: nil)
      try URL.writeBookmarkData(bookmark, to: aliasURL)
      XCTAssertEqual(try aliasURL.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile, true)

      caseVariantURL = base.appendingPathComponent("NOTE.MD")
      let caseSensitive =
        (try? base.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
          .volumeSupportsCaseSensitiveNames) ?? true
      isCaseInsensitiveVolume = !caseSensitive
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: base)
    }
  }
}
