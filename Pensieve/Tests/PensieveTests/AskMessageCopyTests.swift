import AppKit
import XCTest

@testable import Pensieve

@MainActor
final class AskMessageCopyTests: XCTestCase {
  func testPlainTextStripsMarkdownSyntaxWhilePreservingContentAndUnicode() {
    let markdown = [
      "# Żółw 🐢",
      "",
      "Check **bold**, *italic*, `let x = 1`, and [Pensieve](https://example.com/docs).",
      "",
      "- first item",
      "  - nested item",
      "2. numbered step",
      "- [x] completed task",
      "- [ ] pending task",
      "",
      "> Quoted guidance",
      "",
      "> [!WARNING]",
      "> Watch the dose",
      "",
      "```swift",
      "print(\"hi\")",
      "```",
      "",
      "| Col A | Col B |",
      "| --- | --- |",
      "| 1 | 2 |",
    ].joined(separator: "\n")

    let plain = AskMessageCopy.plainText(from: markdown)
    XCTAssertFalse(plain.contains("# "))
    XCTAssertFalse(plain.contains("**"))
    XCTAssertFalse(plain.contains("```"))
    XCTAssertTrue(plain.contains("Żółw 🐢"))
    XCTAssertTrue(
      plain.contains("Check bold, italic, let x = 1, and Pensieve (https://example.com/docs)."))
    XCTAssertTrue(plain.contains("• first item"))
    XCTAssertTrue(plain.contains("  • nested item"))
    XCTAssertTrue(plain.contains("2. numbered step"))
    XCTAssertTrue(plain.contains("[x] completed task"))
    XCTAssertTrue(plain.contains("[ ] pending task"))
    XCTAssertTrue(plain.contains("Quoted guidance"))
    XCTAssertTrue(plain.contains("WARNING: Watch the dose"))
    XCTAssertTrue(plain.contains("print(\"hi\")"))
    XCTAssertTrue(plain.contains("Col A\tCol B"))
    XCTAssertTrue(plain.contains("1\t2"))
  }

  func testWholeThreadAndOversizedPlainFallbackCopyRetainsFullCanonicalText() {
    let oversizedBody =
      "# Large Report\n\n" + String(repeating: "Żółw line\n", count: 8_000) + "FINAL_SENTINEL"
    XCTAssertGreaterThan(oversizedBody.utf8.count, OversizedBubblePolicy.inlineUTF8Cap)

    let model = AskConversationModel(clock: { 0 })
    let turns = [
      AskTurn(role: .user, text: "First prompt"),
      AskTurn(role: .assistant, text: oversizedBody),
      AskTurn(role: .assistant, text: "   plain fallback tail"),
    ]
    model.observe(turns: turns)

    let renderedOversized = model.snapshot.turns[1]
    XCTAssertEqual(
      renderedOversized.disposition,
      .headPreview(headUTF8: OversizedBubblePolicy.headPreviewUTF8))
    XCTAssertEqual(renderedOversized.document.copyableSource, oversizedBody)
    XCTAssertTrue(renderedOversized.document.copyableSource.hasSuffix("FINAL_SENTINEL"))

    let all = model.allMessages()
    XCTAssertEqual(all.count, 3)
    let threadMarkdown = AskMessageCopy.source(all)
    XCTAssertTrue(threadMarkdown.contains("You:\nFirst prompt"))
    XCTAssertTrue(threadMarkdown.contains("FINAL_SENTINEL"))
    XCTAssertTrue(threadMarkdown.contains("plain fallback tail"))

    let threadPlain = AskMessageCopy.plainSource(all)
    XCTAssertTrue(threadPlain.contains("Large Report"))
    XCTAssertTrue(threadPlain.contains("FINAL_SENTINEL"))
    XCTAssertFalse(threadPlain.contains("# Large Report"))
  }

  func testNoteMarkdownAndSuggestedFilenameSanitization() {
    let messages = [
      AskSelectedMessage(id: "1", roleLabel: "You", text: "How does `AskSurface` work?"),
      AskSelectedMessage(
        id: "2", roleLabel: "Pensieve", text: "It hosts **transcript** and **composer**."),
    ]
    let note = AskMessageCopy.noteMarkdown(title: "Ask Architecture", messages: messages)
    XCTAssertTrue(note.hasPrefix("# Ask Architecture\n\n## You\n\n"))
    XCTAssertTrue(note.contains("## Pensieve\n\nIt hosts **transcript** and **composer**."))

    XCTAssertEqual(
      AskMessageCopy.suggestedNoteFilename(title: "foo/bar:baz\nqux"),
      "foo bar baz qux.md")
    XCTAssertEqual(AskMessageCopy.suggestedNoteFilename(title: "   "), "Ask Note.md")
    XCTAssertEqual(AskMessageCopy.suggestedNoteFilename(title: "Summary.md"), "Summary.md")
  }

  func testMarkdownTableFormattingRoundTripsEscapedPipes() {
    let source = "| left \\| mid | right |\n| --- | --- |\n| a | b |\n"
    let parsed = AskMarkdownParser.parse(source)
    guard case .table(let header, let rows, _) = parsed.blocks.first else {
      return XCTFail("expected table block")
    }
    let formatted = AskMessageCopy.markdownTable(header: header, rows: rows)
    XCTAssertTrue(formatted.contains("left \\| mid"))
    let reparsed = AskMarkdownParser.parse(formatted)
    guard case .table(let h2, let r2, let cols2) = reparsed.blocks.first else {
      return XCTFail("expected reparsed table")
    }
    XCTAssertEqual(cols2, 2)
    XCTAssertEqual(h2.map(\.source), ["left | mid", "right"])
    XCTAssertEqual(r2.map { $0.map(\.source) }, [["a", "b"]])
  }
}
