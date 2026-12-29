import AppKit
import SwiftUI
import XCTest

@testable import Pensieve

@MainActor
final class AskEditApprovalTests: XCTestCase {
  func testParsesDocumentReplaceJSONIntoRemovedAndAddedDiffLines() throws {
    let summary = """
      {"revision":"rev-42abcdef","old_text":"line one\\nold middle\\nline three","new_text":"line one\\nnew middle\\nextra line\\nline three"}
      """
    let payload = AskEditApprovalDiff.parse(summary: summary)
    guard case .replacement(let preview) = payload else {
      return XCTFail("expected structured replacement preview")
    }
    XCTAssertEqual(preview.revision, "rev-42abcdef")
    XCTAssertEqual(preview.removedLineCount, 1)
    XCTAssertEqual(preview.addedLineCount, 2)
    XCTAssertEqual(preview.truncatedLineCount, 0)
    XCTAssertEqual(
      preview.lines.map(\.kind),
      [.context, .removed, .added, .added, .context])
    XCTAssertEqual(
      preview.lines.map(\.text),
      ["line one", "old middle", "new middle", "extra line", "line three"])
  }

  func testPureInsertionAndPureDeletionDiffs() {
    let insertJSON = #"{"revision":"r1","old_text":"","new_text":"first\nsecond"}"#
    guard case .replacement(let inserted) = AskEditApprovalDiff.parse(summary: insertJSON) else {
      return XCTFail("expected replacement")
    }
    XCTAssertEqual(inserted.removedLineCount, 0)
    XCTAssertEqual(inserted.addedLineCount, 2)
    XCTAssertTrue(inserted.lines.allSatisfy { $0.kind == .added })

    let deleteJSON = #"{"revision":"r2","old_text":"gone","new_text":""}"#
    guard case .replacement(let deleted) = AskEditApprovalDiff.parse(summary: deleteJSON) else {
      return XCTFail("expected replacement")
    }
    XCTAssertEqual(deleted.removedLineCount, 1)
    XCTAssertEqual(deleted.addedLineCount, 0)
    XCTAssertEqual(deleted.lines.first?.kind, .removed)
  }

  func testGracefulFallbackForNonReplacementJSONAndPlainStrings() {
    let otherJSON = #"{"tool":"custom","count":3}"#
    guard case .rawSummary(let pretty) = AskEditApprovalDiff.parse(summary: otherJSON) else {
      return XCTFail("expected rawSummary fallback")
    }
    XCTAssertTrue(pretty.contains("\n"), "valid non-replacement JSON should pretty-print")
    XCTAssertTrue(pretty.contains("\"tool\""))

    let raw = "unstructured summary text"
    XCTAssertEqual(AskEditApprovalDiff.parse(summary: raw), .rawSummary(raw))
  }

  func testLargeDiffBoundsRenderedLinesWhileKeepingExactCounts() {
    let oldText = (0..<300).map { "old \($0)" }.joined(separator: "\n")
    let newText = (0..<300).map { "new \($0)" }.joined(separator: "\n")
    let result = AskEditApprovalDiff.diffLines(oldText: oldText, newText: newText, maxLines: 50)
    XCTAssertEqual(result.lines.count, 50)
    XCTAssertEqual(result.removed, 300)
    XCTAssertEqual(result.added, 300)
    XCTAssertEqual(result.truncated, 550)
  }

