import XCTest

@testable import Pensieve

final class PreviewResourceLocatorTests: XCTestCase {
  /// The layout `make install-app` actually ships (checked on build 947):
  /// `Pensieve.app/Contents/Resources/Pensieve_Pensieve.bundle/Contents/Resources/<file>` —
  /// SwiftPM's resource bundle on macOS is a real bundle with its own `Contents/Resources`.
  /// The source-tree fallback is off here because a release binary's `#filePath` points into
  /// a build snapshot that no longer exists on any machine.
  func testResolvesEveryPreviewResourceFromTheShippedAppLayoutWithoutTheSourceTree() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensieveResourceLocatorTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }
    let app = tempRoot.appendingPathComponent("Pensieve.app")
    let appResources = app.appendingPathComponent("Contents/Resources")
    let bundleResources =
      appResources
      .appendingPathComponent(PreviewResourceLocator.resourceBundleName)
      .appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(
      at: bundleResources.appendingPathComponent(BundledFonts.fontsDirectoryName),
      withIntermediateDirectories: true)
    try ".markdown-body { color: rebeccapurple; }"
      .write(
        to: bundleResources.appendingPathComponent("markdown.css"), atomically: true,
        encoding: .utf8)
    try "window.mermaid = {};"
      .write(
        to: bundleResources.appendingPathComponent("mermaid.min.js"), atomically: true,
        encoding: .utf8)

    let candidates = PreviewResourceLocator.candidateDirectories(
      appBundleURL: app, appResourceURL: appResources, includeSourceFallback: false)

    XCTAssertEqual(
      PreviewResourceLocator.css(named: "markdown", candidateDirectories: candidates),
      ".markdown-body { color: rebeccapurple; }")
    XCTAssertEqual(
      PreviewResourceLocator.javascript(named: "mermaid.min", candidateDirectories: candidates),
      "window.mermaid = {};")
    let fontsDirectories = candidates.map {
      $0.appendingPathComponent(BundledFonts.fontsDirectoryName)
    }
    XCTAssertTrue(
      fontsDirectories.contains { FileManager.default.fileExists(atPath: $0.path) },
      "the bundled Fonts directory must be among the probed candidates")
  }

  @MainActor
  func testProductionThemesLoadWithoutBundleModuleAccessor() {
    let markdown = ThemeManager().css(for: .markdown)
    let gfm = ThemeManager().css(for: .gfm)

    XCTAssertTrue(markdown.contains("normalize.css"))
    XCTAssertTrue(gfm.contains("font-family"))
  }
}
