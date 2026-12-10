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

  func testReleaseLayoutFindsMathStylesAndRuntimeWithoutSourceCheckout() throws {
    let app = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let resources = app.appendingPathComponent("Contents/Resources")
    let payload = resources.appendingPathComponent("Pensieve_Pensieve.bundle/Contents/Resources")
    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: app) }
    try "math css".write(
      to: payload.appendingPathComponent("katex.inline.min.css"), atomically: true, encoding: .utf8)
    try "math js".write(
      to: payload.appendingPathComponent("katex.min.js"), atomically: true, encoding: .utf8)
    let directories = PreviewResourceLocator.candidateDirectories(
      appBundleURL: app, appResourceURL: resources, includeSourceFallback: false)
    XCTAssertEqual(
      PreviewResourceLocator.css(named: "katex.inline.min", candidateDirectories: directories),
      "math css")
    XCTAssertEqual(
      PreviewResourceLocator.javascript(named: "katex.min", candidateDirectories: directories),
      "math js")
  }

  @MainActor
  func testProductionThemesLoadWithoutBundleModuleAccessor() {
    let markdown = ThemeManager().css(for: .markdown)
    let gfm = ThemeManager().css(for: .gfm)

    XCTAssertTrue(markdown.contains("normalize.css"))
    XCTAssertTrue(gfm.contains("font-family"))
  }

  /// The preview is a local reader. A flavor stylesheet that names a remote
  /// resource either draws nothing when the fetch does not happen, or phones a
  /// third party every time a document is previewed. `gfm.css` drew its `hr`
  /// with an image from raw.githubusercontent.com over `border: 0`, so every
  /// `---` in the GitHub Flavored preview vanished (render probe 2026-11-20).
  func testFlavorStylesheetsNameNoRemoteResourceAndGFMDrawsItsRule() throws {
    for flavor in ThemeManager.Theme.allCases {
      let css = try XCTUnwrap(PreviewResourceLocator.css(named: flavor.rawValue), "\(flavor)")
      XCTAssertFalse(css.isEmpty, "\(flavor)")
      XCTAssertNil(
        css.range(of: "https?://", options: [.regularExpression, .caseInsensitive]),
        "the \(flavor) flavor names a remote resource")
    }

    let gfm = try XCTUnwrap(PreviewResourceLocator.css(named: ThemeManager.Theme.gfm.rawValue))
    let hrRule = try XCTUnwrap(
      gfm.range(of: #"(?m)^hr \{[^}]*\}"#, options: .regularExpression).map { String(gfm[$0]) },
      "no top-level hr rule in gfm.css")
    XCTAssertTrue(
      hrRule.contains("border-top: 4px solid"),
      "the GitHub Flavored rule must be a border the skin's border token can colour")
  }
}
