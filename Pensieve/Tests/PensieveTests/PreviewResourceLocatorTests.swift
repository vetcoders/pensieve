import XCTest

@testable import Pensieve

final class PreviewResourceLocatorTests: XCTestCase {
  func testLoadsCSSFromPackagedAppResourceBundleLayout() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensieveResourceLocatorTests-\(UUID().uuidString)")
    let bundleURL =
      tempRoot
      .appendingPathComponent("Contents")
      .appendingPathComponent("Resources")
      .appendingPathComponent(PreviewResourceLocator.resourceBundleName)
    try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
    try ".markdown-body { color: rebeccapurple; }"
      .write(
        to: bundleURL.appendingPathComponent("markdown.css"), atomically: true, encoding: .utf8)
    try "window.mermaid = {};"
      .write(
        to: bundleURL.appendingPathComponent("mermaid.min.js"), atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let css = PreviewResourceLocator.css(named: "markdown", candidateDirectories: [bundleURL])
    let javascript = PreviewResourceLocator.javascript(
      named: "mermaid.min", candidateDirectories: [bundleURL])

    XCTAssertEqual(css, ".markdown-body { color: rebeccapurple; }")
    XCTAssertEqual(javascript, "window.mermaid = {};")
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
    let directories = PreviewResourceLocator.packagedDirectories(
      appURL: app, resourceURL: resources)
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
}
