import AppKit
import XCTest

@testable import Pensieve

final class TablePasteHTMLTSVTests: XCTestCase {
  // MARK: - HTML -> GFM Markdown

  func testHTMLControlTableWithMultilineCellsEntitiesPipesAndFragmentWrappers() {
    let html = """
      <html>
      <head>
        <meta charset="utf-8">
        <style>table { border-collapse: collapse; } td > p { margin: 0; }</style>
        <script>if (1 < 2) { console.log("ignored"); }</script>
      </head>
      <body>
      <!--StartFragment-->
      <table>
        <colgroup><col width="120"><col width="200"><col width="140"></colgroup>
        <thead>
          <tr><th>Term</th><th>Notes</th><th>Formula</th></tr>
        </thead>
        <tbody>
          <tr>
            <td>R&amp;D &lt;2026&gt;</td>
            <td>Line 1<br>Line 2<p>Para 3</p></td>
            <td>A | B &amp; &quot;ok&quot; &#39;x&#39; &#x2014; &#160;end</td>
          </tr>
        </tbody>
      </table>
      <!--EndFragment-->
      </body>
      </html>
      """

    let expected = """
      | Term | Notes | Formula |
      |---|---|---|
      | R&D \\<2026> | Line 1<br>Line 2<br>Para 3 | A \\| B & "ok" 'x' \u{2014} end |
      """

    XCTAssertEqual(TableNormalizer.markdownTable(fromHTML: html), expected)
    let rendered = MarkdownRenderer().render(expected).body
    XCTAssertTrue(rendered.contains("R&amp;D &lt;2026&gt;"), rendered)
  }

  func testHTMLCellMultilineVariantsAndEscapedPipePreservation() {
    let html = """
      <table>
        <tr><th>Kind</th><th>Content</th></tr>
        <tr><td>Divs</td><td><div>Alpha</div><div>Beta</div></td></tr>
        <tr><td>List</td><td><ul><li>One</li><li>Two</li></ul></td></tr>
        <tr><td>RawNewline</td><td>First line
      Second line</td></tr>
        <tr><td>EscapedPipe</td><td>A \\| B and C | D</td></tr>
      </table>
      """

    let expected = """
      | Kind | Content |
      |---|---|
      | Divs | Alpha<br>Beta |
      | List | One<br>Two |
      | RawNewline | First line<br>Second line |
      | EscapedPipe | A \\\\\\| B and C \\| D |
      """

    XCTAssertEqual(TableNormalizer.markdownTable(fromHTML: html), expected)
  }

  func testHTMLInlineFormattingAndSafeLinks() {
    let html = """
      <table>
        <tr><th>Feature</th><th>Rendered</th></tr>
        <tr>
          <td><strong>Bold</strong> &amp; <em>Italic</em></td>
          <td><code>a | b</code> <del>old</del> <a href="https://example.com">Docs</a></td>
        </tr>
        <tr>
          <td><b>B</b> <i>I</i> <s>S</s></td>
          <td><a href="javascript:alert(1)">Unsafe</a></td>
        </tr>
      </table>
      """

    let expected = """
      | Feature | Rendered |
      |---|---|
      | **Bold** & *Italic* | `a \\| b` ~~old~~ [Docs](https://example.com) |
      | **B** *I* ~~S~~ | Unsafe |
      """

    XCTAssertEqual(TableNormalizer.markdownTable(fromHTML: html), expected)
  }

  func testHTMLColumnAlignmentsFromAlignAttributeAndInlineStyle() {
    let html = """
      <table>
        <thead>
          <tr>
            <th align="left">Left</th>
            <th style="font-weight: bold; text-align: center !important">Center</th>
            <th style="text-align: right;">Right</th>
            <th>Default</th>
          </tr>
        </thead>
        <tbody>
          <tr><td>a</td><td>b</td><td>c</td><td>d</td></tr>
        </tbody>
      </table>
      """

    let expected = """
      | Left | Center | Right | Default |
      |:---|:---:|---:|---|
      | a | b | c | d |
      """

    XCTAssertEqual(TableNormalizer.markdownTable(fromHTML: html), expected)
  }

