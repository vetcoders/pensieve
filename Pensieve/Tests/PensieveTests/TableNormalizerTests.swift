import XCTest

@testable import Pensieve

final class TableNormalizerTests: XCTestCase {
  func testAlreadyCleanMarkdownTableIsIdempotent() {
    let input = """
      | a | b |
      |---|---|
      | c | d |
      """

    XCTAssertEqual(TableNormalizer.normalize(input), input)
  }

  func testBoxDrawingTableConvertsToMarkdown() {
    let input = """
      \u{250C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{252C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2510}
      \u{2502} Name \u{2502} Key \u{2502}
      \u{251C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{253C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2524}
      \u{2502} Copy \u{2502} \u{2318}C  \u{2502}
      \u{2514}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2534}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2518}
      """

    XCTAssertEqual(
      TableNormalizer.normalize(input),
      """
      | Name | Key |
      |---|---|
      | Copy | \u{2318}C |
      """
    )
  }

  func testASCIIBorderTableConvertsToMarkdown() {
    let input = """
      +------+-----+
      | a    | b   |
      +------+-----+
      | c    | d   |
      +------+-----+
      """

    XCTAssertEqual(
      TableNormalizer.normalize(input),
      """
      | a | b |
      |---|---|
      | c | d |
      """
    )
  }

  func testEmptyLeadingCellIsAnIndependentMarkdownRow() {
    let input = """
      | Item | Notes |
      |------|-------|
      | A | first |
      | | wrapped |
      | B | done |
      """

    XCTAssertEqual(TableNormalizer.normalize(input), input)
  }

  func testRaggedAmbiguousInputIsLeftUnchanged() {
    let input = """
      | a | b |
      | c | d | e |
      | f | g | h | i |
      """

    XCTAssertEqual(TableNormalizer.normalize(input), input)
  }

  func testSurroundingProseIsPreserved() {
    let input = "before  \n| a | b |\n| c | d |\nafter\t"

    XCTAssertEqual(
      TableNormalizer.normalize(input),
      "before  \n| a | b |\n|---|---|\n| c | d |\nafter\t"
    )
  }

  func testANSIEscapedTerminalOutputIsStripped() {
    let input = """
      \u{001B}[31m\u{2502} A \u{2502} B \u{2502}\u{001B}[0m
      \u{2502} C \u{2502} D \u{2502}
      """

    XCTAssertEqual(
      TableNormalizer.normalize(input),
      """
      | A | B |
      |---|---|
      | C | D |
      """
    )
  }

  func testASCIISafeReplacementsAreOptIn() {
    let input = """
      | Key | Done |
      |-----|------|
      | \u{2318}C | \u{2713} |
      """

    XCTAssertEqual(TableNormalizer.normalize(input), input)
    XCTAssertEqual(
      TableNormalizer.normalize(input, asciiSafe: true),
      """
      | Key | Done |
      |-----|------|
      | CmdC | [x] |
      """
    )
  }

  func testEmptyAndNoTableInputReturnUnchanged() {
    XCTAssertEqual(TableNormalizer.normalize(""), "")
    XCTAssertEqual(TableNormalizer.normalize("plain\ntext"), "plain\ntext")
    XCTAssertFalse(TableNormalizer.containsTableSmell("plain\ntext"))
  }

  func testExistingTablesAndCodeRetainEveryCellAndLineEnding() {
    let source = [
      "– prose", "| A | B |", "|:---|---:|", #"| A\|B | 17 |"#,
      "| | 10 mg |", "| - | - |", "", "```text", "| a | b |", "| c | d |", "```", "",
    ]
    .joined(separator: "\r\n")
    XCTAssertEqual(TableNormalizer.normalize(source, asciiSafe: true), source)
  }

  func testAmbiguousWidthIsNeverTruncatedToTheMajorityWidth() {
    let source = "| a | b |\n| x | y | 17 |\n| c | d |"
    XCTAssertEqual(TableNormalizer.normalize(source), source)
  }

  func testUnicodeSeparatorsCannotCloseCodeFenceOrShiftSelectionLines() {
    let rows = "│ A │ B │\r\n│ 1 │ 2 │"
    for separator in ["\u{2028}", "\u{2029}"] {
      let prefix = "```text\rcode" + separator + "```\r\n"
      let suffix = "\n```"
      let source = prefix + rows + suffix
      XCTAssertEqual(TableNormalizer.normalize(source), source)
      XCTAssertEqual(
        TableNormalizer.normalize(rows, source: .paste, prefix: prefix[...], suffix: suffix[...]),
        rows)
      XCTAssertEqual(
        TableNormalizer.normalize(rows, source: .paste, prefix: ("partial" + separator)[...]),
        rows)
    }
  }

