import Markdown
import XCTest

@testable import Pensieve

final class HTMLEmitterTests: XCTestCase {
  func testTableDelimiterCountUsesSourceBeforeSmartPunctuation() {
    let source = "| A | B | C |\n| --- | --- |\n| 1 | 2 | 3 |"
    let output = MarkdownRenderer().render(source).body
    XCTAssertFalse(output.contains("<table"))
    XCTAssertTrue(output.contains("A | B | C"))
    let valid = source.replacingOccurrences(of: "| --- | --- |", with: "| --- | --- | --- |")
    XCTAssertTrue(MarkdownRenderer().render(valid).body.contains("<table"))
  }

  @MainActor
  func testInlineCodeInTablesPreservesRepeatedSpaces() {
    let output = MarkdownRenderer().render("| A | B |\n|---|---|\n| `a  b` | x |").body
    XCTAssertTrue(output.contains("<code>a  b</code>"))
    let css = PreviewWebView.appearanceCSS(fontSize: 16)
    let rule = css.components(separatedBy: ".markdown-body code,\n.markdown-body tt {").last?
      .components(separatedBy: "}").first
    XCTAssertTrue(rule?.contains("white-space: pre-wrap !important") == true)
  }

  private func render(_ markdown: String) -> String {
    let document = Document(parsing: markdown)
    var emitter = HTMLEmitter(source: markdown)
    return emitter.visit(document)
  }

  func testHeadings() {
    for level in 1...6 {
      let prefix = String(repeating: "#", count: level)
      let html = render("\(prefix) Title")
      XCTAssertTrue(html.contains("<h\(level)"), "missing <h\(level): \(html)")
      XCTAssertTrue(html.contains(">Title</h\(level)>"), "wrong text: \(html)")
    }
  }

  func testBoldItalicStrikethrough() {
    let html = render("**bold** *italic* ~~gone~~")
    XCTAssertTrue(html.contains("<strong>bold</strong>"), html)
    XCTAssertTrue(html.contains("<em>italic</em>"), html)
    XCTAssertTrue(html.contains("<del>gone</del>"), html)
  }

  func testInlineCode() {
    let html = render("call `foo()` now")
    XCTAssertTrue(html.contains("<code>foo()</code>"), html)
  }

  func testFencedCodeBlockWithLanguage() {
    let html = render("```json\n{\"a\":1}\n```")
    XCTAssertTrue(html.contains("<code class=\"language-json\">"), html)
    XCTAssertTrue(html.contains("{&quot;a&quot;:1}") || html.contains("{\"a\":1}"), html)
    XCTAssertTrue(html.contains("</code></pre>"), html)
  }

  func testMermaidFencedCodeBlockEmitsDiagramContainer() {
    let html = render("```mermaid\ngraph TD\n  A-->B\n```")
    XCTAssertTrue(html.contains("<div class=\"mermaid\""), html)
    XCTAssertTrue(html.contains("data-vc-mermaid=\"true\""), html)
    XCTAssertTrue(html.contains("graph TD"), html)
    XCTAssertTrue(html.contains("A--&gt;B"), html)
    XCTAssertFalse(html.contains("language-mermaid"), html)
  }

  func testInlineMathEmitsMathNodeWithoutChangingSourceText() {
    let html = render("Energy is $E = mc^2$ today.")
    XCTAssertTrue(html.contains("class=\"vc-math vc-math-inline\""), html)
    XCTAssertTrue(html.contains("data-vc-math=\"inline\""), html)
    XCTAssertTrue(html.contains("data-vc-tex=\"E = mc^2\""), html)
    XCTAssertTrue(html.contains(">E = mc^2</span>"), html)
    XCTAssertTrue(html.contains("Energy is "), html)
  }

  func testDisplayMathParagraphEmitsBlockMathNode() {
    let html = render("$$\n\\int_0^1 x^2 dx\n$$")
    XCTAssertTrue(html.contains("class=\"vc-math vc-math-display\""), html)
    XCTAssertTrue(html.contains("data-vc-math=\"display\""), html)
    XCTAssertTrue(html.contains("data-vc-tex=\"\\int_0^1 x^2 dx\""), html)
    XCTAssertTrue(html.contains(">\\int_0^1 x^2 dx</div>"), html)
  }

