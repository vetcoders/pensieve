import AppKit
import XCTest

@testable import Pensieve

/// PINS for the SECOND head of the large-document freeze: the debounced pass a
/// fence-touching edit schedules.
///
/// The chunked sweep already bounded a skin switch and a wholesale text
/// replacement. It never saw this one. `processEditing` reports a fence-touching
/// edit, `scheduleHighlightingRefresh` sets `pendingRequiresFullRefresh`, and
/// 70 ms later `applyScheduledHighlightingRefresh` ran a bare
/// `refreshHighlighting()` — reset, twelve markdown regexes and the fence regex
/// over the WHOLE document, in one run-loop turn.
///
/// Two samples of the shipped app (build 617, 17 MB markdown extract of an agent
/// log) caught the main thread inside exactly that call, with the neighbouring
/// samples idle:
///
/// - open:    2437/2437 in `CodeBlockHighlighter.highlight(_:range:)`
/// - restore: 2410/2410 in `SyntaxHighlighter.applyMarkdownAttributes`
///
/// Both under `closure #2 in scheduleHighlightingRefresh` →
/// `refreshHighlighting()`. Two different highlighters, one unbounded pass — so
/// the bound has to be on the PASS, not on either highlighter, and these pins
/// come in both flavours for that reason: a document that is one huge fenced
/// block, and a document that is huge plain markdown.
///
/// The invariant is stated in CHARACTERS, not milliseconds, for the reason the
/// existing chunking pin already documents: a wall-clock bound loose enough to
/// survive a slow CI box no longer distinguishes the bug from the fix.
@MainActor
final class LargeDocumentHighlightChunkCostTests: XCTestCase {

  // MARK: - Fixtures

  /// One ```swift fence, comfortably past `LargeDocument.sizeBudget`. This is the
  /// operator's file in miniature: an extract of agent logs is, in practice,
  /// enormous fenced code blocks.
  private func makeHugeFencedDocument() -> String {
    let text =
      "```swift\n"
      + String(repeating: "func greet() { let s = \"hi\" } // note\n", count: 34_000)
      + "```\n\nbody text paragraph\n"
    XCTAssertTrue(LargeDocument.isLarge(text.utf16.count))
    return text
  }

  /// The other flavour: almost no code, a megabyte of prose the markdown regexes
  /// have to walk. The leading fence is what makes the edit a fence-touching one
  /// — without it the debounce takes the scoped path. The plain-prose load pin
  /// below covers that separate route around the chunk budget.
  private func makeHugeProseDocument() -> String {
    let text =
      "```text\nplaceholder\n```\n\n"
      + String(
        repeating:
          "## Heading\n\nSome **bold** and _italic_ prose with `code` and a [link](https://x.dev).\n\n",
        count: 14_000)
    XCTAssertTrue(LargeDocument.isLarge(text.utf16.count))
    return text
  }

  /// Below the gate, and still fenced, so the control leg differs from the pins
  /// in exactly one property: size.
  private func makeOrdinaryFencedDocument() -> String {
    let text =
      "```swift\n"
      + String(repeating: "func greet() { let s = \"hi\" }\n", count: 200)
      + "```\n\nbody text paragraph\n"
    XCTAssertFalse(LargeDocument.isLarge(text.utf16.count))
    return text
  }

  // MARK: - Harness

  /// Sweep chunks the storage scheduled, held here rather than in the helper that
  /// installs the scheduler: a chunk schedules its SUCCESSOR from inside itself,
  /// so the sink has to outlive the call that started the sweep.
  private var queued: [DispatchWorkItem] = []

  private func makeStorage() -> (MarkdownTextStorage, NSTextStorage) {
    let content = MarkdownTextStorage()
    let storage = NSTextStorage()
    content.textStorage = storage
    content.tokens = PensieveTheme.parchment.tokens
    // Deliberately NOT pre-refreshed with text in place: `refreshHighlighting()`
    // is an honest whole-document pass and would put the document's own length
    // into `longestSynchronousHighlightLength` before the pin measured anything.
    XCTAssertEqual(content.longestSynchronousHighlightLength, 0)
    return (content, storage)
  }

