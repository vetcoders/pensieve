import AppKit
import XCTest

@testable import Pensieve

final class DocumentFindOptionsTests: XCTestCase {
  private func hits(_ text: String, _ query: String, _ options: DocumentFindOptions) -> [String] {
    let source = text as NSString
    return options.literalMatches(in: source, query: query).map { source.substring(with: $0) }
  }

  func testCaseAndWholeWordOptionsAreIndependent() {
    let text = "cat Cat CAT scatter cat_ cat2 (cat)"
    XCTAssertEqual(hits(text, "cat", .init()).count, 7)
    XCTAssertEqual(hits(text, "cat", .init(matchCase: true)).count, 5)
    XCTAssertEqual(hits(text, "cat", .init(wholeWords: true)), ["cat", "Cat", "CAT", "cat"])
    XCTAssertEqual(hits(text, "cat", .init(matchCase: true, wholeWords: true)), ["cat", "cat"])
  }

  func testLiteralQueriesNeverBecomeRegexOrLoseAccents() {
    XCTAssertEqual(hits("a.b axb A.B", "a.b", .init()), ["a.b", "A.B"])
    XCTAssertEqual(hits("e é E É", "e", .init()), ["e", "E"])
    XCTAssertEqual(hits("e é E É", "é", .init(matchCase: true)), ["é"])
    XCTAssertTrue(hits("anything", "", .init()).isEmpty)
  }

  @MainActor
  func testRegexRemovesMultilineExportHeadersWithEmptyReplacement() async {
    let pattern =
      #"^(?:#{1,6}[ \t]+)?(?:Prompt|Response):[ \t]*\r?\n\d{1,2}/\d{1,2}/\d{4},[ \t]+\d{1,2}:\d{2}:\d{2}[ \t]+[AP]M(?:[ \t]*·[^\r\n]*)?[ \t]*\r?\n(?:[ \t]*\r?\n)?"#
    for newline in ["\n", "\r\n"] {
      let text = [
        "Prompt:", "12/4/2026, 4:16:38 PM", "", "Pytanie 🐕", "",
        "## Response:", "12/4/2026, 4:16:41 PM · gpt-6-2", "",
        "Odpowiedź", "", "Drugi akapit.",
      ].joined(separator: newline)
      let surface = MarkdownEditorSurface(text: text, fontSize: 14)
      surface.updateFind(query: pattern, visible: true, options: .init(useRegex: true))
      let changed = expectation(description: "Applied complete regex result")
      surface.onTextChanged = { _ in changed.fulfill() }
      surface.replaceAllFindMatches(query: pattern, replacement: "")
      await fulfillment(of: [changed], timeout: 3)
      XCTAssertEqual(
        surface.textStorage.string,
        ["Pytanie 🐕", "", "Odpowiedź", "", "Drugi akapit."].joined(separator: newline))
    }
  }

  func testRegexRespectsFindOptionsAndSkipsInvalidOrEmptyMatches() async {
    let options = DocumentFindOptions(matchCase: true, wholeWords: true, useRegex: true)
    let text = "Kot kot kotek 🐕kot"
    let result = await options.regexMatches(in: text, query: "k.t")
    XCTAssertEqual(result.ranges.map { (text as NSString).substring(with: $0) }, ["kot", "kot"])
    let invalid = await options.regexMatches(in: "abc", query: "[")
    XCTAssertEqual(invalid.status, .invalidPattern)
    let empty = await options.regexMatches(in: "abc", query: "^")
    XCTAssertTrue(empty.ranges.isEmpty)
  }

  func testWholeWordRegexBacktracksAndRespectsUnicodeBoundaries() async {
    let options = DocumentFindOptions(wholeWords: true, useRegex: true)
    let text = "cat cats cat‿ cat𐐀 cat2 cat\u{301}"
    for pattern in ["cat|cats", "cats??"] {
      let result = await options.regexMatches(in: text, query: pattern)
      XCTAssertEqual(result.ranges.map { (text as NSString).substring(with: $0) }, ["cat", "cats"])
    }
  }

