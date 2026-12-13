import AppKit
import XCTest

@testable import Pensieve

@MainActor
final class TablePreviewCSSAndLayoutTests: XCTestCase {
  func testBaseTableHeaderDefaultsToLeftWithoutImportantSoInlineAlignmentsWin() {
    for skin in PensieveTheme.allCases {
      let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: skin)
      guard
        let rule = cssRule(selector: ".markdown-body table th", containing: "text-align:", in: css)
      else {
        XCTFail("missing .markdown-body table th text-align rule for skin \(skin.rawValue)")
        continue
      }
      XCTAssertTrue(rule.contains("text-align: left;"), "skin \(skin.rawValue): \(rule)")
      XCTAssertFalse(
        rule.contains("text-align: left !important"),
        "skin \(skin.rawValue) must not use !important so inline alignment styles win: \(rule)")
    }
  }

  func testGraphiteAndInkTableBordersAndRadiiAvoidSpecificityCollisionAndOverflowHidden() {
    let baseCSS = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)
    XCTAssertFalse(
      baseCSS.contains(".markdown-body div[data-vc-block] table"),
      "base CSS must not outrank skin .markdown-body table with 0,2,2 specificity")
    XCTAssertNotNil(
      cssRule(
        selector: ".markdown-body table", containing: "border-collapse: collapse;", in: baseCSS)
    )

    for skin in [PensieveTheme.graphite, .ink] {
      let skinCSS = PreviewWebView.skinCSS(for: skin)
      let tableRule = cssRule(
        selector: ".markdown-body table", containing: "border-collapse: separate;", in: skinCSS)
      XCTAssertNotNil(tableRule, "skin \(skin.rawValue) must set border-collapse: separate")
      XCTAssertTrue(
        tableRule?.contains("border-radius:") == true,
        "skin \(skin.rawValue) must keep rounded table corners: \(tableRule ?? "missing")")
      XCTAssertFalse(
        tableRule?.contains("overflow: hidden") == true,
        "skin \(skin.rawValue) must not put overflow: hidden on table: \(tableRule ?? "missing")")
      XCTAssertTrue(
        skinCSS.contains("border-top-left-radius:"),
        "skin \(skin.rawValue) should round top-left corner cell")
      XCTAssertTrue(
        skinCSS.contains("border-bottom-right-radius:"),
        "skin \(skin.rawValue) should round bottom-right corner cell")
    }
  }

  func testPorcelainAndParchmentDisableZebraWithMatchingSpecificity() {
    let baseCSS = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)
    XCTAssertNotNil(
      cssRule(
        selector: ".markdown-body table tbody tr:nth-child(2n)",
        containing: "background: var(--vc-preview-row-alt) !important;",
        in: baseCSS))
    XCTAssertFalse(
      baseCSS.contains(".markdown-body table tr:nth-child(2n)"),
      "zebra rule should target tbody tr so skins match specificity cleanly")

    for skin in [PensieveTheme.porcelain, .parchment] {
      let skinCSS = PreviewWebView.skinCSS(for: skin)
      let resetRule = cssRule(
        selector: ".markdown-body table tbody tr:nth-child(2n)",
        containing: "background: transparent !important;",
        in: skinCSS)
      XCTAssertNotNil(
        resetRule,
        "skin \(skin.rawValue) must neutralize zebra striping at matching specificity")
    }
  }

  func testParchmentTableHeaderContrastMeetsWCAGAA() throws {
    let skinCSS = PreviewWebView.skinCSS(for: .parchment)
    let bgHex = try XCTUnwrap(cssVariableValue("--vc-preview-parchment-bg", in: skinCSS))
    let headHex = try XCTUnwrap(cssVariableValue("--vc-preview-thead-text", in: skinCSS))

    let theadRule = cssRule(
      selector: ".markdown-body thead th", containing: "color:", in: skinCSS)
    XCTAssertTrue(
      theadRule?.contains("color: var(--vc-preview-thead-text) !important;") == true,
      theadRule ?? "missing")

    let ratio = Self.contrastRatio(
      ColorSpec.nsColor(fromHex: headHex),
      ColorSpec.nsColor(fromHex: bgHex))
    XCTAssertGreaterThanOrEqual(
      ratio, 4.5,
      "Parchment thead th \(headHex) on \(bgHex) must meet WCAG AA 4.5:1 (got \(String(format: "%.2f", ratio)))"
    )
  }

  func testHorizontalTableScrollWrapperTableSizingAndScrollbarStyling() {
    let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)

    let scrollRule = cssRule(
      selector: ".markdown-body div[data-vc-block]:has(table)",
      containing: "overflow-x: auto;",
      in: css)
    XCTAssertNotNil(scrollRule)
    XCTAssertTrue(scrollRule?.contains("display: block;") == true, scrollRule ?? "missing")
    XCTAssertTrue(scrollRule?.contains("max-width: 100%;") == true, scrollRule ?? "missing")
    XCTAssertTrue(
      scrollRule?.contains("-webkit-overflow-scrolling: touch;") == true,
      scrollRule ?? "missing")

    let scrollTableRule = cssRule(
      selector: ".markdown-body .vc-table-scroll table",
      containing: "width: 100%;",
      in: css)
    XCTAssertNotNil(scrollTableRule)
    XCTAssertFalse(
      scrollTableRule?.contains("width: max-content") == true,
      "scroll table must not force width: max-content so narrow tables wrap inside the pane: \(scrollTableRule ?? "")"
    )
    XCTAssertFalse(
      scrollTableRule?.contains("border-collapse") == true,
      "scroll table width rule must not override skin border-collapse: \(scrollTableRule ?? "")")

    XCTAssertNotNil(
      cssRule(
        selector: ".markdown-body .vc-table-scroll::-webkit-scrollbar",
        containing: "height:",
        in: css))
    let trackRule = cssRule(
      selector: ".markdown-body .vc-table-scroll::-webkit-scrollbar-track",
      containing: "--vc-preview-border",
      in: css)
    XCTAssertNotNil(trackRule)
    let thumbRule = cssRule(
      selector: ".markdown-body .vc-table-scroll::-webkit-scrollbar-thumb",
      containing: "--vc-preview-muted",
      in: css)
    XCTAssertNotNil(thumbRule)
    let thumbHoverRule = cssRule(
      selector: ".markdown-body .vc-table-scroll::-webkit-scrollbar-thumb:hover",
      containing: "var(--vc-preview-muted)",
      in: css)
    XCTAssertNotNil(thumbHoverRule)
  }

  func testEmptyTableCellsKeepRowHeightViaNonBreakingSpacePseudoElement() {
    let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)
    let emptyCellRule = cssRule(
      selector: ".markdown-body table th:empty::after",
      containing: "content:",
      in: css)
    XCTAssertNotNil(emptyCellRule)
    XCTAssertTrue(css.contains(".markdown-body table td:empty::after,"), css)
    XCTAssertTrue(
      emptyCellRule?.contains("content: \"\\00a0\";") == true,
      emptyCellRule ?? "missing")
  }

  func testHeaderOnlyTableKeepsExplicitHeaderBottomBorderAcrossAllSkins() {
    for skin in PensieveTheme.allCases {
      let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: skin)
      let rule = cssRule(selector: ".markdown-body thead th", containing: "border-bottom:", in: css)
      XCTAssertNotNil(rule, "skin \(skin.rawValue) must style thead th border-bottom")
    }

    for skin in [PensieveTheme.graphite, .ink, .parchment, .porcelain, .typewriter] {
      let skinCSS = PreviewWebView.skinCSS(for: skin)
      let rule = cssRule(
        selector: ".markdown-body thead th", containing: "border-bottom:", in: skinCSS)
      XCTAssertNotNil(
        rule, "fixed skin \(skin.rawValue) must carry explicit thead th border-bottom")
    }
  }

  func testBlockquoteTableRestoresPrimaryTextColor() {
    let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)
    let rule = cssRule(
      selector: ".markdown-body blockquote table", containing: "color:", in: css)
    XCTAssertTrue(
      rule?.contains("color: var(--vc-preview-text);") == true,
      rule ?? "missing")
    XCTAssertTrue(
      rule?.contains("font-style: normal;") == true,
      rule ?? "missing")
  }

  func testTableHeadersUseComfortableLineHeightAndKeepInlineCodeCaseSensitive() {
    let baseCSS = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)
    let theadRule = cssRule(
      selector: ".markdown-body thead th", containing: "line-height:", in: baseCSS)
    XCTAssertTrue(theadRule?.contains("line-height: 1.35;") == true, theadRule ?? "missing")

    let theadCodeRule = cssRule(
      selector: ".markdown-body thead th code", containing: "text-transform:", in: baseCSS)
    XCTAssertTrue(
      theadCodeRule?.contains("text-transform: none;") == true,
      theadCodeRule ?? "missing")
    XCTAssertTrue(
      theadCodeRule?.contains("letter-spacing: normal;") == true,
      theadCodeRule ?? "missing")

    for skin in [PensieveTheme.parchment, .graphite, .ink, .porcelain] {
      let skinCSS = PreviewWebView.skinCSS(for: skin)
      let rule = cssRule(selector: ".markdown-body thead th", containing: "font:", in: skinCSS)
      XCTAssertTrue(
        rule?.contains("/1.35 ") == true,
        "skin \(skin.rawValue) thead th must use 1.35 line-height: \(rule ?? "missing")")
      XCTAssertFalse(
        rule?.contains("/1 ") == true,
        "skin \(skin.rawValue) thead th must not use cramped /1 line-height: \(rule ?? "missing")")
    }

    let typewriterCSS = PreviewWebView.skinCSS(for: .typewriter)
    let typewriterThead = cssRule(
      selector: ".markdown-body thead th", containing: "line-height:", in: typewriterCSS)
    XCTAssertTrue(
      typewriterThead?.contains("line-height: 1.35;") == true,
      typewriterThead ?? "missing")
  }

  func testKbdHasCleanKeycapStylingWithoutCaseTransform() {
    let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)
    let rule = cssRule(selector: ".markdown-body kbd", containing: "border:", in: css)
    XCTAssertNotNil(rule)
    XCTAssertTrue(rule?.contains("font-family:") == true, rule ?? "missing")
    XCTAssertTrue(
      rule?.contains("background: var(--vc-preview-code-bg);") == true, rule ?? "missing")
    XCTAssertTrue(
      rule?.contains("border: 1px solid var(--vc-preview-border);") == true, rule ?? "missing")
    XCTAssertTrue(rule?.contains("border-radius:") == true, rule ?? "missing")
    XCTAssertTrue(rule?.contains("padding:") == true, rule ?? "missing")
    XCTAssertTrue(rule?.contains("text-transform: none;") == true, rule ?? "missing")
  }

  func testLinkHoverOverridesLegacyMarkdownGradientWithoutLayoutShift() {
    let css = PreviewWebView.appearanceCSS(fontSize: 16, skin: .default)

    let linkRule = cssRule(selector: ".markdown-body a", containing: "color:", in: css)
    XCTAssertTrue(linkRule?.contains("border: none;") == true, linkRule ?? "missing")
    XCTAssertTrue(linkRule?.contains("margin: 0;") == true, linkRule ?? "missing")

    let hoverRule = cssRule(selector: ".markdown-body a:active", containing: "background:", in: css)
    XCTAssertNotNil(hoverRule)
    XCTAssertTrue(css.contains(".markdown-body a:hover,"), css)
    XCTAssertTrue(hoverRule?.contains("background: transparent;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("background-image: none;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("box-shadow: none;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("text-shadow: none;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("border: none;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("border-radius: 0;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("padding: 0;") == true, hoverRule ?? "missing")
    XCTAssertTrue(hoverRule?.contains("margin: 0;") == true, hoverRule ?? "missing")
    XCTAssertTrue(
      hoverRule?.contains("color: var(--vc-preview-link);") == true, hoverRule ?? "missing")
    XCTAssertTrue(
      hoverRule?.contains("text-decoration: underline;") == true, hoverRule ?? "missing")
  }

  // MARK: - Helpers

  private static func contrastRatio(_ lhs: NSColor, _ rhs: NSColor) -> CGFloat {
    let first = relativeLuminance(lhs)
    let second = relativeLuminance(rhs)
    return (max(first, second) + 0.05) / (min(first, second) + 0.05)
  }

  private static func relativeLuminance(_ color: NSColor) -> CGFloat {
    let srgb = color.usingColorSpace(.sRGB) ?? color
    func linear(_ component: CGFloat) -> CGFloat {
      component <= 0.03928 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(srgb.redComponent)
      + 0.7152 * linear(srgb.greenComponent)
      + 0.0722 * linear(srgb.blueComponent)
  }
}

private func cssRule(selector: String, containing declaration: String, in css: String) -> String? {
  var searchRange = css.startIndex..<css.endIndex
  while let selectorRange = css.range(of: "\(selector) {", range: searchRange) {
    guard let closeBrace = css[selectorRange.upperBound...].firstIndex(of: "}") else {
      return nil
    }
    let rule = String(css[selectorRange.lowerBound...closeBrace])
    if rule.contains(declaration) {
      return rule
    }
    searchRange = closeBrace..<css.endIndex
  }
  return nil
}

private func cssVariableValue(_ name: String, in css: String) -> String? {
  guard let start = css.range(of: "\(name):") else { return nil }
  guard let end = css[start.upperBound...].firstIndex(of: ";") else { return nil }
  return css[start.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines)
}