  func testAutomaticPastePreservesNegativeMarkdownFixtures() {
    for input in [
      "| A | B |\n| xxx | yyy |\n| 1 | 2 |",
      "| A | B |\n| 1 | 2 |",
      "| A | B | C |\n| --- | --- |\n| 1 | 2 | 3 |",
    ] {
      XCTAssertEqual(TableNormalizer.normalize(input, source: .paste), input)
    }
  }

  @MainActor
  func testSelectionInsideFenceIsProtectedForPasteAndExplicitTidy() {
    let terminal = "│ A │ B │\n│ 1 │ 2 │"
    let text = "préface 🐕\n```text\n" + terminal + "\n```"
    let surface = MarkdownEditorSurface(text: text, fontSize: 14)
    surface.textView.setSelectedRange((text as NSString).range(of: terminal))
    XCTAssertFalse(surface.tidyTable(asciiSafe: false))
    XCTAssertFalse(surface.textView.pasteTableIfNeeded(terminal))
    XCTAssertEqual(surface.textStorage.string, text)
  }

  @MainActor
  func testReplacingSelectionWithTerminalTableCanUndoBackToOriginalDocument() {
    let text = "avant 🐕\nà remplacer\naprès"
    let surface = MarkdownEditorSurface(text: text, fontSize: 14)
    surface.textView.setSelectedRange((text as NSString).range(of: "à remplacer"))
    XCTAssertTrue(surface.textView.pasteTableIfNeeded("│ A │ B │\n│ 1 │ 2 │"))
    let pasted = "avant 🐕\n| A | B |\n|---|---|\n| 1 | 2 |\naprès"
    XCTAssertEqual(surface.textStorage.string, pasted)
    surface.textView.undoManager?.undo()
    XCTAssertEqual(surface.textStorage.string, text)
    surface.textView.undoManager?.redo()
    XCTAssertEqual(surface.textStorage.string, pasted)
  }

  func testLiteralPipesInBoxDrawnCellsDoNotCreateColumns() {
    let source = "│ a|b │ c │\n│ d|e │ f │"
    XCTAssertEqual(TableNormalizer.normalize(source, source: .paste), source)
  }

  @MainActor
  func testUndoOfSmartPasteAtCaretRestoresRawTerminalText() {
    let raw = "│ A │ B │\n│ 1 │ 2 │"
    let surface = MarkdownEditorSurface(text: "", fontSize: 14)
    XCTAssertTrue(surface.textView.pasteTableIfNeeded(raw))
    surface.textView.undoManager?.undo()
    XCTAssertEqual(surface.textStorage.string, raw)
    surface.textView.undoManager?.redo()
    XCTAssertEqual(surface.textStorage.string, "| A | B |\n|---|---|\n| 1 | 2 |")
  }

  func testContainsTableSmellRecognizesBoxAndPipeRows() {
    XCTAssertTrue(TableNormalizer.containsTableSmell("\u{2502} a \u{2502} b \u{2502}"))
    XCTAssertTrue(TableNormalizer.containsTableSmell("| a | b | c |"))
  }

  func testContainsMarkdownTableDetectsValidGFMTablesOnly() {
    XCTAssertTrue(TableNormalizer.containsMarkdownTable("| A | B |\n|---|---|\n| A \\| B | 1 |"))
    XCTAssertTrue(TableNormalizer.containsMarkdownTable("A | B\n---|---\n1 | 2"))
    XCTAssertFalse(TableNormalizer.containsMarkdownTable("A\tB\n1\t2"))
    XCTAssertFalse(TableNormalizer.containsMarkdownTable("plain text"))
  }

  func testProtectedPasteContextBlocksFencedCodeAndExistingTables() {
    XCTAssertTrue(
      TableNormalizer.isProtectedPasteContext(prefix: "```swift\n"[...], suffix: "\n```"[...]))
    XCTAssertTrue(
      TableNormalizer.isProtectedPasteContext(prefix: "```text\n"[...], suffix: ""[...]))
    XCTAssertTrue(
      TableNormalizer.isProtectedPasteContext(
        prefix: "| A | B |\n|---|---|\n| 1 | "[...], suffix: " |"[...]))
    XCTAssertFalse(
      TableNormalizer.isProtectedPasteContext(prefix: "```text\ncode\n```\n"[...], suffix: ""[...]))
    XCTAssertFalse(
      TableNormalizer.isProtectedPasteContext(prefix: "Intro paragraph\n"[...], suffix: ""[...]))
  }
}