  func testWholeWordsAcceptsICUEndOfPatternCommentsAndQuotes() async {
    let source = "cat cats cat# catted" as NSString
    let options = DocumentFindOptions(wholeWords: true, useRegex: true)
    for pattern in ["(?x)cat # explanation", #"\Qcat"#] {
      let result = await options.regexMatches(in: source as String, query: pattern)
      XCTAssertEqual(result.status, .ready)
      XCTAssertEqual(
        result.ranges, [NSRange(location: 0, length: 3), NSRange(location: 9, length: 3)])
    }
  }

  @MainActor
  func testQueuedRegexReplacementsAdvancePastInsertedMatches() async {
    let surface = MarkdownEditorSurface(text: "cat cat", fontSize: 14)
    let changed = expectation(description: "Both replacements applied")
    changed.expectedFulfillmentCount = 2
    surface.onTextChanged = { _ in changed.fulfill() }
    surface.updateFind(query: "cat", visible: true, options: .init(useRegex: true))
    surface.replaceCurrentFindMatch(query: "cat", replacement: "cats")
    surface.replaceCurrentFindMatch(query: "cat", replacement: "cats")
    await fulfillment(of: [changed], timeout: 3)
    XCTAssertEqual(surface.textStorage.string, "cats cats")
  }

  @MainActor
  func testNavigationAfterQueuedReplaceAllPreservesTheReplacement() async {
    let surface = MarkdownEditorSurface(text: "cat cat", fontSize: 14)
    let changed = expectation(description: "Replace All applied")
    surface.onTextChanged = { _ in changed.fulfill() }
    surface.updateFind(query: "cat", visible: true, options: .init(useRegex: true))
    surface.replaceAllFindMatches(query: "cat", replacement: "dog")
    surface.selectFindMatch(direction: .forward)
    await fulfillment(of: [changed], timeout: 3)
    XCTAssertEqual(surface.textStorage.string, "dog dog")
  }

  func testExpiredRegexBudgetDiscardsAllRanges() async {
    let options = DocumentFindOptions(useRegex: true)
    let result = await options.regexMatches(in: "one two", query: "one", budget: .zero)
    XCTAssertEqual(result.status, .timedOut)
    XCTAssertTrue(result.ranges.isEmpty)
  }

  @MainActor
  func testDocumentEditDiscardsPendingRegexReplacement() async {
    let surface = MarkdownEditorSurface(text: "cat dog", fontSize: 14)
    let options = DocumentFindOptions(useRegex: true)
    let completed = expectation(description: "New snapshot published")
    surface.onFindStateChanged = { total, _, status in
      if status == .ready && total == 2 { completed.fulfill() }
    }
    surface.updateFind(query: "cat", visible: true, options: options)
    surface.replaceAllFindMatches(query: "cat", replacement: "lost")
    surface.textStorage.replaceCharacters(in: NSRange(location: 0, length: 7), with: "cat cat")
    surface.updateFind(query: "cat", visible: true, options: options)
    await fulfillment(of: [completed], timeout: 3)
    XCTAssertEqual(surface.textStorage.string, "cat cat")
  }

  @MainActor
  func testFindSelectionIsLiteralInRegexMode() async {
    let surface = MarkdownEditorSurface(text: "a.b axb", fontSize: 14)
    surface.updateFind(query: "", visible: true, options: .init(useRegex: true))
    surface.textView.setSelectedRange(NSRange(location: 0, length: 3))
    let changed = expectation(description: "Replaced literal selection")
    surface.onTextChanged = { _ in changed.fulfill() }
    surface.replaceAllFindMatches(query: surface.selectedTextForFind(), replacement: "ok")
    await fulfillment(of: [changed], timeout: 3)
    XCTAssertEqual(surface.textStorage.string, "ok axb")
  }

  func testUnicodeWordBoundariesAndUTF16Offsets() {
    let text = "😀kot kotek kot_ kot2 kot\u{301} 𐐀kot kot𐐀 żkot kotż kot‿ kot."
    let source = text as NSString
    let ranges = DocumentFindOptions(wholeWords: true).literalMatches(in: source, query: "kot")
    XCTAssertEqual(ranges.count, 2)
    XCTAssertEqual(ranges.first, NSRange(location: 2, length: 3))
    XCTAssertEqual(ranges.last, NSRange(location: source.length - 4, length: 3))
    XCTAssertEqual(hits("Żółć żółć półżółć", "żółć", .init(wholeWords: true)), ["Żółć", "żółć"])
  }