  func testMathEscapesHtmlAndLeavesEscapedDelimiterAlone() {
    let html = render("Safe $a < b & c$ and cost \\$5")
    XCTAssertTrue(html.contains("data-vc-tex=\"a &lt; b &amp; c\""), html)
    XCTAssertTrue(html.contains(">a &lt; b &amp; c</span>"), html)
    XCTAssertTrue(html.contains("cost $5"), html)
  }

  func testMathAndWikilinksCanCoexistInPlainText() {
    let html = render("See [[Draft]] and $x+y$.")
    XCTAssertTrue(html.contains("class=\"wikilink\""), html)
    XCTAssertTrue(html.contains("data-vc-tex=\"x+y\""), html)
  }

  func testFencedCodeBlockNoLanguage() {
    let html = render("```\nplain\n```")
    XCTAssertTrue(html.contains("<pre"), html)
    XCTAssertTrue(html.contains("<code>plain"), html)
    XCTAssertFalse(html.contains("class=\"language-"), html)
  }

  func testUnorderedList() {
    let html = render("- a\n- b\n- c")
    XCTAssertTrue(html.contains("<ul"), html)
    XCTAssertEqual(html.components(separatedBy: "<li>").count - 1, 3, html)
  }

  func testOrderedList() {
    let html = render("1. one\n2. two")
    XCTAssertTrue(html.contains("<ol"), html)
    XCTAssertTrue(html.contains("<li>"), html)
  }

  func testTaskListEmitsCheckboxClassesAndState() {
    let html = render("- [ ] todo\n- [x] done")
    XCTAssertTrue(html.contains("<li class=\"task-list-item\">"), html)
    XCTAssertTrue(
      html.contains(
        "class=\"task-list-item-checkbox\" aria-label=\"todo\" data-vc-task=\"0\" />"), html)
    XCTAssertTrue(
      html.contains(
        "class=\"task-list-item-checkbox\" aria-label=\"done\" data-vc-task=\"1\" checked />"),
      html)
  }

  /// The checkbox is a sibling of its text, not labelled by it, so the name has
  /// to be on the control. It is the item's own words on one line, as the page
  /// shows them (cmark's typographic quotes included), escaped and without raw
  /// HTML tags, and a task with no words of its own still gets a name.
  func testTaskCheckboxesCarryAnEscapedAccessibleName() {
    let html = render(
      "- [ ] ship \"v2\" & <b>tag</b>\n  second *line*\n  - [x] nested\n"
        + "- [~] wip\n- [ ] ![](a.png)\n- [ ] run `make <all>`\n")
    XCTAssertTrue(
      html.contains("aria-label=\"ship “v2” &amp; tag second line\" data-vc-task=\"0\""),
      html)
    XCTAssertTrue(html.contains("aria-label=\"nested\" data-vc-task=\"1\" checked"), html)
    XCTAssertTrue(
      html.contains("aria-label=\"wip\" data-vc-task=\"2\" data-vc-task-state=\"in-progress\""),
      html)
    XCTAssertTrue(html.contains("aria-label=\"Task\" data-vc-task=\"3\""), html)
    XCTAssertTrue(
      html.contains("aria-label=\"run make &lt;all&gt;\" data-vc-task=\"4\""), html)
  }

  func testInProgressTaskEmitsThirdStateWithoutTheLiteralMarker() {
    let html = render("- [~] wip")
    XCTAssertTrue(html.contains("<li class=\"task-list-item\">"), html)
    XCTAssertTrue(
      html.contains(
        "class=\"task-list-item-checkbox\" aria-label=\"wip\" data-vc-task=\"0\" data-vc-task-state=\"in-progress\" aria-checked=\"mixed\" />"
      ), html)
    XCTAssertFalse(html.contains("[~]"), html)
    XCTAssertTrue(html.contains(">wip</p>"), html)
    // The third state is never `checked` — that would make it read as done.
    XCTAssertFalse(html.contains("checked />"), html)
  }

