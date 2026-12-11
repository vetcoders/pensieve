import XCTest

@testable import Pensieve

final class MarkdownRendererTests: XCTestCase {
  func testReportParagraphImmediatelyAfterTableIsOutsideGrid() {
    let source =
      "| ID | Opis | Wynik |\n|:---|---|---:|\n| R14 | Dwa hosty | PASS |\n**Status tych testów:** opis"
    let html = MarkdownRenderer().render(source).body
    XCTAssertEqual(html.components(separatedBy: "<tr>").count - 1, 2)
    XCTAssertTrue(html.contains("</table></div>\n<p"))
    XCTAssertTrue(html.contains("<strong>Status tych testów:</strong> opis</p>"))
    XCTAssertTrue(html.contains("<td style=\"text-align:right\">PASS</td>"))
  }

  /// cmark ends a line on a lone CR. An LF inserted after one reads as a single
  /// CRLF, not as the blank line that ends the table.
  func testReportParagraphAfterTableIsOutsideGridWithLoneCarriageReturns() {
    let html = MarkdownRenderer().render("| A | B |\r|---|---|\r| 1 | 2 |\rafter\r").body
    XCTAssertEqual(html.components(separatedBy: "<tr>").count - 1, 2, html)
    XCTAssertTrue(html.contains(">after</p>"), html)
  }

  func testUnicodeLineSeparatorBeforeTableDoesNotOffsetParserRanges() {
    let source = "alpha\u{2028}beta\r\n\r\n| A | B |\r\n|---|---|\r\n| 1 | 2 |\r\nafter"
    let html = MarkdownRenderer().render(source).body
    XCTAssertTrue(html.contains("alpha\u{2028}beta"))
    XCTAssertTrue(html.contains("</table></div>\n<p"))
    XCTAssertTrue(html.contains(">after</p>"))
  }

  func testExplicitEmptyCellsAndFencedTableExampleSurvivePreview() {
    let source =
      "| ID | Opis |\n|---|---|\n| R01 | |\n| | tekst |\n\n```\n| ID | Opis |\n|---|---|\n```"
    let html = MarkdownRenderer().render(source).body
    XCTAssertTrue(html.contains("<td>R01</td><td></td>"))
    XCTAssertTrue(html.contains("<td></td><td>tekst</td>"))
    XCTAssertTrue(html.contains("<code>| ID | Opis |"))
  }

  func testLongUnbrokenTableValueAndShortStatusGetIndependentWrapping() {
    let value = String(repeating: "A", count: 160)
    let html = MarkdownRenderer().render(
      "| ID | Opis | Stan |\n|---|---|---|\n| W5 | \(value) | END-5 |"
    ).body
    XCTAssertTrue(html.contains("<td>W5</td>"))
    XCTAssertTrue(html.contains("<td class=\"vc-long-token\">\(value)</td>"))
    XCTAssertTrue(html.contains("<td class=\"vc-short-label\">END-5</td>"))
  }

  // MARK: - strippingLeadingFrontmatter

  func testStripsLeadingFrontmatter() {
    let input = "---\nname: doc\nmode: x\n---\n\n# Title\n\nBody."
    let out = MarkdownRenderer.strippingLeadingFrontmatter(input)
    XCTAssertFalse(out.contains("name: doc"))
    XCTAssertFalse(out.contains("mode: x"))
    XCTAssertTrue(out.hasPrefix("# Title"))
    XCTAssertTrue(out.contains("Body."))
  }

  /// A `---` block in the MIDDLE of the document is a real thematic break /
  /// setext heading, not frontmatter — must be left exactly as-is.
  func testLeavesMidDocumentDelimiterUntouched() {
    let input = "# Heading\n\nText.\n\n---\nname: x\nmode: y\n---\n\n# Next"
    XCTAssertEqual(MarkdownRenderer.strippingLeadingFrontmatter(input), input)
  }

  func testNoFrontmatterUnchanged() {
    let input = "# Title\n\nJust prose, no fences."
    XCTAssertEqual(MarkdownRenderer.strippingLeadingFrontmatter(input), input)
  }

  func testYamlDocEndCloseSupported() {
    let input = "---\nname: x\n...\n# Title"
    XCTAssertEqual(MarkdownRenderer.strippingLeadingFrontmatter(input), "# Title")
  }

  /// An opening `---` with no matching close is a horizontal rule, not
  /// frontmatter — do not swallow the document.
  func testOpenFenceWithoutCloseIsNotFrontmatter() {
    let input = "---\njust an hr then text\nmore text"
    XCTAssertEqual(MarkdownRenderer.strippingLeadingFrontmatter(input), input)
  }

  func testToleratesLeadingBOM() {
    let input = "\u{FEFF}---\nname: x\n---\n# Title"
    XCTAssertEqual(MarkdownRenderer.strippingLeadingFrontmatter(input), "# Title")
  }

  func testWholeDocumentFrontmatterRendersEmpty() {
    let input = "---\nname: x\nmode: y\n---\n"
    XCTAssertEqual(MarkdownRenderer.strippingLeadingFrontmatter(input), "")
  }

  // MARK: - render() integration (the daily SKILL.md case)

  func testRenderHidesFrontmatterFromBody() {
    let skill = "---\nname: my-skill\ndescription: does things\n---\n\n# My Skill\n\nContent."
    let output = MarkdownRenderer().render(skill)
    XCTAssertFalse(output.body.contains("my-skill"))
    XCTAssertFalse(output.body.contains("description"))
    XCTAssertTrue(output.body.contains("My Skill"))
  }
}