  func testHTMLColspanPadsWithEmptyCellsAndTfootOrdersLast() {
    let html = """
      <table>
        <thead><tr><th>Item</th><th colspan="2">Details</th></tr></thead>
        <tfoot><tr><td>Total</td><td>3</td><td>done</td></tr></tfoot>
        <tbody><tr><td>A</td><td>1</td><td>2</td></tr></tbody>
      </table>
      """

    let expected = """
      | Item | Details |  |
      |---|---|---|
      | A | 1 | 2 |
      | Total | 3 | done |
      """

    XCTAssertEqual(TableNormalizer.markdownTable(fromHTML: html), expected)
  }

  func testHTMLExcelFragmentInsideTableElementConvertsCleanly() {
    let html = """
      <html><body><table><!--StartFragment--><tr><td>Col 1</td><td>Col 2</td></tr><tr><td>10</td><td>20</td></tr><!--EndFragment--></table></body></html>
      """

    let expected = """
      | Col 1 | Col 2 |
      |---|---|
      | 10 | 20 |
      """

    XCTAssertEqual(TableNormalizer.markdownTable(fromHTML: html), expected)
  }

  func testHTMLRejectsNonTablesEmptyTablesSingleCellAndSurroundingProse() {
    XCTAssertNil(TableNormalizer.markdownTable(fromHTML: "<p>Hello <strong>world</strong></p>"))
    XCTAssertNil(TableNormalizer.markdownTable(fromHTML: "<table></table>"))
    XCTAssertNil(TableNormalizer.markdownTable(fromHTML: "<table><tr></tr></table>"))
    XCTAssertNil(
      TableNormalizer.markdownTable(fromHTML: "<table><tr><td>&nbsp;</td><td> </td></tr></table>"))
    XCTAssertNil(
      TableNormalizer.markdownTable(fromHTML: "<table><tr><td>Only one cell</td></tr></table>"))
    XCTAssertNil(
      TableNormalizer.markdownTable(
        fromHTML: "<table><tr><td colspan=\"3\">Single cell with colspan</td></tr></table>"))

    let proseAndTable = """
      <html><body>
      <p>Introductory paragraph that must not be lost.</p>
      <table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>
      <p>Closing paragraph.</p>
      </body></html>
      """
    XCTAssertNil(TableNormalizer.markdownTable(fromHTML: proseAndTable))

    let twoTables = """
      <table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>
      <table><tr><th>C</th><th>D</th></tr><tr><td>3</td><td>4</td></tr></table>
      """
    XCTAssertNil(TableNormalizer.markdownTable(fromHTML: twoTables))
  }

