import Foundation
import WebKit
import XCTest

@testable import Pensieve

final class PreviewModeContinuityAndMetricsTests: XCTestCase {

  // MARK: - CaretPosition.resolve & scalarCount

  func testCaretPositionEmptyAndBoundaryOffsets() {
    XCTAssertEqual(CaretPosition.resolve(utf16Offset: 0, in: ""), .start)
    XCTAssertEqual(CaretPosition.resolve(utf16Offset: -10, in: ""), .start)
    XCTAssertEqual(CaretPosition.resolve(utf16Offset: 42, in: ""), .start)
    XCTAssertEqual(CaretPosition.resolve(utf16Offset: -5, in: "hello"), .start)
    XCTAssertEqual(CaretPosition.resolve(utf16Offset: 0, in: "hello"), .start)

    let endOfLine = CaretPosition.resolve(utf16Offset: 5, in: "hello")
    XCTAssertEqual(endOfLine, CaretPosition(line: 1, column: 6, offset: 5))
    XCTAssertEqual(CaretPosition.resolve(utf16Offset: 100, in: "hello"), endOfLine)
  }

  func testCaretPositionMultipleAndEmptyLines() {
    let text = "\n\nab\n\nc"
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 1, in: text), CaretPosition(line: 2, column: 1, offset: 1))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 2, in: text), CaretPosition(line: 3, column: 1, offset: 2))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 4, in: text), CaretPosition(line: 3, column: 3, offset: 4))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 5, in: text), CaretPosition(line: 4, column: 1, offset: 5))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 6, in: text), CaretPosition(line: 5, column: 1, offset: 6))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 7, in: text), CaretPosition(line: 5, column: 2, offset: 7))
  }

  func testCaretPositionPolishDiacriticsAndEmojiSurrogatePairs() {
    let text = "zażółć 😀x\n🎉łódź"
    // "zażółć " = 7 UTF-16 units / 7 scalars; "😀" = 2 UTF-16 units / 1 scalar.
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 7, in: text),
      CaretPosition(line: 1, column: 8, offset: 7))
    // Mid-surrogate offset matches NSString.substring -> replacement scalar (1 scalar).
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 8, in: text),
      CaretPosition(line: 1, column: 9, offset: 8))
    // After complete surrogate pair "😀".
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 9, in: text),
      CaretPosition(line: 1, column: 9, offset: 8))
    // After "😀x\n🎉" (7 + 2 + 1 + 1 + 2 = 13 UTF-16 units; 7 + 1 + 1 + 1 + 1 = 11 scalars).
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 13, in: text),
      CaretPosition(line: 2, column: 2, offset: 11))
    // End of string ("🎉łódź" = 5 scalars on line 2 -> col 6, total 15 scalars).
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: text.utf16.count, in: text),
      CaretPosition(line: 2, column: 6, offset: 15))
  }

  func testCaretPositionCRLFMatchesNewlineSplitSemantics() {
    let text = "alpha\r\nbeta\r\ngamma"
    // "alpha" = 5, "\r" = 6, "\n" = 7 -> line 2, column 1, offset 7
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 6, in: text),
      CaretPosition(line: 1, column: 7, offset: 6))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 7, in: text),
      CaretPosition(line: 2, column: 1, offset: 7))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: 9, in: text),
      CaretPosition(line: 2, column: 3, offset: 9))
    XCTAssertEqual(
      CaretPosition.resolve(utf16Offset: text.utf16.count, in: text),
      CaretPosition(line: 3, column: 6, offset: 18))
  }

  func testCaretPositionLarge145KBDocument() {
    let largeText = Self.makeLargeTableMarkdown(approximateBytes: 145_000)
    XCTAssertGreaterThanOrEqual(largeText.utf8.count, 145_000)

    let lines = largeText.split(separator: "\n", omittingEmptySubsequences: false)
    let endCaret = CaretPosition.resolve(utf16Offset: largeText.utf16.count, in: largeText)
    XCTAssertEqual(endCaret.line, lines.count)
    XCTAssertEqual(endCaret.column, (lines.last?.unicodeScalars.count ?? 0) + 1)
    XCTAssertEqual(endCaret.offset, largeText.unicodeScalars.count)

    // Mid-document caret check against reference prefix count.
    let targetLineIndex = lines.count / 2
    let prefix = lines.prefix(targetLineIndex).joined(separator: "\n") + "\n| R"
    let resolved = CaretPosition.resolve(utf16Offset: prefix.utf16.count, in: largeText)
    XCTAssertEqual(resolved.line, targetLineIndex + 1)
    XCTAssertEqual(resolved.column, 4)
    XCTAssertEqual(resolved.offset, prefix.unicodeScalars.count)
  }

  func testCaretScalarCountMatchesUnicodeScalarsWithoutCopying() {
    let text = "a😀bł\nc"
    XCTAssertEqual(CaretPosition.scalarCount(utf16Offset: 0, utf16Length: 0, in: text), 0)
    XCTAssertEqual(CaretPosition.scalarCount(utf16Offset: 1, utf16Length: 2, in: text), 1)
    XCTAssertEqual(CaretPosition.scalarCount(utf16Offset: 0, utf16Length: 4, in: text), 3)
    XCTAssertEqual(
      CaretPosition.scalarCount(utf16Offset: 0, utf16Length: text.utf16.count, in: text),
      text.unicodeScalars.count)
    XCTAssertEqual(CaretPosition.scalarCount(utf16Offset: 4, utf16Length: 99, in: text), 3)
  }

  // MARK: - DocumentMetrics.measure & DocumentMetricsCache

  func testDocumentMetricsStandardAndUnicodeCases() {
    XCTAssertEqual(DocumentMetrics.measure(""), .empty)

    let whitespaceOnly = DocumentMetrics.measure("   \t\r\n\u{00A0}  \n ")
    XCTAssertEqual(whitespaceOnly.words, 0)
    XCTAssertEqual(whitespaceOnly.lines, 3)

    let mixed = DocumentMetrics.measure("  zażółć\tgęślą\r\njaźń 😀\u{00A0}test  ")
    XCTAssertEqual(mixed.words, 5)
    XCTAssertEqual(mixed.lines, 2)
    XCTAssertEqual(mixed.characters, "  zażółć\tgęślą\r\njaźń 😀\u{00A0}test  ".unicodeScalars.count)
    XCTAssertEqual(mixed.bytes, "  zażółć\tgęślą\r\njaźń 😀\u{00A0}test  ".utf8.count)
  }

  func testDocumentMetricsLarge145KBDocumentMatchesReferenceCounts() {
    let largeText = Self.makeLargeTableMarkdown(approximateBytes: 145_000)
    let measured = DocumentMetrics.measure(largeText)

    let expectedLines = largeText.unicodeScalars.reduce(into: 1) { count, scalar in
      if scalar == "\n" { count += 1 }
    }
    let expectedWords = largeText.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count

    XCTAssertEqual(measured.characters, largeText.unicodeScalars.count)
    XCTAssertEqual(measured.bytes, largeText.utf8.count)
    XCTAssertEqual(measured.lines, expectedLines)
    XCTAssertEqual(measured.words, expectedWords)
  }

  @MainActor
  func testDocumentMetricsCacheSkipsRecomputationWhenTextIsUnchanged() {
    let cache = DocumentMetricsCache()
    let largeText = Self.makeLargeTableMarkdown(approximateBytes: 145_000)

    let first = cache.metrics(for: largeText)
    XCTAssertEqual(cache.recomputationCount, 1)

    // Repeated lookups (e.g. caret navigation / status-bar refreshes) must hit O(1) cache.
    for _ in 0..<25 {
      let again = cache.metrics(for: largeText)
      XCTAssertEqual(again, first)
    }
    XCTAssertEqual(cache.recomputationCount, 1)

    let edited = largeText + "\n| tail | row |"
    let updated = cache.metrics(for: edited)
    XCTAssertEqual(cache.recomputationCount, 2)
    XCTAssertEqual(updated.lines, first.lines + 1)
  }

  @MainActor
  func testDocumentMetricsCacheRecomputesAcrossCanonicallyEquivalentUnicodeForms() {
    let cache = DocumentMetricsCache()
    let precomposed = "\u{00E9}"
    let decomposed = "e\u{0301}"
    XCTAssertEqual(precomposed, decomposed)

    let first = cache.metrics(for: precomposed)
    XCTAssertEqual(first.characters, 1)
    XCTAssertEqual(first.bytes, 2)
    XCTAssertEqual(cache.recomputationCount, 1)

    let second = cache.metrics(for: decomposed)
    XCTAssertEqual(second.characters, 2)
    XCTAssertEqual(second.bytes, 3)
    XCTAssertEqual(cache.recomputationCount, 2)

    // Repeating the same representation stays an O(1) cache hit.
    let repeated = cache.metrics(for: decomposed)
    XCTAssertEqual(repeated, second)
    XCTAssertEqual(cache.recomputationCount, 2)
  }

  // MARK: - PreviewWebView update script: horizontal table scroll & KaTeX cache

  @MainActor
  func testInPlaceUpdateScriptPreservesHorizontalScrollOnTableContainers() {
    let view = PreviewWebView(frame: .zero, createsWebContent: false)
    var scripts: [String] = []
    view.inPlaceUpdateObserver = { scripts.append($0) }

    let docID = UUID()
    let v1 = Self.makeDocument(
      body:
        "<div class=\"vc-table-scroll\" data-vc-block=\"2\"><table><tr><td>v1</td></tr></table></div>",
      documentID: docID)
    let v2 = Self.makeDocument(
      body:
        "<div class=\"vc-table-scroll\" data-vc-block=\"2\"><table><tr><td>v2</td></tr></table></div>",
      documentID: docID)

    view.load(document: v1)
    view.load(document: v2)

    XCTAssertEqual(scripts.count, 1)
    let script = scripts[0]
    XCTAssertTrue(script.contains("previousTableScrollByBlock"))
    XCTAssertTrue(script.contains("previousTableScrollByIndex"))
    XCTAssertTrue(script.contains("article.querySelectorAll('.vc-table-scroll')"))
    XCTAssertTrue(script.contains("data-vc-block"))
    XCTAssertTrue(script.contains("el.scrollLeft = Math.min(savedLeft, maxX)"))
    XCTAssertTrue(script.contains("window.scrollTo(previousX, Math.min(previousY, maxY))"))
  }

  @MainActor
  func testKaTeXPayloadIsNotReshippedAfterInitialFullPageLoadWithMath() {
    let view = PreviewWebView(frame: .zero, createsWebContent: false)
    var scripts: [String] = []
    view.inPlaceUpdateObserver = { scripts.append($0) }

    let docID = UUID()
    let katexCSS = "/* katex-css-sentinel-640kb */ .katex { color: inherit; }"
    let katexJS = "/* katex-js-sentinel */ window.katex = { render: function() {} };"

    let initial = Self.makeDocument(
      body: "<p><span data-vc-math=\"inline\" data-vc-tex=\"x^2+y^2\"></span></p>",
      katexJavaScript: katexJS,
      katexCSS: katexCSS,
      containsMath: true,
      documentID: docID)
    let edited = Self.makeDocument(
      body: "<p><span data-vc-math=\"inline\" data-vc-tex=\"a^2+b^2\"></span></p>",
      katexJavaScript: katexJS,
      katexCSS: katexCSS,
      containsMath: true,
      documentID: docID)

    view.load(document: initial)
    view.load(document: edited)

    XCTAssertEqual(scripts.count, 1)
    let script = scripts[0]
    XCTAssertFalse(
      script.contains("katex-css-sentinel-640kb"),
      "must not re-serialize KaTeX CSS on same-document edit after full load")
    XCTAssertFalse(
      script.contains("katex-js-sentinel"),
      "must not re-serialize KaTeX JS on same-document edit after full load")
    XCTAssertTrue(
      script.contains("window.vcRenderMath()"),
      "same-document math edit must still re-render math via cached window.vcRenderMath")
  }

  @MainActor
  func testKaTeXInjectsOnceWhenAddedMidEditThenCachesUntilNextFullLoad() {
    let view = PreviewWebView(frame: .zero, createsWebContent: false)
    var scripts: [String] = []
    view.updateScriptEvaluator = { script, completion in
      scripts.append(script)
      completion(true, nil)
    }

    let docID = UUID()
    let katexCSS = "/* katex-css-mid-edit */"
    let katexJS = "/* katex-js-mid-edit */"

    // 1. Initial load has no math -> KaTeX is NOT injected yet.
    let plain = Self.makeDocument(body: "<p>plain</p>", documentID: docID)
    view.load(document: plain)
    XCTAssertTrue(scripts.isEmpty)

    // 2. First edit adds math -> KaTeX CSS/JS MUST be injected once + bootstrap defines vcRenderMath.
    let math1 = Self.makeDocument(
      body: "<p><span data-vc-math=\"inline\" data-vc-tex=\"x^2\"></span></p>",
      katexJavaScript: katexJS,
      katexCSS: katexCSS,
      containsMath: true,
      documentID: docID)
    view.load(document: math1)
    XCTAssertEqual(scripts.count, 1)
    XCTAssertTrue(scripts[0].contains("katex-css-mid-edit"))
    XCTAssertTrue(scripts[0].contains("katex-js-mid-edit"))
    XCTAssertTrue(scripts[0].contains("window.vcRenderMath = function()"))

    // 3. Second edit with math -> KaTeX payload MUST NOT be sent again.
    let math2 = Self.makeDocument(
      body: "<p><span data-vc-math=\"inline\" data-vc-tex=\"y^2\"></span></p>",
      katexJavaScript: katexJS,
      katexCSS: katexCSS,
      containsMath: true,
      documentID: docID)
    view.load(document: math2)
    XCTAssertEqual(scripts.count, 2)
    XCTAssertFalse(scripts[1].contains("katex-css-mid-edit"))
    XCTAssertFalse(scripts[1].contains("katex-js-mid-edit"))
    XCTAssertTrue(scripts[1].contains("window.vcRenderMath()"))

    // 4. Full reload without math resets `hasInjectedKaTeX`, so adding math again injects cleanly.
    let reloadedPlain = Self.makeDocument(body: "<p>fresh</p>", refreshToken: 1, documentID: docID)
    let mathAfterReload = Self.makeDocument(
      body: "<p><span data-vc-math=\"inline\" data-vc-tex=\"z^2\"></span></p>",
      katexJavaScript: katexJS,
      katexCSS: katexCSS,
      containsMath: true,
      refreshToken: 1,
      documentID: docID)
    view.load(document: reloadedPlain)
    view.load(document: mathAfterReload)
    XCTAssertEqual(scripts.count, 3)
    XCTAssertTrue(scripts[2].contains("katex-css-mid-edit"))
    XCTAssertTrue(scripts[2].contains("katex-js-mid-edit"))
  }

  // MARK: - PreviewContinuityStore: scroll persistence vs document switch & live session handoff

  @MainActor
  func testContinuityStorePreservesScrollAcrossSameDocumentReloadAndResetsOnDocumentSwitch() {
    let store = PreviewContinuityStore()
    let view = PreviewWebView(frame: .zero, createsWebContent: false, continuityStore: store)
    var restoreScripts: [String] = []
    view.scrollRestoreScriptEvaluator = { restoreScripts.append($0) }

    let docAID = UUID()
    let docA = Self.makeDocument(
      body: "<div class=\"vc-table-scroll\" data-vc-block=\"4\"><table></table></div>",
      sourceURL: URL(fileURLWithPath: "/tmp/docA.md"),
      documentID: docAID)
    view.load(document: docA)

    // Simulate passive JS scroll message on docA (vertical + horizontal table scroll).
    view.handleScrollStateMessage([
      "x": 0,
      "y": 4820,
      "byBlock": ["4": 340],
      "byIndex": [340],
      "document": docAID.uuidString,
    ])

    // Same document with bumped refreshToken keeps scroll state and restores it.
    let docAReloaded = Self.makeDocument(
      body: "<div class=\"vc-table-scroll\" data-vc-block=\"4\"><table></table></div>",
      sourceURL: URL(fileURLWithPath: "/tmp/docA.md"),
      refreshToken: 1,
      documentID: docAID)
    view.load(document: docAReloaded)
    view.restoreSavedScrollIfNeeded(for: docAReloaded)

    XCTAssertEqual(restoreScripts.count, 1)
    XCTAssertTrue(restoreScripts[0].contains("const targetY = 4820.0;"))
    XCTAssertTrue(restoreScripts[0].contains("\"4\":340"))
    XCTAssertTrue(restoreScripts[0].contains("article.querySelectorAll('.vc-table-scroll')"))

    // Stale message from another document must not overwrite docA's scroll state.
    let staleDocID = UUID()
    view.handleScrollStateMessage([
      "x": 0,
      "y": 999,
      "byBlock": [:],
      "byIndex": [],
      "document": staleDocID.uuidString,
    ])
    XCTAssertEqual(
      store.savedScrollState(for: PreviewScrollDocumentKey(document: docA))?.scrollY,
      4820)

    // Switching to Document B resets saved scroll state immediately.
    let docBID = UUID()
    let docB = Self.makeDocument(
      body: "<p>other document</p>",
      sourceURL: URL(fileURLWithPath: "/tmp/docB.md"),
      documentID: docBID)
    view.load(document: docB)
    view.restoreSavedScrollIfNeeded(for: docB)

    XCTAssertNil(store.savedScrollState(for: PreviewScrollDocumentKey(document: docB)))
    XCTAssertNil(store.savedScrollState(for: PreviewScrollDocumentKey(document: docA)))
    XCTAssertEqual(
      restoreScripts.count, 1, "switching to a different document must not restore old scroll")
  }

  @MainActor
  func testSplitToPreviewHandoffReusesSingleLiveWKWebViewWithoutReloadOrReparse() {
    let store = PreviewContinuityStore()
    store.configureForLayout(keepsLiveSession: true)

    let themeManager = ThemeManager()
    let docID = UUID()
    let request = PreviewRenderRequest(
      markdown: "| A | B |\n| - | - |\n| 1 | 2 |",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: URL(fileURLWithPath: "/tmp/continuity.md"),
      refreshToken: 0,
      documentID: docID)

    // 1. Mount in `.split` mode.
    let splitView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 500, height: 400), continuityStore: store)
    let splitCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    var splitFullLoads = 0
    splitView.fullPageLoadObserver = { _ in splitFullLoads += 1 }
    splitCoordinator.attach(view: splitView)
    splitCoordinator.submit(request: request, autoReload: true, initial: true)

    let originalWebView = splitView.subviews.compactMap { $0 as? WKWebView }.first
    XCTAssertNotNil(originalWebView)
    XCTAssertEqual(splitFullLoads, 1)

    // 2. Switch `.split` -> `.preview` (SwiftUI order A: makeNSView before dismantleNSView).
    store.configureForLayout(keepsLiveSession: true)
    let previewView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 1000, height: 400),
      continuityStore: store)
    let previewCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    var previewFullLoads = 0
    var previewInPlaceUpdates = 0
    previewView.fullPageLoadObserver = { _ in previewFullLoads += 1 }
    previewView.inPlaceUpdateObserver = { _ in previewInPlaceUpdates += 1 }
    previewCoordinator.attach(view: previewView)
    previewCoordinator.submit(request: request, autoReload: true, initial: true)

    // Dismantle old `.split` view AFTER `.preview` mounted.
    PreviewRepresentable.dismantleNSView(splitView, coordinator: splitCoordinator)

    let adoptedWebView = previewView.subviews.compactMap { $0 as? WKWebView }.first
    XCTAssertTrue(
      adoptedWebView === originalWebView,
      ".split -> .preview must transfer the exact live WKWebView without recreating it")
    XCTAssertTrue(adoptedWebView?.navigationDelegate === previewView)
    XCTAssertEqual(
      previewFullLoads, 0,
      "unchanged document on .split -> .preview must not trigger a full HTML reload")
    XCTAssertEqual(
      previewInPlaceUpdates, 0,
      "unchanged document on .split -> .preview must not re-parse or replace innerHTML")

    // 3. Switch `.preview` -> `.split` (SwiftUI order B: dismantleNSView before makeNSView).
    store.configureForLayout(keepsLiveSession: true)
    PreviewRepresentable.dismantleNSView(previewView, coordinator: previewCoordinator)
    XCTAssertNotNil(store.liveSession, "live session stays parked during .preview -> .split")
    XCTAssertFalse(store.liveSession?.isInvalidated ?? true)

    let backToSplitView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 500, height: 400),
      continuityStore: store)
    let backToSplitCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    backToSplitCoordinator.attach(view: backToSplitView)
    backToSplitCoordinator.submit(request: request, autoReload: true, initial: true)

    let reAdoptedWebView = backToSplitView.subviews.compactMap { $0 as? WKWebView }.first
    XCTAssertTrue(reAdoptedWebView === originalWebView)
    XCTAssertTrue(reAdoptedWebView?.navigationDelegate === backToSplitView)

    // 4. Switch to `.source` (`keepsLiveSession = false`) tears down live WKWebView
    // while retaining saved scroll state for the active document.
    backToSplitView.handleScrollStateMessage([
      "x": 0,
      "y": 1234,
      "byBlock": ["0": 90],
      "byIndex": [90],
      "document": docID.uuidString,
    ])
    store.configureForLayout(keepsLiveSession: false)
    PreviewRepresentable.dismantleNSView(backToSplitView, coordinator: backToSplitCoordinator)
    XCTAssertNil(store.liveSession, "switching to .source must release WebContent")
    XCTAssertEqual(
      store.savedScrollState(
        for: PreviewScrollDocumentKey(
          documentID: docID, sourceURL: request.documentURL))?.scrollY,
      1234,
      "switching to .source must keep saved scroll state for returning to preview")
  }

  @MainActor
  func testHandoffWhileInFlightUpdateHasQueuedSuccessorReplaysLatestEditOnNewView() throws {
    let store = PreviewContinuityStore()
    store.configureForLayout(keepsLiveSession: true)
    let themeManager = ThemeManager()
    let docID = UUID()
    let docURL = URL(fileURLWithPath: "/tmp/in-flight-handoff.md")

    let requestA = PreviewRenderRequest(
      markdown: "edit-A",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)
    let requestB = PreviewRenderRequest(
      markdown: "edit-B",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)
    let requestC = PreviewRenderRequest(
      markdown: "edit-C",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)

    // 1. Mount splitView, settle initial full load, start in-flight update B,
    // then queue edit C before B completes.
    let splitView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 500, height: 400), continuityStore: store)
    let splitCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    splitCoordinator.attach(view: splitView)
    let docA = splitCoordinator.pipeline.makeDocument(for: requestA)
    let docB = splitCoordinator.pipeline.makeDocument(for: requestB)
    let docC = splitCoordinator.pipeline.makeDocument(for: requestC)

    splitView.load(document: docA)
    splitView.finishActiveNavigationForTesting()

    var pendingBCompletion: ((Any?, Error?) -> Void)?
    splitView.updateScriptEvaluator = { _, completion in
      pendingBCompletion = completion
    }
    splitView.load(document: docB)
    let finishB = try XCTUnwrap(pendingBCompletion, "edit B must start an in-flight JS update")

    // Simulate pipeline already recording requestC while B is still in flight.
    splitCoordinator.pipeline.seedAppliedState(request: requestC, document: docC)
    splitView.load(document: docC)

    // 2. Switch `.split` -> `.preview` BEFORE B completes.
    store.configureForLayout(keepsLiveSession: true)
    let previewView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 1000, height: 400), continuityStore: store)
    var previewScripts: [String] = []
    previewView.updateScriptEvaluator = { script, completion in
      previewScripts.append(script)
      completion(true, nil)
    }
    let previewCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    previewCoordinator.attach(view: previewView)
    XCTAssertNil(
      previewView.adoptedAppliedRequest,
      "unsettled in-flight edit must not be seeded as already displayed")
    previewCoordinator.submit(request: requestC, autoReload: true, initial: true)

    // Dismantle old view BEFORE B's completion arrives.
    PreviewRepresentable.dismantleNSView(splitView, coordinator: splitCoordinator)

    // 3. Now B completes: completion must route to previewView and replay C.
    finishB(true, nil)
    XCTAssertEqual(previewScripts.count, 1)
    let replayedScript = try XCTUnwrap(previewScripts.first)
    XCTAssertTrue(replayedScript.contains("edit-C"), replayedScript)
  }

  @MainActor
  func testHandoffDismantleFirstReplaysQueuedEditWhenInFlightCompletesWhileParked() throws {
    let store = PreviewContinuityStore()
    store.configureForLayout(keepsLiveSession: true)
    let themeManager = ThemeManager()
    let docID = UUID()
    let docURL = URL(fileURLWithPath: "/tmp/parked-handoff.md")

    let requestA = PreviewRenderRequest(
      markdown: "base-A",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)
    let requestB = PreviewRenderRequest(
      markdown: "inflight-B",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)
    let requestC = PreviewRenderRequest(
      markdown: "queued-C",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)

    let splitView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 500, height: 400), continuityStore: store)
    let splitCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    splitCoordinator.attach(view: splitView)
    let docA = splitCoordinator.pipeline.makeDocument(for: requestA)
    let docB = splitCoordinator.pipeline.makeDocument(for: requestB)
    let docC = splitCoordinator.pipeline.makeDocument(for: requestC)

    splitView.load(document: docA)
    splitView.finishActiveNavigationForTesting()

    var pendingBCompletion: ((Any?, Error?) -> Void)?
    splitView.updateScriptEvaluator = { _, completion in
      pendingBCompletion = completion
    }
    splitView.load(document: docB)
    let finishB = try XCTUnwrap(pendingBCompletion, "edit B must start an in-flight JS update")
    splitCoordinator.pipeline.seedAppliedState(request: requestC, document: docC)
    splitView.load(document: docC)

    // Dismantle BEFORE mounting the new view (SwiftUI Order B).
    store.configureForLayout(keepsLiveSession: true)
    PreviewRepresentable.dismantleNSView(splitView, coordinator: splitCoordinator)
    XCTAssertNil(store.liveSession?.lastAppliedRequest)

    // Complete B while the session has no owner (parked).
    finishB(true, nil)

    // Mount the new view and submit C -> must NOT deduplicate and must render C.
    let previewView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 1000, height: 400), continuityStore: store)
    var previewScripts: [String] = []
    previewView.updateScriptEvaluator = { script, completion in
      previewScripts.append(script)
      completion(true, nil)
    }
    let previewCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    previewCoordinator.attach(view: previewView)
    previewCoordinator.submit(request: requestC, autoReload: true, initial: true)

    XCTAssertEqual(previewScripts.count, 1)
    let replayedScript = try XCTUnwrap(previewScripts.first)
    XCTAssertTrue(replayedScript.contains("queued-C"), replayedScript)
  }

  @MainActor
  func testHandoffWhileUnsettledPreservesAutoReloadGate() throws {
    let store = PreviewContinuityStore()
    store.configureForLayout(keepsLiveSession: true)
    let themeManager = ThemeManager()
    let docID = UUID()
    let docURL = URL(fileURLWithPath: "/tmp/auto-reload-gate.md")

    let requestA = PreviewRenderRequest(
      markdown: "base-A",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)
    let requestB = PreviewRenderRequest(
      markdown: "accepted-B",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)
    let requestC = PreviewRenderRequest(
      markdown: "blocked-C",
      fontSize: 15,
      theme: .gfm,
      skin: .default,
      documentURL: docURL,
      refreshToken: 0,
      documentID: docID)

    let splitView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 500, height: 400), continuityStore: store)
    let splitCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    splitCoordinator.attach(view: splitView)
    splitCoordinator.submit(request: requestA, autoReload: true, initial: true)
    splitView.finishActiveNavigationForTesting()

    var pendingBCompletion: ((Any?, Error?) -> Void)?
    splitView.updateScriptEvaluator = { _, completion in
      pendingBCompletion = completion
    }
    // Accept B while Auto Reload is on; leave B in flight.
    splitCoordinator.submit(request: requestB, autoReload: true, initial: true)
    let finishB = try XCTUnwrap(pendingBCompletion)

    // Pause Auto Reload and type C -> coordinator gates C.
    splitCoordinator.submit(request: requestC, autoReload: false, initial: false)

    // Switch `.split` -> `.preview` BEFORE B completes with Auto Reload still off.
    store.configureForLayout(keepsLiveSession: true)
    let previewView = PreviewWebView(
      frame: NSRect(x: 0, y: 0, width: 1000, height: 400), continuityStore: store)
    var previewScripts: [String] = []
    previewView.updateScriptEvaluator = { script, completion in
      previewScripts.append(script)
      completion(true, nil)
    }
    let previewCoordinator = PreviewRepresentable.Coordinator(themeManager: themeManager)
    previewCoordinator.attach(view: previewView)
    previewCoordinator.submit(request: requestC, autoReload: false, initial: true)
    PreviewRepresentable.dismantleNSView(splitView, coordinator: splitCoordinator)

    // Completing B must not leak gated edit C onto the preview.
    finishB(true, nil)
    XCTAssertTrue(
      previewScripts.allSatisfy { !$0.contains("blocked-C") },
      "paused Auto Reload must keep blocking C across unsettled handoff: \(previewScripts)")
  }

  // MARK: - Helpers

  private static func makeLargeTableMarkdown(approximateBytes: Int) -> String {
    var lines = [
      "# Table Load Fixture",
      "",
      "| Row | Col1 | Col2 | Col3 | Notes |",
      "| --- | --- | --- | --- | --- |",
    ]
    var byteCount = lines.joined(separator: "\n").utf8.count
    var row = 1
    while byteCount < approximateBytes {
      let line =
        "| R\(String(format: "%04d", row)) | alpha_\(row) | beta_\(row) | gamma_\(row) | zażółć gęślą jaźń 😀 |"
      lines.append(line)
      byteCount += line.utf8.count + 1
      row += 1
    }
    return lines.joined(separator: "\n")
  }

  private static func makeDocument(
    body: String,
    styleHTML: String = "",
    katexJavaScript: String? = nil,
    katexCSS: String? = nil,
    containsMath: Bool = false,
    sourceURL: URL? = nil,
    refreshToken: Int = 0,
    documentID: UUID? = nil
  ) -> PreviewDocument {
    PreviewDocument(
      html: "<html><body><article class=\"markdown-body\">\(body)</article></body></html>",
      baseURL: nil,
      bodyHTML: body,
      styleHTML: styleHTML,
      mermaidJavaScript: nil,
      katexJavaScript: katexJavaScript,
      katexCSS: katexCSS,
      containsMath: containsMath,
      sourceURL: sourceURL,
      refreshToken: refreshToken,
      documentID: documentID)
  }
}