  func testApprovalSlotNeverClipsInsideHostedDockOrMinimumFloatingPanel() {
    let summary = #"{"revision":"rev-1","old_text":"before","new_text":"after"}"#
    let payload = AskEditApprovalDiff.parse(summary: summary)
    let desired = AskEditApprovalDiff.recommendedHeight(for: payload)
    XCTAssertGreaterThanOrEqual(desired, AskSurfaceLayout.approvalMinHeight)
    XCTAssertLessThanOrEqual(desired, AskSurfaceLayout.approvalMaxHeight)

    // 1. Expanded dock
    let expandedDock = AskSurfaceLayout.allocateHosted(
      content: CGSize(width: 900, height: 398),
      presentation: .expandedDefault,
      approvalHeight: desired,
      composerHeight: 56)
    XCTAssertEqual(expandedDock.approval.height, desired, accuracy: 0.01)
    XCTAssertGreaterThanOrEqual(expandedDock.approval.height, AskSurfaceLayout.approvalMinHeight)
    XCTAssertGreaterThanOrEqual(expandedDock.composer.height, AskSurfaceLayout.composerMinHeight)
    XCTAssertLessThanOrEqual(expandedDock.composer.height, AskSurfaceLayout.composerMaxHeight)
    XCTAssertGreaterThan(expandedDock.transcript.height, 70)
    XCTAssertLessThanOrEqual(expandedDock.transcript.maxY, expandedDock.approval.minY + 0.01)
    XCTAssertLessThanOrEqual(expandedDock.approval.maxY, expandedDock.composer.minY + 0.01)
    XCTAssertLessThanOrEqual(expandedDock.composer.maxY, expandedDock.askRegion.maxY + 0.01)

    // 2. Minimum floating panel (360 x 260)
    var floating = AskPresentationState.expandedDefault
    floating.mode = .floating
    let minFloat = AskSurfaceLayout.allocateHosted(
      content: CGSize(width: 360, height: 260),
      presentation: floating,
      approvalHeight: desired,
      composerHeight: 56)
    XCTAssertGreaterThanOrEqual(minFloat.approval.height, AskSurfaceLayout.approvalMinHeight)
    XCTAssertGreaterThanOrEqual(minFloat.composer.height, AskSurfaceLayout.composerMinHeight)
    XCTAssertLessThanOrEqual(minFloat.composer.maxY, 260.01)
  }

  func testEditApprovalViewHostsWithoutWindowAndPreservesActionButtons() {
    let request = AskToolApprovalRequest(
      sessionId: "s1",
      threadId: "t1",
      callId: "c1",
      tool: "document_replace",
      summary: #"{"revision":"rev-9","old_text":"alpha","new_text":"beta"}"#)
    let view = AskEditApprovalView(
      request: request,
      tokens: PensieveTheme.graphite.tokens,
      onDecline: {},
      onApprove: {})
    let hosting = NSHostingView(rootView: view)
    hosting.frame = CGRect(x: 0, y: 0, width: 420, height: 180)
    hosting.layoutSubtreeIfNeeded()
    XCTAssertGreaterThan(hosting.fittingSize.height, 0)
    XCTAssertLessThanOrEqual(hosting.bounds.height, 180)
  }

  func testApprovalDiffIncludesDeletionAfter240UnchangedLinesAndScrollsInMinimumPanel() throws {
    let unchanged = (1...240).map { "unchanged line \($0)" }
    let deletedLine = "DELETED_SENTINEL_LINE_241"
    let oldText = (unchanged + [deletedLine]).joined(separator: "\n")
    let newText = unchanged.joined(separator: "\n")
    let arguments = try JSONSerialization.data(withJSONObject: [
      "path": "/ws/B.md",
      "revision": "rev-a",
      "old_text": oldText,
      "new_text": newText,
    ])
    let summary = String(decoding: arguments, as: UTF8.self)

    let payload = AskEditApprovalDiff.parse(summary: summary)
    guard case .replacement(let preview) = payload else {
      return XCTFail("expected structured replacement preview")
    }
    XCTAssertTrue(payload.canApprove)
    XCTAssertEqual(preview.truncatedLineCount, 0)
    XCTAssertEqual(preview.removedLineCount, 1)
    XCTAssertEqual(preview.addedLineCount, 0)
    XCTAssertEqual(preview.lines.count, 241)
    XCTAssertEqual(preview.lines.last?.kind, .removed)
    XCTAssertEqual(preview.lines.last?.text, deletedLine)

    var floating = AskPresentationState.expandedDefault
    floating.mode = .floating
    let allocation = AskSurfaceLayout.allocateHosted(
      content: CGSize(
        width: AskSurfaceLayout.minimumPanelWidth, height: AskSurfaceLayout.minimumPanelHeight),
      presentation: floating,
      approvalHeight: AskEditApprovalDiff.recommendedHeight(for: payload),
      composerHeight: AskSurfaceLayout.composerMinHeight)
    let request = AskToolApprovalRequest(
      sessionId: "s1",
      threadId: "t1",
      callId: "c1",
      tool: "document_replace",
      summary: summary,
      document: "/ws/A.md")
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: allocation.approval.size),
      styleMask: [.titled],
      backing: .buffered,
      defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let hosting = NSHostingView(
      rootView: AskEditApprovalView(
        request: request,
        tokens: PensieveTheme.graphite.tokens,
        onDecline: {},
        onApprove: {}))
    hosting.sizingOptions = []
    hosting.frame = CGRect(origin: .zero, size: allocation.approval.size)
    window.contentView = hosting
    window.setContentSize(allocation.approval.size)
    hosting.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date())
    hosting.layoutSubtreeIfNeeded()