  /// Applies a loaded file the way `MarkdownEditorSurface.update` does — the
  /// wholesale `replaceCharacters` first, then the viewport-first entry point —
  /// and lets the 70 ms debounce the edit scheduled fire, without running a
  /// single sweep chunk.
  ///
  /// Hijacking the chunk scheduler keeps the pin off the sweep's real timers.
  /// The pass under test is the DEBOUNCED one, which rides its own 70 ms timer
  /// and is not injectable, so that one is waited out; nothing else is.
  private func loadWithoutSweeping(
    _ text: String, into content: MarkdownTextStorage, _ storage: NSTextStorage
  ) {
    content.scheduleRethemeChunk = { [weak self] _, work in self?.queued.append(work) }
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    content.refreshHighlightingAfterFullTextReplacement()
    settleTypingDebounce()
  }

  /// Lets the 70 ms typing debounce fire. Timeout is generous on purpose: against
  /// the pre-fix code the debounced pass IS a multi-second block, and a pin that
  /// timed out there would fail for the wrong reason instead of reporting the
  /// number it measured.
  private func settleTypingDebounce() {
    let settled = expectation(description: "typing debounce settled")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
    wait(for: [settled], timeout: 60.0)
  }

  /// Runs every queued chunk, and every chunk they queue in turn, without waiting
  /// on a timer — the same deterministic pump `EditorThemeRepaintTests` uses.
  private func pump(_ content: MarkdownTextStorage) {
    let ceiling = (content.textStorage?.length ?? 0) + 2
    var turns = 0
    while !queued.isEmpty {
      let work = queued.removeFirst()
      turns += 1
      guard turns <= ceiling else {
        return XCTFail("the deferred sweep scheduled \(turns) chunks without finishing")
      }
      guard !work.isCancelled else { continue }
      work.perform()
    }
  }

  private func srgb(_ color: NSColor) -> NSColor {
    color.usingColorSpace(.sRGB) ?? color
  }

  // MARK: - The cost invariant

  func testPlainProseLoadAbsorbsItsUnboundedDebounce() {
    let (content, storage) = makeStorage()
    let text = String(repeating: "A plain paragraph with **bold** text.\n\n", count: 20_000)
    loadWithoutSweeping(text, into: content, storage)
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }

    XCTAssertGreaterThan(storage.length, MarkdownTextStorage.maximumRethemeChunkLength)
    XCTAssertGreaterThan(content.longestSynchronousHighlightLength, 0)
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength, MarkdownTextStorage.maximumRethemeChunkLength,
      "the load debounce must not repaint all plain prose after viewport-first rendering")
    XCTAssertTrue(content.isRethemeSweepInFlight)
    pump(content)
    XCTAssertFalse(content.isRethemeSweepInFlight)
    XCTAssertEqual(storage.string, text)
    XCTAssertNotNil(
      storage.attribute(.foregroundColor, at: storage.length - 2, effectiveRange: nil),
      "absorbing the debounce must still paint the document tail")
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength, MarkdownTextStorage.maximumRethemeChunkLength)
  }

  /// THE pin, code-block flavour. RED-FIRST against the pre-cut code: the
  /// debounced refresh painted all ~1.3 MB in one turn, five times the ceiling
  /// the chunking is allowed to plan.
  func testFenceTouchingRefreshOnAHugeCodeBlockDocumentStaysWithinAChunk() {
    let (content, storage) = makeStorage()
    let fullPassesBefore = content.fullRefreshCount
    loadWithoutSweeping(makeHugeFencedDocument(), into: content, storage)
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }

    XCTAssertGreaterThan(
      content.longestSynchronousHighlightLength, 0,
      "no pass ran at all — the pin would be vacuous")
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength,
      MarkdownTextStorage.maximumRethemeChunkLength,
      "one run-loop turn highlighted \(content.longestSynchronousHighlightLength)"
        + " characters of a \(storage.length)-character document —"
        + " the debounced full refresh is unbounded again")
    XCTAssertEqual(
      content.fullRefreshCount, fullPassesBefore,
      "a large document may not be re-coloured by a whole-document pass at all")
    XCTAssertTrue(
      content.isRethemeSweepInFlight,
      "the rest of the document still has to be swept — deferred, not dropped")

    pump(content)
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength,
      MarkdownTextStorage.maximumRethemeChunkLength,
      "a chunk of the sweep the debounced pass started blew the same bound")
  }

  /// THE pin, prose flavour. The restore sample sat in
  /// `SyntaxHighlighter.applyMarkdownAttributes`, not in the code-block
  /// highlighter: a bound that only clamped fenced blocks would leave this one
  /// exactly as slow as it was.
  func testFenceTouchingRefreshOnAHugeProseDocumentStaysWithinAChunk() {
    let (content, storage) = makeStorage()
    let fullPassesBefore = content.fullRefreshCount
    loadWithoutSweeping(makeHugeProseDocument(), into: content, storage)
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }

    XCTAssertGreaterThan(content.longestSynchronousHighlightLength, 0)
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength,
      MarkdownTextStorage.maximumRethemeChunkLength,
      "one run-loop turn highlighted \(content.longestSynchronousHighlightLength)"
        + " characters of a \(storage.length)-character document —"
        + " markdown attributes are still applied document-wide in one go")
    XCTAssertEqual(content.fullRefreshCount, fullPassesBefore)

    pump(content)
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength,
      MarkdownTextStorage.maximumRethemeChunkLength)
  }

  /// Typing on a fence line, not just opening. Same pass, reached the way the
  /// operator reaches it after the file is already up.
  func testTypingOnAFenceLineOfAHugeDocumentStaysWithinAChunk() {
    let (content, storage) = makeStorage()
    let fullPassesBefore = content.fullRefreshCount
    loadWithoutSweeping(makeHugeFencedDocument(), into: content, storage)
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }
    pump(content)

    let measuredAfterLoad = content.longestSynchronousHighlightLength

    // The opening fence line: an edit here is a fence-touching edit by
    // construction, which is what puts the debounce on the full-refresh leg.
    storage.replaceCharacters(in: NSRange(location: 3, length: 0), with: "`")
    settleTypingDebounce()

    XCTAssertEqual(
      content.longestSynchronousHighlightLength, measuredAfterLoad,
      "a keystroke on a fence line re-coloured more of the document in one turn"
        + " than the whole load pass did")
    XCTAssertLessThanOrEqual(
      content.longestSynchronousHighlightLength,
      MarkdownTextStorage.maximumRethemeChunkLength)
    XCTAssertEqual(content.fullRefreshCount, fullPassesBefore)
  }

  // MARK: - Control legs

  /// Below the gate NOTHING changed: the debounced full refresh is still exactly
  /// one synchronous whole-document pass, which is every ordinary note.
  func testOrdinaryFencedDocumentStillTakesTheSynchronousFullRefresh() {
    let (content, storage) = makeStorage()
    content.scheduleRethemeChunk = { _, _ in
      XCTFail("an ordinary document must not pay for a chunked sweep it does not need")
    }
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }

    let text = makeOrdinaryFencedDocument()
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    content.refreshHighlightingAfterFullTextReplacement()
    let afterLoad = content.fullRefreshCount
    settleTypingDebounce()
    XCTAssertEqual(
      content.fullRefreshCount, afterLoad,
      "the load's own full pass absorbs the debounce it queued — unchanged behaviour")

    // The debounce leg itself, reached the only way it can be below the gate:
    // a fence-touching keystroke with no explicit refresh behind it.
    storage.replaceCharacters(in: NSRange(location: 3, length: 0), with: "`")
    settleTypingDebounce()

    XCTAssertEqual(
      content.fullRefreshCount, afterLoad + 1,
      "the debounce still owes an ordinary document its one synchronous full pass")
    XCTAssertEqual(
      content.longestSynchronousHighlightLength, storage.length,
      "and that pass still covers the whole document")
    XCTAssertFalse(content.isRethemeSweepInFlight)
  }

  /// Bounding the pass may not cost the COLOURS. Sampled at the far tail of the
  /// fence, well past any chunk boundary the sweep could have aligned with by
  /// luck: a bound that left the tail on the prose palette would be a different
  /// bug, not a fix.
  func testBoundedRefreshStillColoursTheWholeDocumentOnceTheSweepFinishes() {
    let (content, storage) = makeStorage()
    loadWithoutSweeping(makeHugeFencedDocument(), into: content, storage)
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }
    pump(content)

    XCTAssertFalse(
      content.isRethemeSweepInFlight,
      "the pump ran out of chunks while the sweep still had ranges to paint")

    let ns = storage.string as NSString
    let deepKeyword = ns.range(
      of: "func", options: .backwards, range: NSRange(location: 0, length: ns.length))
    XCTAssertNotEqual(deepKeyword.location, NSNotFound)
    let color =
      storage.attribute(.foregroundColor, at: deepKeyword.location, effectiveRange: nil) as? NSColor
    XCTAssertEqual(
      color.map(srgb),
      srgb(PensieveTheme.parchment.tokens.accent.nsColor),
      "code at the tail of the fence came out on the prose palette after the sweep")
  }

  /// The sweep must CONVERGE, not run forever. Each chunk of the bounded pass
  /// schedules its successor, so a cursor that failed to advance would spin the
  /// main thread just as hard as the unbounded pass did — and the completion
  /// callback the find washes hang off must still fire exactly once.
  func testBoundedRefreshConvergesAndSignalsCompletionOnce() {
    let (content, storage) = makeStorage()
    var completions = 0
    content.onRethemeCompleted = { completions += 1 }
    loadWithoutSweeping(makeHugeProseDocument(), into: content, storage)
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }

    pump(content)

    XCTAssertFalse(content.isRethemeSweepInFlight)
    XCTAssertGreaterThan(content.rethemeChunkCount, 1, "the sweep must actually be cut up")
    XCTAssertEqual(completions, 1, "one sweep, one completion")
  }

  // MARK: - Retheme of an already coloured document

  /// Mixed markdown, emoji and Polish letters, a small fence per section: the
  /// shape that leaves the most attribute runs behind a full colouring.
  private func makeColourableDocument() -> String {
    String(
      repeating:
        "## Heading 🙂 zażółć\n\nSome **bold** and _italic_ prose with `code`, ==mark== and"
        + " a [link](https://x.dev) 👩‍👩‍👧.\n\n```swift\nlet x = \"ą\" // note\n```\n\n",
      count: 1_000)
  }

  private func rethemeAndSweep(_ content: MarkdownTextStorage) {
    content.visibleRangeProvider = { NSRange(location: 0, length: 2_000) }
    content.rethemeChunkTimeBudget = 0
    content.scheduleRethemeChunk = { [weak self] _, work in self?.queued.append(work) }
    content.tokens = PensieveTheme.ink.tokens
    pump(content)
    content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler
    XCTAssertFalse(content.isRethemeSweepInFlight, "the sweep never finished")
  }

  /// THE pin for a skin switch on a document that is already coloured. Every
  /// attribute change moves all the runs behind it, so a chunk painted in front
  /// of a fully coloured tail costs in proportion to the whole document
  /// (2048 characters: 0.6 ms at the end of a coloured 3 MB note, 30 ms at its
  /// start). Stated as work: no repaint of the sweep may have more than a
  /// bounded number of runs behind it, whatever the document's length.
  func testRethemeOfAColouredDocumentPaintsEveryChunkAgainstABoundedTail() {
    let (content, storage) = makeStorage()
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: makeColourableDocument())
    content.refreshHighlighting()
    content.measuresRunsBehindPaints = true

    rethemeAndSweep(content)

    XCTAssertGreaterThan(content.rethemeChunkCount, 10, "precondition: a many-chunk sweep")
    XCTAssertLessThanOrEqual(
      content.mostRunsBehindAPaint, 400,
      "a repaint had \(content.mostRunsBehindAPaint) attribute runs behind it — the sweep"
        + " paints in front of the old colouring, O(document) per chunk")
  }

  /// The cheaper sweep must end exactly where a sweep over an uncoloured copy
  /// of the same text ends: same chunks, same attributes, run for run.
  func testRethemeOfAColouredDocumentEndsWithTheAttributesOfAFreshSweep() {
    let text = makeColourableDocument()
    let (coloured, colouredStorage) = makeStorage()
    colouredStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    coloured.refreshHighlighting()
    rethemeAndSweep(coloured)

    let (fresh, freshStorage) = makeStorage()
    freshStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
    rethemeAndSweep(fresh)

    XCTAssertEqual(colouredStorage.string, freshStorage.string)
    var location = 0
    while location < freshStorage.length {
      var freshRun = NSRange()
      var colouredRun = NSRange()
      let whole = NSRange(location: 0, length: freshStorage.length)
      let freshAttributes = freshStorage.attributes(
        at: location, longestEffectiveRange: &freshRun, in: whole)
      let colouredAttributes = colouredStorage.attributes(
        at: location, longestEffectiveRange: &colouredRun, in: whole)
      guard
        NSDictionary(dictionary: freshAttributes).isEqual(to: colouredAttributes),
        NSMaxRange(freshRun) == NSMaxRange(colouredRun)
      else {
        return XCTFail("attributes differ from offset \(location)")
      }
      location = NSMaxRange(freshRun)
    }
  }

  /// Runs `ticks` queued sweep steps, or fewer if the sweep finishes.
  private func pump(_ content: MarkdownTextStorage, ticks: Int) {
    var done = 0
    while done < ticks, !queued.isEmpty {
      let work = queued.removeFirst()
      guard !work.isCancelled else { continue }
      work.perform()
      done += 1
    }
  }

  private func startRetheme(
    _ content: MarkdownTextStorage, to skin: PensieveTheme, visible: NSRange
  ) {
    content.visibleRangeProvider = { visible }
    content.rethemeChunkTimeBudget = 0
    content.scheduleRethemeChunk = { [weak self] _, work in self?.queued.append(work) }
    content.tokens = skin.tokens
  }

  /// Attribute-by-attribute equality with a sweep over an uncoloured copy of the
  /// same final text, with the same skin and chunking.
  private func assertSameAttributesAsAFreshSweep(
    _ storage: NSTextStorage, skin: PensieveTheme, file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let (fresh, freshStorage) = makeStorage()
    freshStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: storage.string)
    startRetheme(fresh, to: skin, visible: NSRange(location: 0, length: 2_000))
    pump(fresh)
    fresh.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler
    let whole = NSRange(location: 0, length: freshStorage.length)
    var location = 0
    while location < freshStorage.length {
      var a = NSRange()
      var b = NSRange()
      let expected = freshStorage.attributes(at: location, longestEffectiveRange: &a, in: whole)
      let actual = storage.attributes(at: location, longestEffectiveRange: &b, in: whole)
      guard NSDictionary(dictionary: expected).isEqual(to: actual), NSMaxRange(a) == NSMaxRange(b)
      else {
        return XCTFail("attributes differ from offset \(location)", file: file, line: line)
      }
      location = NSMaxRange(a)
    }
  }

  private func colouredStorage() -> (MarkdownTextStorage, NSTextStorage) {
    let (content, storage) = makeStorage()
    storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: makeColourableDocument())
    content.refreshHighlighting()
    return (content, storage)
  }

  /// A scroll in the middle of the clearing phase: the newly visible text, once
  /// it lies in the cleared tail, is painted in the new skin on the very next
  /// tick — long before the front-to-back painting would reach it.
  func testAScrollDuringTheSweepPaintsTheNewViewportFirst() {
    let (content, storage) = colouredStorage()
    var visible = NSRange(location: 0, length: 2_000)
    content.visibleRangeProvider = { visible }
    content.rethemeChunkTimeBudget = 0
    content.scheduleRethemeChunk = { [weak self] _, work in self?.queued.append(work) }
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }
    content.tokens = PensieveTheme.ink.tokens
    pump(content, ticks: 3)
    XCTAssertTrue(content.isRethemeSweepInFlight)

    let ns = storage.string as NSString
    let lastHeading = ns.range(of: "## Heading", options: .backwards).location
    visible = NSRange(location: lastHeading, length: 200)
    pump(content, ticks: 1)

    XCTAssertTrue(content.isRethemeSweepInFlight, "the sweep is still far from the end")
    let color =
      storage.attribute(.foregroundColor, at: lastHeading, effectiveRange: nil) as? NSColor
    XCTAssertEqual(
      color.map(srgb), srgb(PensieveTheme.ink.tokens.srcHeading.nsColor),
      "the scrolled-to heading is not in the new skin yet")
    pump(content)
    assertSameAttributesAsAFreshSweep(storage, skin: .ink)
  }

  /// Typing in the middle of the clearing phase moves every offset the sweep
  /// still holds; the end result is the one a sweep of the final text gives.
  func testTypingDuringTheSweepEndsWithTheAttributesOfAFreshSweep() {
    let (content, storage) = colouredStorage()
    startRetheme(content, to: .ink, visible: NSRange(location: 0, length: 2_000))
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }
    pump(content, ticks: 4)
    XCTAssertTrue(content.isRethemeSweepInFlight)
    let middle = (storage.string as NSString).range(
      of: "prose", range: NSRange(location: storage.length / 2, length: storage.length / 2)
    ).location
    storage.replaceCharacters(in: NSRange(location: middle, length: 0), with: "typed 🙂 ")
    storage.replaceCharacters(in: NSRange(location: 10, length: 3), with: "")
    pump(content)
    XCTAssertFalse(content.isRethemeSweepInFlight)
    assertSameAttributesAsAFreshSweep(storage, skin: .ink)
  }

  /// A second skin switch in the middle of the first sweep restarts it and ends
  /// on the second skin, exactly.
  func testASecondSwitchDuringTheSweepEndsOnTheSecondSkin() {
    let (content, storage) = colouredStorage()
    startRetheme(content, to: .ink, visible: NSRange(location: 0, length: 2_000))
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }
    pump(content, ticks: 5)
    content.tokens = PensieveTheme.porcelain.tokens
    pump(content)
    XCTAssertFalse(content.isRethemeSweepInFlight)
    assertSameAttributesAsAFreshSweep(storage, skin: .porcelain)
  }

  /// Closing the document in the middle of the sweep: the storage goes away and
  /// the queued steps that outlive it do nothing.
  func testAClosedDocumentStopsItsSweepQuietly() {
    weak var released: MarkdownTextStorage?
    autoreleasepool {
      let (content, _) = colouredStorage()
      startRetheme(content, to: .ink, visible: NSRange(location: 0, length: 2_000))
      pump(content, ticks: 2)
      XCTAssertTrue(content.isRethemeSweepInFlight)
      released = content
    }
    XCTAssertNil(released, "the storage outlived its document")
    pump(MarkdownTextStorage(), ticks: 1_000)
    XCTAssertTrue(queued.isEmpty)
  }

  /// ⌘Z in the middle of the clearing phase, through a real editor surface and
  /// its undo manager: the end result is the sweep of the restored text.
  func testAnUndoDuringTheSweepEndsWithTheAttributesOfAFreshSweep() throws {
    let original = makeColourableDocument()
    let surface = MarkdownEditorSurface(text: original, fontSize: 14)
    let content = surface.textContentStorage
    let storage = surface.textStorage
    content.scheduleRethemeChunk = { [weak self] _, work in self?.queued.append(work) }
    defer { content.scheduleRethemeChunk = MarkdownTextStorage.timerRethemeChunkScheduler }
    content.tokens = PensieveTheme.parchment.tokens
    content.refreshHighlighting()
    queued.removeAll()

    let manager = try XCTUnwrap(surface.textView.undoManager)
    manager.groupsByEvent = false
    let middle = (storage.string as NSString).range(
      of: "prose", range: NSRange(location: storage.length / 2, length: storage.length / 2)
    ).location
    manager.beginUndoGrouping()
    surface.textView.setSelectedRange(NSRange(location: middle, length: 0))
    surface.textView.insertText("typed 🙂 ", replacementRange: NSRange(location: middle, length: 0))
    manager.endUndoGrouping()

    content.visibleRangeProvider = { NSRange(location: 0, length: 2_000) }
    content.rethemeChunkTimeBudget = 0
    content.tokens = PensieveTheme.ink.tokens
    pump(content, ticks: 4)
    XCTAssertTrue(content.isRethemeSweepInFlight, "precondition: undo lands mid-sweep")
    manager.undo()
    pump(content)

    XCTAssertEqual(storage.string, original)
    assertSameAttributesAsAFreshSweep(storage, skin: .ink)
  }
}
