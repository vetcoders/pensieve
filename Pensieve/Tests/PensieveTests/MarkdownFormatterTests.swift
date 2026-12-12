import AppKit
import SwiftUI
import XCTest

@testable import Pensieve

final class MarkdownFormatterTests: XCTestCase {
  func testLargestIncrementableOrdinalStillContinuesListsAndTasks() {
    for (suffix, nextSuffix) in [(". item", ". "), (") [x] done", ") [ ] ")] {
      let original = "\(Int.max - 1)" + suffix
      let conversion = MarkdownFormatter.autoconversion(
        in: original, range: NSRange(location: original.utf16.count, length: 0), replacement: "\n")
      XCTAssertEqual(conversion?.replacement, "\n\(Int.max)" + nextSuffix)
    }
  }

  @MainActor
  func testReturnOnUnrepresentableOrdinalPreservesTextWithoutAutoconversion() {
    for number in [String(Int.max), String(repeating: "9", count: 80)] {
      for suffix in [". item", ") [x] done"] {
        let original = number + suffix
        let surface = MarkdownEditorSurface(text: original, fontSize: 14)
        let end = (original as NSString).length
        surface.textView.setSelectedRange(NSRange(location: end, length: 0))

        surface.textView.insertText("\n", replacementRange: NSRange(location: end, length: 0))

        XCTAssertEqual(surface.textStorage.string, original + "\n")
        surface.textView.undoManager?.undo()
        XCTAssertEqual(surface.textStorage.string, original)
      }
    }
  }

  @MainActor
  func testListReturnDoesNotForceWholeDocumentHighlighting() async throws {
    let tail = String(repeating: "A paragraph in a large document.\n\n", count: 4_000)
    let surface = MarkdownEditorSurface(text: "- alpha\n\n" + tail, fontSize: 14)
    // Finish the initial load debounce before measuring the keystroke.
    try await Task.sleep(for: .milliseconds(150))
    let fullRefreshes = surface.textContentStorage.fullRefreshCount
    surface.textView.setSelectedRange(NSRange(location: 7, length: 0))

    surface.textView.insertText("\n", replacementRange: NSRange(location: 7, length: 0))

    XCTAssertEqual(surface.textStorage.string, "- alpha\n- \n\n" + tail)
    XCTAssertEqual(
      surface.textContentStorage.fullRefreshCount, fullRefreshes,
      "one Return in a list must not synchronously repaint the whole document")
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(surface.textContentStorage.fullRefreshCount, fullRefreshes)
    XCTAssertLessThan(
      surface.textContentStorage.longestSynchronousHighlightLength,
      surface.textStorage.length)
    let expected = NSTextStorage(string: surface.textStorage.string)
    let range = NSRange(location: 0, length: expected.length)
    surface.textContentStorage.highlighter.resetBaseAttributes(expected, range: range)
    surface.textContentStorage.highlighter.highlight(expected, range: range)
    XCTAssertTrue(
      surface.textStorage.attributedSubstring(from: NSRange(location: 0, length: 10))
        .isEqual(to: expected.attributedSubstring(from: NSRange(location: 0, length: 10))),
      "the inserted list marker must still receive the correct highlighting")
  }

  func testLegacyMarkdownFormatterOutputs() {
    XCTAssertEqual(MarkdownFormatter.format("text", as: .bold), "**text**")
    XCTAssertEqual(MarkdownFormatter.format("text", as: .italic), "*text*")
    XCTAssertEqual(MarkdownFormatter.format("text", as: .strike), "~~text~~")
    XCTAssertEqual(MarkdownFormatter.format("text", as: .code), "```\ntext\n```")
    XCTAssertEqual(MarkdownFormatter.format("text", as: .link), "[text](url)")
    XCTAssertEqual(MarkdownFormatter.format("one\ntwo", as: .quote), "> one\n> two\n")
    XCTAssertEqual(MarkdownFormatter.format("one\ntwo", as: .bulletedList), "- one\n- two\n")
    XCTAssertEqual(MarkdownFormatter.format("one\ntwo", as: .numberedList), "1. one\n1. two\n")
  }