    let buttons = Self.findButtons(in: hosting)
    XCTAssertTrue(
      buttons.contains {
        $0.accessibilityIdentifier() == "pensieve.ask.approval.decline" || $0.title == "Decline"
      })
    XCTAssertTrue(
      buttons.contains {
        $0.accessibilityIdentifier() == "pensieve.ask.approval.allow" || $0.title == "Allow once"
      })
    let scrollView = try XCTUnwrap(
      Self.findScrollView(in: hosting),
      "approval card must wrap the diff in a vertical scroll view")
    let documentView = try XCTUnwrap(scrollView.documentView)
    XCTAssertGreaterThan(
      documentView.bounds.height, scrollView.contentView.bounds.height,
      "241-line diff must overflow and scroll inside the smallest supported panel")
  }

  func testMalformedOrUnboundApprovalOffersOnlyDecline() {
    let malformedCases = [
      "{not valid json",
      #"{"old_text":"a","new_text":"b"}"#,
      #"{"revision":"","old_text":"a","new_text":"b"}"#,
      #"{"revision":42,"old_text":"a","new_text":"b"}"#,
      #"{"revision":"rev-1","new_text":"b"}"#,
    ]
    for summary in malformedCases {
      let payload = AskEditApprovalDiff.parse(summary: summary)
      XCTAssertFalse(payload.canApprove, "malformed payload must not be approvable: \(summary)")
      let request = AskToolApprovalRequest(
        sessionId: "s1", threadId: "t1", callId: "c1", tool: "document_replace",
        summary: summary, document: "/ws/A.md")
      let buttons = Self.renderedButtons(for: request)
      XCTAssertTrue(
        buttons.contains {
          $0.accessibilityIdentifier() == "pensieve.ask.approval.decline" || $0.title == "Decline"
        },
        "Decline must stay visible for malformed payload: \(summary)")
      XCTAssertFalse(
        buttons.contains {
          $0.accessibilityIdentifier() == "pensieve.ask.approval.allow" || $0.title == "Allow once"
        },
        "Allow once must be hidden for malformed payload: \(summary)")
    }

    let unboundRequest = AskToolApprovalRequest(
      sessionId: "s1", threadId: "t1", callId: "c1", tool: "document_replace",
      summary: #"{"revision":"rev-1","old_text":"a","new_text":"b"}"#, document: nil)
    let unboundButtons = Self.renderedButtons(for: unboundRequest)
    XCTAssertTrue(
      unboundButtons.contains {
        $0.accessibilityIdentifier() == "pensieve.ask.approval.decline" || $0.title == "Decline"
      })
    XCTAssertFalse(
      unboundButtons.contains {
        $0.accessibilityIdentifier() == "pensieve.ask.approval.allow" || $0.title == "Allow once"
      })
  }

  private static func renderedButtons(for request: AskToolApprovalRequest) -> [NSButton] {
    let size = CGSize(width: 360, height: 180)
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.titled],
      backing: .buffered,
      defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let hosting = NSHostingView(
      rootView: AskEditApprovalView(
        request: request,
        tokens: PensieveTheme.graphite.tokens,
        onDecline: {},
        onApprove: {}))
    hosting.sizingOptions = []
    hosting.frame = CGRect(origin: .zero, size: size)
    window.contentView = hosting
    window.setContentSize(size)
    hosting.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date())
    hosting.layoutSubtreeIfNeeded()
    return findButtons(in: hosting)
  }

  private static func findButtons(in root: NSView) -> [NSButton] {
    var result: [NSButton] = []
    if let button = root as? NSButton { result.append(button) }
    for child in root.subviews { result.append(contentsOf: findButtons(in: child)) }
    return result
  }

  private static func findScrollView(in root: NSView) -> NSScrollView? {
    if let scroll = root as? NSScrollView { return scroll }
    for child in root.subviews {
      if let match = findScrollView(in: child) { return match }
    }
    return nil
  }
}
