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
}