  func testTypingReturnContinuesMarkdownListsAndQuotes() {
    let unordered = MarkdownFormatter.autoconversion(
      in: "- alpha",
      range: NSRange(location: 7, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(unordered?.range, NSRange(location: 7, length: 0))
    XCTAssertEqual(unordered?.replacement, "\n- ")
    XCTAssertEqual(unordered?.selectedRange, NSRange(location: 10, length: 0))

    let ordered = MarkdownFormatter.autoconversion(
      in: "  9. alpha",
      range: NSRange(location: 10, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(ordered?.replacement, "\n  10. ")

    let task = MarkdownFormatter.autoconversion(
      in: "- [x] done",
      range: NSRange(location: 10, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(task?.replacement, "\n- [ ] ")

    // `[~]` ("in progress") continues as a task, not as a bare dash.
    let inProgress = MarkdownFormatter.autoconversion(
      in: "- [~] wip",
      range: NSRange(location: 9, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(inProgress?.replacement, "\n- [ ] ")

    let quote = MarkdownFormatter.autoconversion(
      in: "> thought",
      range: NSRange(location: 9, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(quote?.replacement, "\n> ")
  }

  /// `- [~]wip` is NOT a task anywhere else in the app — the highlighter leaves
  /// it as a plain bullet and `HTMLEmitter` renders it as one — so Return must
  /// not open a checkbox under it. The line falls through to the unordered-list
  /// rule and continues as the bullet it actually is.
  func testReturnOnABracketWithoutASeparatorContinuesAPlainBullet() {
    for line in ["- [~]wip", "- [x]wip", "- [ ]wip"] {
      let conversion = MarkdownFormatter.autoconversion(
        in: line,
        range: NSRange(location: (line as NSString).length, length: 0),
        replacement: "\n"
      )
      XCTAssertEqual(conversion?.replacement, "\n- ", line)
    }
  }

  /// Control leg: a WELL-FORMED marker still continues as a task, in all three
  /// states and with the bracket at end of line. The lookahead must tighten the
  /// pattern, not disable it.
  func testReturnOnAWellFormedTaskMarkerStillOpensACheckbox() {
    for line in ["- [~] wip", "- [x] done", "* [ ] todo", "+ [X] shouted"] {
      let marker = String(line.prefix(1))
      let conversion = MarkdownFormatter.autoconversion(
        in: line,
        range: NSRange(location: (line as NSString).length, length: 0),
        replacement: "\n"
      )
      XCTAssertEqual(conversion?.replacement, "\n\(marker) [ ] ", line)
    }
  }

  /// Return on a NUMBERED task opens the next numbered task, not a bare `2. `.
  /// The preview already draws `1. [~] wip` as a checkbox (GFM hangs the marker
  /// off the list item, so `HTMLEmitter.visitListItem` promotes ordered items
  /// too), so continuing it as a plain ordered item made the editor drop a task
  /// the reader can see.
  func testReturnOnANumberedTaskOpensTheNextNumberedTask() {
    for (line, expected) in [
      ("1. [~] wip", "\n2. [ ] "),
      ("1. [x] done", "\n2. [ ] "),
      ("  9. [ ] todo", "\n  10. [ ] "),
      ("3) [X] shouted", "\n4) [ ] "),
    ] {
      let conversion = MarkdownFormatter.autoconversion(
        in: line,
        range: NSRange(location: (line as NSString).length, length: 0),
        replacement: "\n"
      )
      XCTAssertEqual(conversion?.replacement, expected, line)
    }
  }

  /// CONTROL: the numbered form obeys the same two limits as the bullet form —
  /// a bracket with no separator is not a task (it continues as the ordinary
  /// ordered item it is), and an EMPTY task exits the container instead of
  /// opening another one.
  func testNumberedTaskRespectsTheSeparatorAndTheEmptyMarkerExit() {
    let noSeparator = MarkdownFormatter.autoconversion(
      in: "1. [~]wip",
      range: NSRange(location: 9, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(noSeparator?.replacement, "\n2. ")

    let empty = MarkdownFormatter.autoconversion(
      in: "1. [ ] ",
      range: NSRange(location: 7, length: 0),
      replacement: "\n"
    )
    XCTAssertEqual(empty?.range, NSRange(location: 0, length: 7))
    XCTAssertEqual(empty?.replacement, "")
  }

  func testTypingReturnOnEmptyMarkdownMarkerExitsTheContainer() {
    let conversion = MarkdownFormatter.autoconversion(
      in: "- ",
      range: NSRange(location: 2, length: 0),
      replacement: "\n"
    )

    XCTAssertEqual(conversion?.range, NSRange(location: 0, length: 2))
    XCTAssertEqual(conversion?.replacement, "")
    XCTAssertEqual(conversion?.selectedRange, NSRange(location: 0, length: 0))
  }

  func testTypingEqualsClosesInlineHighlightWhenRichMarkdownIsEnabled() {
    let conversion = MarkdownFormatter.autoconversion(
      in: "This is ==important",
      range: NSRange(location: 19, length: 0),
      replacement: "="
    )

    XCTAssertEqual(conversion?.range, NSRange(location: 19, length: 0))
    XCTAssertEqual(conversion?.replacement, "==")
    XCTAssertEqual(conversion?.selectedRange, NSRange(location: 21, length: 0))
  }

  func testTypingEqualsDoesNotCloseEmptyOrAlreadyClosedHighlight() {
    let opening = MarkdownFormatter.autoconversion(
      in: "=",
      range: NSRange(location: 1, length: 0),
      replacement: "="
    )
    XCTAssertNil(opening)

    let whitespaceOnly = MarkdownFormatter.autoconversion(
      in: "== ",
      range: NSRange(location: 3, length: 0),
      replacement: "="
    )
    XCTAssertNil(whitespaceOnly)

    let alreadyClosed = MarkdownFormatter.autoconversion(
      in: "==done==",
      range: NSRange(location: 8, length: 0),
      replacement: "="
    )
    XCTAssertNil(alreadyClosed)

    let textAfterClosedHighlight = MarkdownFormatter.autoconversion(
      in: "==done== later",
      range: NSRange(location: 14, length: 0),
      replacement: "="
    )
    XCTAssertNil(textAfterClosedHighlight)
  }

  /// The Return key reaches the text view as `insertNewline(_:)`, not as the `insertText("\n")`
  /// the other Return tests send, so this pins list continuation on the path a keystroke takes.
  @MainActor
  func testReturnKeyCommandContinuesNumberedAndBulletedLists() {
    let cases: [(original: String, caret: Int, expected: String)] = [
      ("1. alpha", 8, "1. alpha\n2. "),
      ("1. alpha", 5, "1. al\n2. pha"),
      ("1. alpha\n2. beta", 16, "1. alpha\n2. beta\n3. "),
      ("- alpha", 7, "- alpha\n- "),
    ]
    for testCase in cases {
      let surface = MarkdownEditorSurface(text: testCase.original, fontSize: 14)
      surface.textView.setSelectedRange(NSRange(location: testCase.caret, length: 0))

      surface.textView.insertNewline(nil)

      XCTAssertEqual(surface.textStorage.string, testCase.expected, testCase.original)
    }
  }

  /// List continuation is how the editor behaves, not how it renders: switching Rich Markdown off
  /// must not take Return continuation away (decyzja Macieja, 2026-11-20). The inline `==`
  /// highlight closure stays a Rich Markdown aid.
  @MainActor
  func testReturnContinuationDoesNotDependOnRichMarkdownButHighlightClosureDoes() {
    let cases: [(original: String, caret: Int, expected: String)] = [
      ("1. alpha", 8, "1. alpha\n2. "),
      ("- alpha", 7, "- alpha\n- "),
      ("- [ ] alpha", 11, "- [ ] alpha\n- [ ] "),
      ("> quote", 7, "> quote\n> "),
    ]
    for testCase in cases {
      let plainSurface = MarkdownEditorSurface(
        text: testCase.original,
        fontSize: 14,
        syntaxHighlightingEnabled: false
      )
      plainSurface.textView.setSelectedRange(NSRange(location: testCase.caret, length: 0))

      plainSurface.textView.insertNewline(nil)

      XCTAssertEqual(plainSurface.textStorage.string, testCase.expected, testCase.original)
    }

    let plainHighlight = MarkdownEditorSurface(
      text: "==mark",
      fontSize: 14,
      syntaxHighlightingEnabled: false
    )
    plainHighlight.textView.setSelectedRange(NSRange(location: 6, length: 0))
    let didLetAppKitTypePlainEquals =
      plainHighlight.textView.delegate?.textView?(
        plainHighlight.textView,
        shouldChangeTextIn: NSRange(location: 6, length: 0),
        replacementString: "="
      ) ?? false
    XCTAssertTrue(didLetAppKitTypePlainEquals)
    XCTAssertEqual(plainHighlight.textStorage.string, "==mark")

    let richHighlight = MarkdownEditorSurface(
      text: "==mark",
      fontSize: 14,
      syntaxHighlightingEnabled: true
    )
    richHighlight.textView.setSelectedRange(NSRange(location: 6, length: 0))
    let didLetAppKitTypeRichEquals =
      richHighlight.textView.delegate?.textView?(
        richHighlight.textView,
        shouldChangeTextIn: NSRange(location: 6, length: 0),
        replacementString: "="
      ) ?? true
    XCTAssertFalse(didLetAppKitTypeRichEquals)
    XCTAssertEqual(richHighlight.textStorage.string, "==mark==")
  }

  @MainActor
  func testRichMarkdownReturnContinuationKeepsTheCaretAfterTheNewMarker() {
    let richSurface = MarkdownEditorSurface(
      text: "- alpha",
      fontSize: 14,
      syntaxHighlightingEnabled: true
    )
    richSurface.textView.setSelectedRange(NSRange(location: 7, length: 0))

    let didLetAppKitHandleRichReturn =
      richSurface.textView.delegate?.textView?(
        richSurface.textView,
        shouldChangeTextIn: NSRange(location: 7, length: 0),
        replacementString: "\n"
      ) ?? true

    XCTAssertFalse(didLetAppKitHandleRichReturn)
    XCTAssertEqual(richSurface.textStorage.string, "- alpha\n- ")
    XCTAssertEqual(richSurface.textView.selectedRange(), NSRange(location: 10, length: 0))
  }

  @MainActor
  func testControllerMarkdownFormatCommandAppliesToEditorSelectionAndMarksDirty() {
    var boundText = "alpha beta"
    var isDirty = false
    var didRouteDocumentChange = false
    var findQuery = ""
    var findReplacement = ""
    let appState = AppState()
    let ref = DocumentRef(id: URL(fileURLWithPath: "/tmp/pensieve-format.md"))
    appState.documentSession = DocumentSession(document: ref, text: boundText)
    let controller = AppController(appState: appState)
    let surface = MarkdownEditorSurface(text: boundText, fontSize: 14)
    surface.onTextChanged = { newText in
      boundText = newText
      isDirty = true
      didRouteDocumentChange = true
    }
    surface.textView.setSelectedRange(NSRange(location: 6, length: 4))

    controller.applyMarkdownFormat(.bold)
    let command = appState.pendingMarkdownFormatCommand
    let representable = EditorRepresentable(
      text: Binding(get: { boundText }, set: { boundText = $0 }),
      editorMode: .source,
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      formattingCommand: command,
      findQuery: Binding(get: { findQuery }, set: { findQuery = $0 }),
      findReplacement: Binding(get: { findReplacement }, set: { findReplacement = $0 }),
      findBarVisible: false,
      findCommand: nil,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      isDirty: Binding(get: { isDirty }, set: { isDirty = $0 }),
      onDocumentChanged: {
        didRouteDocumentChange = true
      },
      onCloseFindBar: {
      }
    )
    let coordinator = representable.makeCoordinator()

    coordinator.apply(command, to: surface)

    XCTAssertEqual(surface.textStorage.string, "alpha **beta**")
    XCTAssertEqual(boundText, "alpha **beta**")
    XCTAssertTrue(isDirty)
    XCTAssertTrue(didRouteDocumentChange)
  }

  @MainActor
  func testFormatSelectionMapsWrapperStringsToFormatCommands() {
    // Every wrapper string the Format menu passes must land as the matching
    // typed command in pendingMarkdownFormatCommand (the editor pickup point).
    let expectations: [(wrapper: String, format: MarkdownFormat)] = [
      ("**", .bold), ("*", .italic), ("~~", .strike), (">", .quote),
      ("`", .code), ("[]()", .link), ("-", .bulletedList), ("1.", .numberedList),
    ]

    // Completeness latch: the Format app menu hand-rolls these wrapper strings
    // (Commands.swift), while every other edit surface iterates
    // `MarkdownFormat.allCases`. A new enum case must show up here — and force
    // a conscious Format-menu decision — instead of silently missing coverage.
    XCTAssertEqual(expectations.count, MarkdownFormat.allCases.count)
    XCTAssertEqual(Set(expectations.map(\.format)), Set(MarkdownFormat.allCases))

    for expectation in expectations {
      let appState = AppState()
      let ref = DocumentRef(id: URL(fileURLWithPath: "/tmp/pensieve-format-selection.md"))
      appState.documentSession = DocumentSession(document: ref, text: "alpha")
      let controller = AppController(appState: appState)

      controller.formatSelection(with: expectation.wrapper)

      XCTAssertEqual(
        appState.pendingMarkdownFormatCommand?.action,
        .format(expectation.format),
        "wrapper \(expectation.wrapper) should map to \(expectation.format)")
    }
  }

  @MainActor
  func testFormatSelectionIgnoresUnknownWrapper() {
    let appState = AppState()
    let ref = DocumentRef(id: URL(fileURLWithPath: "/tmp/pensieve-format-selection.md"))
    appState.documentSession = DocumentSession(document: ref, text: "alpha")
    let controller = AppController(appState: appState)

    controller.formatSelection(with: "%%")

    XCTAssertNil(appState.pendingMarkdownFormatCommand)
  }

  @MainActor
  func testFormatSelectionRequiresEditableBuffer() {
    // Mirrors the Format menu's disabled predicate: with no editable buffer
    // the command must not enqueue a formatting request.
    let appState = AppState()
    let controller = AppController(appState: appState)

    controller.formatSelection(with: "**")

    XCTAssertNil(appState.pendingMarkdownFormatCommand)
  }

  @MainActor
  func testEmptySelectionFormattingIsLegacyNoOp() {
    var didRouteDocumentChange = false
    let surface = MarkdownEditorSurface(text: "plain", fontSize: 14)
    surface.onTextChanged = { _ in
      didRouteDocumentChange = true
    }
    surface.textView.setSelectedRange(NSRange(location: 0, length: 0))

    let didApply = surface.applyMarkdownFormat(.italic)

    XCTAssertFalse(didApply)
    XCTAssertEqual(surface.textStorage.string, "plain")
    XCTAssertFalse(didRouteDocumentChange)
  }

  @MainActor
  func testWrappingFormatToggleUnwrapsSelectionInsideExistingSpan() {
    let cases: [(format: MarkdownFormat, marked: String, selected: String)] = [
      (.bold, "**Lorem ipsum**", "Lorem"),
      (.italic, "*Lorem ipsum*", "Lorem"),
      (.strike, "~~Lorem ipsum~~", "Lorem"),
      (.code, "```\nLorem ipsum\n```", "Lorem"),
    ]

    for sample in cases {
      let surface = MarkdownEditorSurface(text: sample.marked, fontSize: 14)
      surface.textView.setSelectedRange((sample.marked as NSString).range(of: sample.selected))

      let didApply = surface.applyMarkdownFormat(sample.format)

      XCTAssertTrue(didApply, "\(sample.format) should unwrap from an inner selection")
      XCTAssertEqual(surface.textStorage.string, "Lorem ipsum", "\(sample.format)")
    }
  }

  @MainActor
  func testWrappingFormatToggleUnwrapsExactSpanSelection() {
    let cases: [(format: MarkdownFormat, marked: String)] = [
      (.bold, "**Lorem**"),
      (.italic, "*Lorem*"),
      (.strike, "~~Lorem~~"),
      (.code, "```\nLorem\n```"),
    ]

    for sample in cases {
      let surface = MarkdownEditorSurface(text: sample.marked, fontSize: 14)
      surface.textView.setSelectedRange(
        NSRange(location: 0, length: (sample.marked as NSString).length))

      let didApply = surface.applyMarkdownFormat(sample.format)

      XCTAssertTrue(didApply, "\(sample.format) should unwrap from an exact span selection")
      XCTAssertEqual(surface.textStorage.string, "Lorem", "\(sample.format)")
    }
  }

  @MainActor
  func testWrappingFormatToggleNoOpsPartiallyOverlappingSpan() {
    var didRouteDocumentChange = false
    let text = "pre **Lorem ipsum** post"
    let surface = MarkdownEditorSurface(text: text, fontSize: 14)
    surface.onTextChanged = { _ in
      didRouteDocumentChange = true
    }
    surface.textView.setSelectedRange((text as NSString).range(of: "pre **Lorem"))

    let didApply = surface.applyMarkdownFormat(.bold)

    XCTAssertFalse(didApply)
    XCTAssertEqual(surface.textStorage.string, text)
    XCTAssertFalse(didRouteDocumentChange)
  }

  @MainActor
  func testCustomFindReplaceAllUsesEditorUndoPath() {
    var changedText = ""
    let surface = MarkdownEditorSurface(text: "Alpha beta alpha", fontSize: 14)
    surface.onTextChanged = { changedText = $0 }

    surface.replaceAllFindMatches(query: "alpha", replacement: "omega")

    XCTAssertEqual(surface.textStorage.string, "omega beta omega")
    XCTAssertEqual(changedText, "omega beta omega")
  }

  @MainActor
  func testUseSelectionForFindFeedsRepresentableBinding() {
    var boundText = "find needle now"
    var findQuery = ""
    var findReplacement = ""
    var isDirty = false
    let command = FindBarCommand(action: .useSelection)
    let representable = EditorRepresentable(
      text: Binding(get: { boundText }, set: { boundText = $0 }),
      editorMode: .source,
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      formattingCommand: nil,
      findQuery: Binding(get: { findQuery }, set: { findQuery = $0 }),
      findReplacement: Binding(get: { findReplacement }, set: { findReplacement = $0 }),
      findBarVisible: true,
      findCommand: command,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      isDirty: Binding(get: { isDirty }, set: { isDirty = $0 }),
      onDocumentChanged: {},
      onCloseFindBar: {}
    )
    let coordinator = representable.makeCoordinator()
    let surface = MarkdownEditorSurface(text: boundText, fontSize: 14)
    surface.textView.setSelectedRange((boundText as NSString).range(of: "needle"))

    let selectedText = coordinator.applyFind(
      command,
      to: surface,
      query: findQuery,
      replacement: findReplacement
    )

    XCTAssertEqual(selectedText, "needle")
  }

  @MainActor
  func testTidyTableCommandAppliesToSelectionAndMarksDirty() {
    var boundText = "before\n| a | b |\n| c | d |\nafter"
    var isDirty = false
    var didRouteDocumentChange = false
    var findQuery = ""
    var findReplacement = ""
    let appState = AppState()
    let ref = DocumentRef(id: URL(fileURLWithPath: "/tmp/pensieve-table.md"))
    appState.documentSession = DocumentSession(document: ref, text: boundText)
    let controller = AppController(appState: appState)
    let surface = MarkdownEditorSurface(text: boundText, fontSize: 14)
    surface.onTextChanged = { newText in
      boundText = newText
      isDirty = true
      didRouteDocumentChange = true
    }
    let selection = (boundText as NSString).range(of: "| a | b |\n| c | d |")
    surface.textView.setSelectedRange(selection)

    controller.tidyTable()
    let command = appState.pendingMarkdownFormatCommand
    let representable = EditorRepresentable(
      text: Binding(get: { boundText }, set: { boundText = $0 }),
      editorMode: .source,
      fontSize: 14,
      syntaxHighlightingEnabled: true,
      formattingCommand: command,
      findQuery: Binding(get: { findQuery }, set: { findQuery = $0 }),
      findReplacement: Binding(get: { findReplacement }, set: { findReplacement = $0 }),
      findBarVisible: false,
      findCommand: nil,
      tableTidyOnPaste: true,
      asciiSafeTables: false,
      aiAutocompleteEnabled: false,
      isDirty: Binding(get: { isDirty }, set: { isDirty = $0 }),
      onDocumentChanged: {
        didRouteDocumentChange = true
      },
      onCloseFindBar: {
      }
    )
    let coordinator = representable.makeCoordinator()

    coordinator.apply(command, to: surface)

    XCTAssertEqual(surface.textStorage.string, "before\n| a | b |\n|---|---|\n| c | d |\nafter")
    XCTAssertEqual(boundText, "before\n| a | b |\n|---|---|\n| c | d |\nafter")
    XCTAssertTrue(isDirty)
    XCTAssertTrue(didRouteDocumentChange)
  }

  @MainActor
  func testTidyTableCommandUsesWholeDocumentWhenSelectionIsEmpty() {
    let surface = MarkdownEditorSurface(text: "| a | b |\n| c | d |", fontSize: 14)
    surface.textView.setSelectedRange(NSRange(location: 0, length: 0))

    let didApply = surface.tidyTable(asciiSafe: false)

    XCTAssertTrue(didApply)
    XCTAssertEqual(surface.textStorage.string, "| a | b |\n|---|---|\n| c | d |")
  }

  @MainActor
  func testTidyTableCommandNoOpsWithoutTableSmell() {
    var didRouteDocumentChange = false
    let surface = MarkdownEditorSurface(text: "plain", fontSize: 14)
    surface.onTextChanged = { _ in
      didRouteDocumentChange = true
    }

    let didApply = surface.tidyTable(asciiSafe: false)

    XCTAssertFalse(didApply)
    XCTAssertEqual(surface.textStorage.string, "plain")
    XCTAssertFalse(didRouteDocumentChange)
  }

  @MainActor
  func testSmartPasteNormalizesTableAndFirstUndoRestoresRawPaste() {
    let surface = MarkdownEditorSurface(text: "prefix\n", fontSize: 14)
    surface.textView.setSelectedRange(NSRange(location: 7, length: 0))
    surface.textView.tableTidyOnPaste = true
    let pasteboard = NSPasteboard(
      name: NSPasteboard.Name("PensieveTablePaste-\(UUID().uuidString)"))
    pasteboard.clearContents()
    pasteboard.setString("│ a │ b │\n│ c │ d │", forType: .string)

    let didPaste = surface.textView.pasteTableIfNeeded(from: pasteboard)

    XCTAssertTrue(didPaste)
    XCTAssertEqual(surface.textStorage.string, "prefix\n| a | b |\n|---|---|\n| c | d |")

    surface.textView.undoManager?.undo()

    XCTAssertEqual(surface.textStorage.string, "prefix\n│ a │ b │\n│ c │ d │")
  }

  @MainActor
  func testSmartPasteFallsBackWhenToggleIsOffOrPasteHasNoTableSmell() {
    let surface = MarkdownEditorSurface(text: "", fontSize: 14)
    let pasteboard = NSPasteboard(
      name: NSPasteboard.Name("PensievePlainPaste-\(UUID().uuidString)"))
    pasteboard.clearContents()
    pasteboard.setString("plain", forType: .string)

    XCTAssertFalse(surface.textView.pasteTableIfNeeded(from: pasteboard))

    pasteboard.clearContents()
    pasteboard.setString("| a | b |\n| c | d |", forType: .string)
    surface.textView.tableTidyOnPaste = false

    XCTAssertFalse(surface.textView.pasteTableIfNeeded(from: pasteboard))
    XCTAssertEqual(surface.textStorage.string, "")
  }

  func testTypewriterScrollCentersCaretAndClampsToDocumentBounds() {
    XCTAssertEqual(
      MarkdownEditorSurface.centeredScrollY(
        caretMidY: 500,
        visibleHeight: 200,
        documentHeight: 1200
      ),
      400
    )
    XCTAssertEqual(
      MarkdownEditorSurface.centeredScrollY(
        caretMidY: 40,
        visibleHeight: 200,
        documentHeight: 1200
      ),
      0
    )
    XCTAssertEqual(
      MarkdownEditorSurface.centeredScrollY(
        caretMidY: 1180,
        visibleHeight: 200,
        documentHeight: 1200
      ),
      1000
    )
    XCTAssertEqual(
      MarkdownEditorSurface.centeredScrollY(
        caretMidY: 500,
        visibleHeight: 300,
        documentHeight: 250
      ),
      0
    )
  }
}