  func testHTMLRowspanReservesOccupiedColumnsAndStopsAtRowGroupBoundary() {
    let basicRowspan = """
      <table>
        <thead><tr><th>Group</th><th>Value</th></tr></thead>
        <tbody>
          <tr><td rowspan="2">A</td><td align="right">1</td></tr>
          <tr><td>2</td></tr>
        </tbody>
      </table>
      """
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromHTML: basicRowspan),
      """
      | Group | Value |
      |---|---:|
      | A | 1 |
      |  | 2 |
      """
    )

    let rowspanZeroScopedToTbody = """
      <table>
        <thead><tr><th>Group</th><th>Metric</th></tr></thead>
        <tbody>
          <tr><td rowspan="0">G1</td><td>10</td></tr>
          <tr><td>20</td></tr>
        </tbody>
        <tfoot>
          <tr><td>Total</td><td>30</td></tr>
        </tfoot>
      </table>
      """
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromHTML: rowspanZeroScopedToTbody),
      """
      | Group | Metric |
      |---|---|
      | G1 | 10 |
      |  | 20 |
      | Total | 30 |
      """
    )
  }

  func testTSVAndHTMLEscapeLiteralMarkupAndMarkdownWithoutBreakingGeneratedFormatting() throws {
    let tsv = "Name\tValue\nHTML\t<br>\nStyle\t*literal* _u_ ~~s~~ `c` [x](y)"
    let tsvMarkdown = try XCTUnwrap(TableNormalizer.markdownTable(fromTSV: tsv))
    let tsvRendered = MarkdownRenderer().render(tsvMarkdown).body
    XCTAssertTrue(tsvRendered.contains("&lt;br&gt;"), tsvRendered)
    XCTAssertFalse(tsvRendered.contains("<br>"), tsvRendered)
    XCTAssertTrue(tsvRendered.contains("*literal*"), tsvRendered)
    XCTAssertFalse(tsvRendered.contains("<em>"), tsvRendered)

    let html = """
      <table>
        <tr><th>Kind</th><th>Displayed</th></tr>
        <tr>
          <td><strong>Bold</strong></td>
          <td>&lt;em&gt;sample&lt;/em&gt; &amp; *star*<br>next</td>
        </tr>
        <tr>
          <td>Code</td>
          <td><code>*raw* | &lt;tag&gt;</code></td>
        </tr>
      </table>
      """
    let htmlMarkdown = try XCTUnwrap(TableNormalizer.markdownTable(fromHTML: html))
    let htmlRendered = MarkdownRenderer().render(htmlMarkdown).body
    XCTAssertTrue(htmlRendered.contains("<strong>Bold</strong>"), htmlRendered)
    XCTAssertTrue(htmlRendered.contains("&lt;em&gt;sample&lt;/em&gt;"), htmlRendered)
    XCTAssertFalse(htmlRendered.contains("<em>sample</em>"), htmlRendered)
    XCTAssertTrue(htmlRendered.contains("*star*<br>next"), htmlRendered)
    XCTAssertTrue(htmlRendered.contains("<code>*raw* | &lt;tag&gt;</code>"), htmlRendered)

    // Literal HTML entity text must stay visible rather than being decoded by Markdown.
    let entityTSV = try XCTUnwrap(TableNormalizer.markdownTable(fromTSV: "Name\tValue\nA\t&copy;"))
    let entityTSVRendered = MarkdownRenderer().render(entityTSV).body
    XCTAssertTrue(entityTSVRendered.contains("&amp;copy;"), entityTSVRendered)
    XCTAssertFalse(entityTSVRendered.contains("©"), entityTSVRendered)

    let entityHTML = try XCTUnwrap(
      TableNormalizer.markdownTable(
        fromHTML:
          "<table><tr><th>Name</th><th>Value</th></tr><tr><td>A</td><td>&amp;copy;</td></tr></table>"
      )
    )
    let entityHTMLRendered = MarkdownRenderer().render(entityHTML).body
    XCTAssertTrue(entityHTMLRendered.contains("&amp;copy;"), entityHTMLRendered)
    XCTAssertFalse(entityHTMLRendered.contains("©"), entityHTMLRendered)

    // Preformatted code blocks inside HTML cells must retain line indentation.
    let preCodeHTML = """
      <table>
        <tr><th>Kind</th><th>Snippet</th></tr>
        <tr><td>Code</td><td><pre><code>    first
              second</code></pre></td></tr>
      </table>
      """
    let preCodeMarkdown = try XCTUnwrap(TableNormalizer.markdownTable(fromHTML: preCodeHTML))
    XCTAssertTrue(preCodeMarkdown.contains("`    first`<br>`        second`"), preCodeMarkdown)

    // Adjacent inline formatting elements without intervening whitespace must
    // coalesce (or choose non-colliding delimiters) so rendered Markdown never
    // leaks literal delimiter characters into cell text.
    let adjacentInlineHTML = """
      <table>
        <tr><th>Case</th><th>Output</th></tr>
        <tr><td>Code</td><td><code>a</code><code>b</code></td></tr>
        <tr><td>Separated</td><td><code>a</code> <code>b</code></td></tr>
        <tr><td>Italic</td><td><em>a</em><em>b</em></td></tr>
        <tr><td>Bold</td><td><strong>a</strong><strong>b</strong></td></tr>
        <tr><td>Strike</td><td><s>a</s><s>b</s></td></tr>
        <tr><td>Mixed1</td><td><em>a</em><strong>b</strong></td></tr>
        <tr><td>Mixed2</td><td><strong>a</strong><em>b</em></td></tr>
      </table>
      """
    let adjacentInlineMarkdown = try XCTUnwrap(
      TableNormalizer.markdownTable(fromHTML: adjacentInlineHTML))
    XCTAssertTrue(adjacentInlineMarkdown.contains("| Code | `ab` |"), adjacentInlineMarkdown)
    XCTAssertFalse(adjacentInlineMarkdown.contains("`a``b`"), adjacentInlineMarkdown)
    XCTAssertTrue(
      adjacentInlineMarkdown.contains("| Separated | `a` `b` |"), adjacentInlineMarkdown)
    XCTAssertTrue(adjacentInlineMarkdown.contains("| Italic | *ab* |"), adjacentInlineMarkdown)
    XCTAssertTrue(adjacentInlineMarkdown.contains("| Bold | **ab** |"), adjacentInlineMarkdown)
    XCTAssertTrue(adjacentInlineMarkdown.contains("| Strike | ~~ab~~ |"), adjacentInlineMarkdown)
    XCTAssertTrue(
      adjacentInlineMarkdown.contains("| Mixed1 | _a_**b** |"), adjacentInlineMarkdown)
    XCTAssertTrue(
      adjacentInlineMarkdown.contains("| Mixed2 | **a**_b_ |"), adjacentInlineMarkdown)

    let adjacentRendered = MarkdownRenderer().render(adjacentInlineMarkdown).body
    XCTAssertTrue(adjacentRendered.contains("<em>ab</em>"), adjacentRendered)
    XCTAssertTrue(adjacentRendered.contains("<strong>ab</strong>"), adjacentRendered)
    XCTAssertTrue(adjacentRendered.contains("<del>ab</del>"), adjacentRendered)
    XCTAssertTrue(adjacentRendered.contains("<em>a</em><strong>b</strong>"), adjacentRendered)
    XCTAssertTrue(adjacentRendered.contains("<strong>a</strong><em>b</em>"), adjacentRendered)

    // Non-empty <caption> text must be preserved above the generated Markdown table.
    let captionedHTML = """
      <table>
        <caption>2026 Revenue</caption>
        <tr><th>Region</th><th>Total</th></tr>
        <tr><td>EU</td><td>100</td></tr>
      </table>
      """
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromHTML: captionedHTML),
      """
      2026 Revenue

      | Region | Total |
      |---|---|
      | EU | 100 |
      """
    )
  }

  func testRaggedTSVExceedingCellBudgetAndHTMLSpanBombFallbackWithoutOverallocating() {
    var lines = Array(repeating: "a\tb", count: 2_000)
    lines.append(Array(repeating: "x", count: 50).joined(separator: "\t"))
    let pathological = lines.joined(separator: "\n")
    XCTAssertNil(TableNormalizer.markdownTable(fromTSV: pathological))

    // Leading blank lines before a small valid TSV must trim cleanly in linear time.
    let paddedLeadingBlanks = String(repeating: "\n", count: 1_500) + "A\tB\n1\t2"
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromTSV: paddedLeadingBlanks),
      "| A | B |\n|---|---|\n| 1 | 2 |"
    )

    // HTML span bomb (200 rows x 32 cells x colspan=64 x rowspan=0) must abort
    // during expansion rather than allocating tens of millions of cells.
    let row =
      "<tr>" + String(repeating: "<td colspan=\"64\" rowspan=\"0\">x</td>", count: 32) + "</tr>"
    let spanBomb = "<table><tbody>" + String(repeating: row, count: 200) + "</tbody></table>"
    XCTAssertNil(TableNormalizer.markdownTable(fromHTML: spanBomb))
  }

  func testHTMLManyAmpersandsWithoutSemicolonAndFullNamedEntities() throws {
    let amps = String(repeating: "&", count: 4_000)
    let html = """
      <table>
        <tr><th>Entities</th><th>Raw</th></tr>
        <tr><td>&copy; &eacute;</td><td>\(amps)</td></tr>
      </table>
      """
    let markdown = try XCTUnwrap(TableNormalizer.markdownTable(fromHTML: html))
    XCTAssertTrue(markdown.contains("© é"))
    XCTAssertTrue(markdown.contains(amps))
  }

  // MARK: - TSV -> GFM Markdown

  func testTSVThreeColumnPlainAndQuotedMultilineCells() {
    let plain = "Name\tRole\tScore\nAda\tEngineer\t99\nGrace\tAdmiral\t100"
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromTSV: plain),
      """
      | Name | Role | Score |
      |---|---|---|
      | Ada | Engineer | 99 |
      | Grace | Admiral | 100 |
      """
    )

    let quoted = "Col A\tCol B\tCol C\n\"linia 1\nlinia 2\"\tA | B\t\"cytat \"\"ok\"\"\"\nX\tY"
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromTSV: quoted),
      """
      | Col A | Col B | Col C |
      |---|---|---|
      | linia 1<br>linia 2 | A \\| B | cytat "ok" |
      | X | Y |  |
      """
    )

    let blankLinesInQuotedCell = "Name\tValue\nA\t\"first\n\nthird\"\nB\t\"\nlead\"\nC\t\"trail\n\""
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromTSV: blankLinesInQuotedCell),
      """
      | Name | Value |
      |---|---|
      | A | first<br><br>third |
      | B | <br>lead |
      | C | trail<br> |
      """
    )
  }

  func testTSVRespectsASCIISafeOption() {
    let tsv = "Action\tKey\nCopy\t\u{2318}C"
    XCTAssertEqual(
      TableNormalizer.markdownTable(fromTSV: tsv, asciiSafe: true),
      """
      | Action | Key |
      |---|---|
      | Copy | CmdC |
      """
    )
  }

  func testTSVRejectsCodeFencesIndentedCodeMakefileAndExistingTables() {
    // Tab-indented Swift / Go / generic code lines
    XCTAssertNil(TableNormalizer.markdownTable(fromTSV: "\tlet a = 1\n\tlet b = 2\n\tlet c = 3"))
    XCTAssertNil(
      TableNormalizer.markdownTable(fromTSV: "\t\treturn true\n\t\treturn false"))
    XCTAssertNil(
      TableNormalizer.markdownTable(
        fromTSV: "func main() {\n\tfmt.Println(\"hi\")\n\treturn\n}"))
    XCTAssertNil(
      TableNormalizer.markdownTable(fromTSV: "\tName\tstring\n\tAge\tint"))

    // Makefile recipe
    XCTAssertNil(
      TableNormalizer.markdownTable(fromTSV: "build:\n\tswift build\n\tswift test"))
    XCTAssertNil(
      TableNormalizer.markdownTable(fromTSV: "build:\tdeps\n\tswift build\n\tswift test"))

    // Fenced code block
    XCTAssertNil(
      TableNormalizer.markdownTable(fromTSV: "```tsv\nA\tB\n1\t2\n```"))

    // Existing Markdown and box-drawing tables
    XCTAssertNil(
      TableNormalizer.markdownTable(
        fromTSV: "| A | B |\n|---|---|\n| A \\| B | 1 |\t"))
    XCTAssertNil(
      TableNormalizer.markdownTable(
        fromTSV: "\u{2502} A \u{2502} B \u{2502}\t\n\u{2502} 1 \u{2502} 2 \u{2502}\t"))

    // Single row and ragged non-tabular text
    XCTAssertNil(TableNormalizer.markdownTable(fromTSV: "Only\tOne\tRow"))
    XCTAssertNil(TableNormalizer.markdownTable(fromTSV: "a\tb\n1\t2\t3\n4\t5\t6\t7"))
  }

  // MARK: - MarkdownTextView Integration (NSPasteboard.withUniqueName)

  @MainActor
  func testPasteboardHTMLTableInsertsMarkdownAndUndoRestoresRawText() {
    let surface = MarkdownEditorSurface(text: "Intro\n", fontSize: 14)
    surface.textView.setSelectedRange(NSRange(location: 6, length: 0))
    surface.textView.tableTidyOnPaste = true

    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()

    let html = """
      <html><body><!--StartFragment-->
      <table>
        <thead><tr><th>Term</th><th>Notes</th><th>Value</th></tr></thead>
        <tbody><tr><td>X</td><td>L1<br>L2</td><td>A | B</td></tr></tbody>
      </table>
      <!--EndFragment--></body></html>
      """
    let rawPlain = "Term\tNotes\tValue\nX\tL1\nL2\tA | B"
    let item = NSPasteboardItem()
    item.setString(html, forType: .html)
    item.setString(rawPlain, forType: .string)
    XCTAssertTrue(pasteboard.writeObjects([item]))

    XCTAssertTrue(surface.textView.pasteTableIfNeeded(from: pasteboard))
    let expected = "Intro\n| Term | Notes | Value |\n|---|---|---|\n| X | L1<br>L2 | A \\| B |"
    XCTAssertEqual(surface.textStorage.string, expected)

    surface.textView.undoManager?.undo()
    XCTAssertEqual(surface.textStorage.string, "Intro\n" + rawPlain)

    surface.textView.undoManager?.redo()
    XCTAssertEqual(surface.textStorage.string, expected)
  }

  @MainActor
  func testPasteboardHTMLOnlyTableCanUndoBackToPreviousDocument() {
    let surface = MarkdownEditorSurface(text: "Before\n", fontSize: 14)
    surface.textView.setSelectedRange(NSRange(location: 7, length: 0))

    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setString(
      "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>",
      forType: .html
    )

    XCTAssertTrue(surface.textView.pasteTableIfNeeded(from: pasteboard))
    XCTAssertEqual(surface.textStorage.string, "Before\n| A | B |\n|---|---|\n| 1 | 2 |")

    surface.textView.undoManager?.undo()
    XCTAssertEqual(surface.textStorage.string, "Before\n")
  }

  @MainActor
  func testPasteboardTSVConvertsFromTabularTextPublicUTIAndPlainString() {
    let tsv = "Col 1\tCol 2\tCol 3\n\"line 1\nline 2\"\tA | B\t3"
    let expected = "| Col 1 | Col 2 | Col 3 |\n|---|---|---|\n| line 1<br>line 2 | A \\| B | 3 |"
    let types: [NSPasteboard.PasteboardType] = [
      .tabularText,
      NSPasteboard.PasteboardType("public.tab-separated-values-text"),
      .string,
    ]

    for type in types {
      let surface = MarkdownEditorSurface(text: "", fontSize: 14)
      let pasteboard = NSPasteboard.withUniqueName()
      defer { pasteboard.releaseGlobally() }
      pasteboard.clearContents()
      pasteboard.setString(tsv, forType: type)

      XCTAssertTrue(surface.textView.pasteTableIfNeeded(from: pasteboard), "Failed for \(type)")
      XCTAssertEqual(surface.textStorage.string, expected, "Mismatch for \(type)")
    }
  }

  @MainActor
  func testPasteboardPreservesExistingMarkdownTableWithEscapedPipeEvenWhenHTMLPresent() {
    let markdown = """
      | Item | Expr |
      |---|---|
      | Rule | A \\| B |
      """
    let surface = MarkdownEditorSurface(text: "", fontSize: 14)

    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(markdown, forType: .string)
    item.setString(
      "<table><tr><th>Different</th><th>HTML</th></tr><tr><td>1</td><td>2</td></tr></table>",
      forType: .html
    )
    XCTAssertTrue(pasteboard.writeObjects([item]))

    // Returning false lets super.paste insert the exact Markdown table verbatim.
    XCTAssertFalse(surface.textView.pasteTableIfNeeded(from: pasteboard))
    XCTAssertEqual(surface.textStorage.string, "")
  }

  @MainActor
  func testPasteboardHTMLAndTSVAreBlockedInsideFencedCodeBlockAndWhenToggleIsOff() {
    let fencedDoc = "```text\n\n```"
    let caretInsideFence = NSRange(location: 8, length: 0)

    let htmlPasteboard = NSPasteboard.withUniqueName()
    defer { htmlPasteboard.releaseGlobally() }
    htmlPasteboard.clearContents()
    htmlPasteboard.setString(
      "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>",
      forType: .html
    )

    let tsvPasteboard = NSPasteboard.withUniqueName()
    defer { tsvPasteboard.releaseGlobally() }
    tsvPasteboard.clearContents()
    tsvPasteboard.setString("A\tB\n1\t2", forType: .string)

    let fencedSurface = MarkdownEditorSurface(text: fencedDoc, fontSize: 14)
    fencedSurface.textView.setSelectedRange(caretInsideFence)
    XCTAssertFalse(fencedSurface.textView.pasteTableIfNeeded(from: htmlPasteboard))
    XCTAssertFalse(fencedSurface.textView.pasteTableIfNeeded(from: tsvPasteboard))
    XCTAssertEqual(fencedSurface.textStorage.string, fencedDoc)

    let disabledSurface = MarkdownEditorSurface(text: "", fontSize: 14)
    disabledSurface.textView.tableTidyOnPaste = false
    XCTAssertFalse(disabledSurface.textView.pasteTableIfNeeded(from: htmlPasteboard))
    XCTAssertFalse(disabledSurface.textView.pasteTableIfNeeded(from: tsvPasteboard))
    XCTAssertEqual(disabledSurface.textStorage.string, "")
  }

  @MainActor
  func testPasteboardDeclinesConversionOnPartialLinesAndSkipsDocumentProbeForPlainText() {
    let htmlPasteboard = NSPasteboard.withUniqueName()
    defer { htmlPasteboard.releaseGlobally() }
    htmlPasteboard.clearContents()
    htmlPasteboard.setString(
      "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>",
      forType: .html
    )

    let tsvPasteboard = NSPasteboard.withUniqueName()
    defer { tsvPasteboard.releaseGlobally() }
    tsvPasteboard.clearContents()
    tsvPasteboard.setString("A\tB\n1\t2", forType: .string)

    // Caret at end of non-empty line ("Notes|") -> partial first line, must decline.
    let trailingTextSurface = MarkdownEditorSurface(text: "Notes", fontSize: 14)
    trailingTextSurface.textView.setSelectedRange(NSRange(location: 5, length: 0))
    XCTAssertFalse(trailingTextSurface.textView.pasteTableIfNeeded(from: htmlPasteboard))
    XCTAssertFalse(trailingTextSurface.textView.pasteTableIfNeeded(from: tsvPasteboard))
    XCTAssertEqual(trailingTextSurface.textStorage.string, "Notes")

    // Caret before existing text on the same line ("Before\n|After") -> partial last line, must decline.
    let beforeTextSurface = MarkdownEditorSurface(text: "Before\nAfter", fontSize: 14)
    beforeTextSurface.textView.setSelectedRange(NSRange(location: 7, length: 0))
    XCTAssertFalse(beforeTextSurface.textView.pasteTableIfNeeded(from: htmlPasteboard))
    XCTAssertFalse(beforeTextSurface.textView.pasteTableIfNeeded(from: tsvPasteboard))
    XCTAssertEqual(beforeTextSurface.textStorage.string, "Before\nAfter")

    // Ordinary plain-text paste must exit via the cheap candidate guard without
    // parsing the document for protected Markdown context.
    let plainPasteboard = NSPasteboard.withUniqueName()
    defer { plainPasteboard.releaseGlobally() }
    plainPasteboard.clearContents()
    plainPasteboard.setString("Just a regular sentence copied from email.", forType: .string)

    let largeSurface = MarkdownEditorSurface(text: "# Title\n\nBody paragraph.\n", fontSize: 14)
    largeSurface.textView.setSelectedRange(NSRange(location: 25, length: 0))
    var contextProbeCount = 0
    largeSurface.textView.pasteContextProbeObserver = { contextProbeCount += 1 }
    XCTAssertFalse(largeSurface.textView.pasteTableIfNeeded(from: plainPasteboard))
    XCTAssertEqual(contextProbeCount, 0)
  }
}