  /// THE REFERENCE the editor panes have to agree with. GFM puts task markers on
  /// list items, not on bullets: `visitListItem` runs for ordered items too, so a
  /// numbered task is a real checkbox in the preview — in every state and with
  /// either ordered delimiter.
  func testNumberedListItemsAreTasksToo() {
    for markdown in ["1. [x] done", "1. [ ] todo", "1) [x] done"] {
      let html = render(markdown)
      XCTAssertTrue(html.contains("task-list-item"), "\(markdown) → \(html)")
    }
    let inProgress = render("1. [~] wip")
    XCTAssertTrue(inProgress.contains("data-vc-task-state=\"in-progress\""), inProgress)
    XCTAssertFalse(inProgress.contains("[~]"), inProgress)
  }

  func testInProgressTaskKeepsInlineChildrenAndNestedBlocks() {
    let html = render("- [~] **bold** tail\n  - [~] inner")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 2, html)
    XCTAssertTrue(html.contains("<strong>bold</strong> tail"), html)
    XCTAssertTrue(html.contains(">inner</p>"), html)
    XCTAssertFalse(html.contains("[~]"), html)
  }

  func testEmptyInProgressTaskEmitsBareItemLikeAnEmptyUncheckedTask() {
    let html = render("- [~]")
    XCTAssertTrue(html.contains("data-vc-task-state=\"in-progress\""), html)
    XCTAssertFalse(html.contains("[~]"), html)
    XCTAssertFalse(html.contains("<p"), html)
  }

  /// `[~]` is a checkbox only where GFM would accept one: opening the item and
  /// followed by whitespace. Everything else stays prose.
  func testTildeMarkerOutsideTaskPositionStaysLiteralText() {
    for markdown in ["- [~]wip", "- wip [~] tail", "[~] loose paragraph"] {
      let html = render(markdown)
      XCTAssertFalse(html.contains("task-list-item"), "\(markdown) → \(html)")
      XCTAssertTrue(html.contains("[~]"), "\(markdown) → \(html)")
    }
  }

  /// GFM keeps an escaped `\[x]` as prose; the third state must obey the same
  /// escape. cmark resolves `\[` before it builds the Text node, so the AST alone
  /// cannot tell `\[~] wip` from `[~] wip` — the emitter has to consult the
  /// source. An author who escaped the marker asked for literal text.
  func testEscapedMarkerStaysProseInsteadOfBecomingATask() {
    let html = render("- \\[~] wip")
    XCTAssertFalse(html.contains("task-list-item"), html)
    XCTAssertFalse(html.contains("data-vc-task-state"), html)
    XCTAssertTrue(html.contains("[~] wip"), html)
  }

  /// The escape must not disarm the marker for the whole document: the unescaped
  /// sibling in the same list still promotes, and the escaped one is untouched.
  func testEscapedAndRealMarkersCoexistInOneList() {
    let html = render("- \\[~] literal\n- [~] real\n")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 1, html)
    XCTAssertTrue(html.contains("[~] literal"), html)
    XCTAssertFalse(html.contains("[~] real"), html)
    XCTAssertTrue(html.contains(">real</p>"), html)
  }

  /// The source lookup is by line + column, so a marker that is not on line 1
  /// (and sits behind a longer prefix) must resolve just as exactly.
  func testEscapeDetectionHoldsForLaterLinesAndNestedItems() {
    let html = render("intro\n\n- first\n- [~] real\n  - \\[~] literal\n")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 1, html)
    XCTAssertTrue(html.contains("[~] literal"), html)
  }

  /// The source check asked the WRONG question: "is the first byte a
  /// backslash?" A backslash is not the only way to reach a `[` that the author
  /// did not type — cmark decodes character references during inline parsing, so
  /// `&#91;~] wip` arrives in the AST as a pristine `[~] wip` whose first source
  /// byte is `&`. That is not a backslash, so the old test said "not escaped"
  /// and promoted a task GFM would never promote. Ask the positive question
  /// instead: the marker counts only when the source really begins with `[`.
  func testEntityEncodedMarkerStaysProseInsteadOfBecomingATask() {
    let html = render("- &#91;~] wip")
    XCTAssertFalse(html.contains("task-list-item"), html)
    XCTAssertFalse(html.contains("data-vc-task-state"), html)
    XCTAssertTrue(html.contains("[~] wip"), html)
  }

  /// THE CONTROL LEG for the positive test. Turning "not a backslash" into "is a
  /// `[`" must not disarm the plainly written marker beside it.
  func testAPlainlyWrittenMarkerStillPromotesBesideAnEncodedOne() {
    let html = render("- &#91;~] encoded\n- [~] real\n")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 1, html)
    XCTAssertTrue(html.contains("[~] encoded"), html)
    XCTAssertFalse(html.contains("[~] real"), html)
    XCTAssertTrue(html.contains(">real</p>"), html)
  }

  /// The opening byte was only ONE THIRD of the marker. Checking `[` alone left
  /// the other two characters free to be spelled any way at all: `- [&#126;] wip`
  /// and `- [~&#93; wip` both open with a literal `[`, and cmark decodes the
  /// reference so a leading `Text` reading `[~] wip` reaches the emitter — the
  /// check said yes and prose was promoted to an in-progress checkbox GFM would
  /// never recognize. The source has to carry all three bytes, not the first one.
  func testMarkerWithAnEncodedInteriorCharacterStaysProse() {
    for markdown in ["- [&#126;] wip", "- [~&#93; wip"] {
      let html = render(markdown)
      XCTAssertFalse(html.contains("task-list-item"), "\(markdown) → \(html)")
      XCTAssertFalse(html.contains("data-vc-task-state"), "\(markdown) → \(html)")
      XCTAssertTrue(html.contains("[~] wip"), "\(markdown) → \(html)")
    }
  }

  /// CONTROL LEG. `- [~&#93;] wip` decodes to `[~]] wip`, which the trailing-byte
  /// rule ALREADY kept as prose (the character after the marker is `]`, not
  /// whitespace) — so it is green before this cut and has to stay green after it.
  /// It is here because that rule stops being the thing protecting it the moment
  /// the marker check changes shape.
  func testEncodedClosingBracketBesideARealOneStaysProse() {
    let html = render("- [~&#93;] wip")
    XCTAssertFalse(html.contains("task-list-item"), html)
    XCTAssertFalse(html.contains("data-vc-task-state"), html)
    XCTAssertTrue(html.contains("[~]] wip"), html)
  }

  /// CONTROL LEG. Demanding all three bytes must not disarm the marker anyone
  /// actually writes — the plain one still promotes, beside an encoded sibling in
  /// the same list.
  func testPlainMarkerStillPromotesBesideAnEncodedInterior() {
    let html = render("- [&#126;] encoded\n- [~] real\n")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 1, html)
    XCTAssertTrue(html.contains("[~] encoded"), html)
    XCTAssertFalse(html.contains("[~] real"), html)
    XCTAssertTrue(html.contains(">real</p>"), html)
  }

  /// CONTROL LEG. The earlier finding's case — an encoded OPENING bracket — is
  /// still prose. Widening the check from one byte to three must keep what the
  /// one-byte check already caught.
  func testEncodedOpeningBracketIsStillProseUnderTheWiderCheck() {
    let html = render("- &#91;~] wip")
    XCTAssertFalse(html.contains("task-list-item"), html)
    XCTAssertFalse(html.contains("data-vc-task-state"), html)
    XCTAssertTrue(html.contains("[~] wip"), html)
  }

  /// The source index counted a line start only at `\n`, but cmark treats a
  /// LONE CR as a line ending too and advances its line numbers accordingly. In
  /// a CR-only document the index therefore ran one line short at every marker:
  /// `byte(at:)` resolved past the end and answered nil, the check fell back to
  /// "allow", and an escaped marker was promoted. Nothing normalizes lone CR on
  /// the render path, so a document saved by a classic-Mac-era tool (or pasted
  /// out of one) hit this directly.
  func testEscapedMarkerStaysProseInACROnlyDocument() {
    let html = render("intro\r\r- first\r- \\[~] literal\r")
    XCTAssertFalse(html.contains("task-list-item"), html)
    XCTAssertFalse(html.contains("data-vc-task-state"), html)
    XCTAssertTrue(html.contains("[~] literal"), html)
  }

  /// CONTROL LEG (a): the same CR-only document must still promote a marker the
  /// author DID write, or "treat CR as a line ending" would have degenerated
  /// into "never promote anything in a CR document".
  func testRealMarkerStillPromotesInACROnlyDocument() {
    let html = render("intro\r\r- first\r- [~] real\r")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 1, html)
    XCTAssertTrue(html.contains(">real</p>"), html)
    XCTAssertFalse(html.contains("[~] real"), html)
  }

  /// CONTROL LEG (b): CRLF must not gain a second line start from its CR half —
  /// that would push every later offset one byte early and break the documents
  /// that already worked.
  func testEscapeDetectionSurvivesCRLFLineEndings() {
    let html = render("intro\r\n\r\n- first\r\n- [~] real\r\n  - \\[~] literal\r\n")
    XCTAssertEqual(html.components(separatedBy: "data-vc-task-state").count - 1, 1, html)
    XCTAssertTrue(html.contains("[~] literal"), html)
    XCTAssertTrue(html.contains(">real</p>"), html)
  }

  /// GFM's own escaped checkbox is unaffected — the byte-parity guard for the
  /// two states cmark already owns.
  func testEscapedGFMCheckboxStillRendersAsProse() {
    let html = render("- \\[x] done\n- \\[ ] todo\n")
    XCTAssertFalse(html.contains("task-list-item"), html)
    XCTAssertTrue(html.contains("[x] done"), html)
    XCTAssertTrue(html.contains("[ ] todo"), html)
  }

  /// A single `~` is also a GFM strikethrough delimiter; promoting the marker
  /// must not swallow a later `~pair~` on the same line.
  func testInProgressTaskLeavesStrikethroughOnTheSameLineIntact() {
    let html = render("- [~] wip ~gone~ tail")
    XCTAssertTrue(html.contains("data-vc-task-state=\"in-progress\""), html)
    XCTAssertTrue(html.contains("wip <del>gone</del> tail"), html)
  }

  /// Guards the `default` theme's GitHub contract: the two states GFM already
  /// knows emit exactly the same bytes as before the third state existed.
  func testExistingCheckboxStatesEmitNoThirdStateAttributes() {
    let html = render("- [ ] todo\n- [x] done\n- [X] shouted")
    XCTAssertFalse(html.contains("data-vc-task-state"), html)
    XCTAssertFalse(html.contains("aria-checked"), html)
    let unchecked = "class=\"task-list-item-checkbox\" aria-label=\"todo\" data-vc-task=\"0\" />"
    XCTAssertEqual(html.components(separatedBy: unchecked).count - 1, 1, html)
    XCTAssertEqual(html.components(separatedBy: "\" checked />").count - 1, 2, html)
    XCTAssertEqual(html.components(separatedBy: "<input ").count - 1, 3, html)
  }

  func testBlockquote() {
    let html = render("> quoted")
    XCTAssertTrue(html.contains("<blockquote"), html)
    XCTAssertTrue(html.contains("quoted"), html)
  }

  func testLink() {
    let html = render("[Vetcoders](https://vetcoders.io)")
    XCTAssertTrue(html.contains("<a href=\"https://vetcoders.io\">Vetcoders</a>"), html)
  }

  func testHtmlEscapingInText() {
    let html = render("a < b & c > d")
    XCTAssertTrue(html.contains("a &lt; b &amp; c &gt; d"), html)
  }

  func testHardLineBreak() {
    let html = render("line one  \nline two")
    XCTAssertTrue(html.contains("<br />"), html)
  }

  func testParagraphAnchorsCount() {
    let markdown = "# A\n\nBody\n\n## B\n\n- l1\n- l2"
    let document = Document(parsing: markdown)
    var emitter = HTMLEmitter(source: markdown)
    _ = emitter.visit(document)
    // 4 top-level blocks: h1, p, h2, ul
    XCTAssertGreaterThanOrEqual(
      emitter.nextBlockIndex, 4,
      "expected ≥4 anchors, got \(emitter.nextBlockIndex)")
    XCTAssertTrue(emitter.visit(document).contains("data-vc-block=\""))
  }

  // MARK: - Table spans, empty cells, and alignments

  func testTableColspanEmitsColspanAttributeAndSkipsAbsorbedCells() {
    let bodySpan = """
      | one | two |
      | --- | --- |
      | hello ||
      """
    let html = render(bodySpan)
    XCTAssertTrue(html.contains("<td colspan=\"2\">hello</td>"), html)
    XCTAssertEqual(html.components(separatedBy: "<td").count - 1, 1, html)

    let headerSpan = """
      | A || C |
      | --- | --- | --- |
      | 1 | 2 | 3 |
      """
    let headerHTML = render(headerSpan)
    XCTAssertTrue(headerHTML.contains("<th colspan=\"2\">A</th><th>C</th>"), headerHTML)
    XCTAssertEqual(headerHTML.components(separatedBy: "</th>").count - 1, 2, headerHTML)
  }

  func testTableRowspanEmitsRowspanAttributeAndSkipsAbsorbedCells() {
    let markdown = """
      | one | two |
      | --- | --- |
      | big | small |
      | ^ | tail |
      """
    let html = render(markdown)
    XCTAssertTrue(html.contains("<tr><td rowspan=\"2\">big</td><td>small</td></tr>"), html)
    XCTAssertTrue(html.contains("<tr><td>tail</td></tr>"), html)
    XCTAssertEqual(html.components(separatedBy: "<td").count - 1, 3, html)
  }

  func testTableCombinedColspanRowspanPreservesLogicalColumnAlignment() {
    let markdown = """
      | A | B | C |
      | :--- | :---: | ---: |
      | big || right |
      | ^ || right2 |
      """
    let html = render(markdown)
    XCTAssertTrue(
      html.contains("<td colspan=\"2\" rowspan=\"2\" style=\"text-align:left\">big</td>"), html)
    XCTAssertTrue(html.contains("<td style=\"text-align:right\">right</td>"), html)
    XCTAssertTrue(html.contains("<td style=\"text-align:right\">right2</td>"), html)
    XCTAssertEqual(html.components(separatedBy: "<td").count - 1, 3, html)
  }

  func testTableExplicitEmptyCellsRemainDistinctFromSpans() {
    let markdown = """
      | A | B | C |
      | --- | --- | --- |
      | | | |
      """
    let html = render(markdown)
    XCTAssertTrue(html.contains("<tr><td></td><td></td><td></td></tr>"), html)
    XCTAssertFalse(html.contains("colspan="), html)
    XCTAssertFalse(html.contains("rowspan="), html)
  }

  func testTableAlignmentsEmitInlineStylesForLeftCenterRightAndDefault() {
    let markdown = """
      | Default | Left | Center | Right |
      | --- | :--- | :---: | ---: |
      | d | l | c | r |
      """
    let html = render(markdown)
    XCTAssertTrue(html.contains("<th>Default</th>"), html)
    XCTAssertTrue(html.contains("<th style=\"text-align:left\">Left</th>"), html)
    XCTAssertTrue(html.contains("<th style=\"text-align:center\">Center</th>"), html)
    XCTAssertTrue(html.contains("<th style=\"text-align:right\">Right</th>"), html)
    XCTAssertTrue(html.contains("<td>d</td>"), html)
    XCTAssertTrue(html.contains("<td style=\"text-align:left\">l</td>"), html)
    XCTAssertTrue(html.contains("<td style=\"text-align:center\">c</td>"), html)
    XCTAssertTrue(html.contains("<td style=\"text-align:right\">r</td>"), html)
  }

  func testHeaderOnlyAndNestedTablesWrapInTableScrollContainer() {
    let headerOnly = """
      | H1 | H2 |
      | --- | --- |
      """
    let headerOnlyHTML = render(headerOnly)
    XCTAssertTrue(headerOnlyHTML.contains("<div class=\"vc-table-scroll\""), headerOnlyHTML)
    XCTAssertTrue(
      headerOnlyHTML.contains("<thead><tr><th>H1</th><th>H2</th></tr></thead><tbody></tbody>"),
      headerOnlyHTML)

    let quoted = """
      > | A | B |
      > | --- | --- |
      > | 1 | 2 |
      """
    let quotedHTML = render(quoted)
    XCTAssertTrue(quotedHTML.contains("<blockquote"), quotedHTML)
    XCTAssertTrue(quotedHTML.contains("<div class=\"vc-table-scroll\""), quotedHTML)

    let inList = """
      - item

        | A | B |
        | --- | --- |
        | 1 | 2 |
      """
    let inListHTML = render(inList)
    XCTAssertTrue(inListHTML.contains("<ul"), inListHTML)
    XCTAssertTrue(inListHTML.contains("<div class=\"vc-table-scroll\""), inListHTML)
  }
}