  @MainActor
  func testChangingOnlyOptionsRefreshesCountAndNavigation() {
    let surface = MarkdownEditorSurface(text: "cat Cat scatter", fontSize: 14)
    var count = 0
    var active: Int?
    surface.onFindStateChanged = { total, index, _ in
      count = total
      active = index
    }
    surface.updateFind(query: "cat", visible: true)
    XCTAssertEqual(count, 3)
    surface.selectFindMatch(direction: .forward)
    surface.updateFind(
      query: "cat", visible: true, options: .init(matchCase: true, wholeWords: true))
    XCTAssertEqual(count, 1)
    XCTAssertNil(active)
    surface.selectFindMatch(direction: .forward)
    XCTAssertEqual(surface.textView.selectedRange(), NSRange(location: 0, length: 3))
  }

  @MainActor
  func testReplaceOneAndAllUseTheDisplayedOptionsAndLiteralReplacement() {
    let surface = MarkdownEditorSurface(text: "Cat cat CAT scatter cat", fontSize: 14)
    surface.updateFind(
      query: "cat", visible: true, options: .init(matchCase: true, wholeWords: true))
    surface.replaceCurrentFindMatch(query: "cat", replacement: "dog")
    XCTAssertEqual(surface.textStorage.string, "Cat dog CAT scatter cat")
    surface.replaceAllFindMatches(query: "cat", replacement: "$1\\word")
    XCTAssertEqual(surface.textStorage.string, "Cat dog CAT scatter $1\\word")
    XCTAssertEqual(surface.findOptions, .init(matchCase: true, wholeWords: true))
  }

  @MainActor
  func testReplaceCanChangeJustOneLetterCase() {
    let surface = MarkdownEditorSurface(text: "a A aA", fontSize: 14)
    surface.updateFind(query: "a", visible: true, options: .init(matchCase: true))
    surface.replaceAllFindMatches(query: "a", replacement: "A")
    XCTAssertEqual(surface.textStorage.string, "A A AA")
  }

  @MainActor
  func testZeroResultsAndUnchangedOptionsDoNotMutateStorageOnRerender() {
    let surface = MarkdownEditorSurface(text: "Cat", fontSize: 14)
    let options = DocumentFindOptions(matchCase: true, wholeWords: true)
    surface.updateFind(query: "cat", visible: true, options: options)
    let edits = LockedCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: NSTextStorage.didProcessEditingNotification, object: surface.textStorage, queue: nil
    ) { _ in edits.add(1) }
    defer { NotificationCenter.default.removeObserver(observer) }
    surface.updateFind(query: "cat", visible: true, options: options)
    surface.replaceAllFindMatches(query: "cat", replacement: "dog")
    XCTAssertEqual(edits.value, 0)
    XCTAssertEqual(surface.textStorage.string, "Cat")
  }

  @MainActor
  func testOptionsAreScopedToTheDocumentWindow() {
    let first = AppState(defaults: makeEphemeralDefaults(prefix: "FindOptionsFirst"))
    let second = AppState(defaults: makeEphemeralDefaults(prefix: "FindOptionsSecond"))
    first.findOptions = .init(matchCase: true, wholeWords: true)
    XCTAssertEqual(first.windowModel.findOptions, first.findOptions)
    XCTAssertEqual(second.findOptions, .init())
  }

  @MainActor
  func testExternalDocumentChangeInvalidatesEvenAnEmptyMatchCache() {
    let surface = MarkdownEditorSurface(text: "Cat", fontSize: 14)
    let options = DocumentFindOptions(matchCase: true, wholeWords: true)
    var count = 0
    surface.onFindStateChanged = { total, _, _ in
      count = total
    }
    surface.updateFind(query: "cat", visible: true, options: options)
    XCTAssertEqual(count, 0)
    surface.update(
      text: "cat catapult cat", fontSize: 14, syntaxHighlightingEnabled: true,
      tableTidyOnPaste: true, asciiSafeTables: false, aiAutocompleteEnabled: false,
      findQuery: "cat", findBarVisible: true, findOptions: options)
    XCTAssertEqual(count, 2)
    surface.replaceAllFindMatches(query: "cat", replacement: "dog")
    XCTAssertEqual(surface.textStorage.string, "dog catapult dog")
  }
}
