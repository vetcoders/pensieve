import AppKit

// NSTextContentStorage predates actor annotations. This subclass confines all
// mutable highlighting state to MainActor and checks its legacy processEditing
// callback with assumeIsolated; no background task may drive TextKit editing.
@MainActor
final class MarkdownTextStorage: NSTextContentStorage {
  let highlighter = SyntaxHighlighter()
  let codeBlockHighlighter = CodeBlockHighlighter()
  private var highlightWorkItem: DispatchWorkItem?
  private var pendingHighlightRange: NSRange?
  private var pendingRequiresFullRefresh = false
  private var lastProcessedString = ""

  /// Delay before a scheduled highlight pass runs. Shared by the typing debounce
  /// and the deferred retheme pass so the two can never drift apart. It must be a
  /// TIMER, not a bare `main.async`: a block enqueued on the main queue is drained
  /// in the same run-loop iteration that queued it, i.e. before Core Animation
  /// commits the frame — which would put the full pass back in front of the
  /// repaint it is supposed to follow.
  private static let highlightRefreshDelay: DispatchTimeInterval = .milliseconds(70)

  /// Character range the operator is actually looking at, supplied by the host
  /// surface. Injected rather than read out of layout in here so the storage
  /// keeps no view dependency and the viewport-first retheme is provable
  /// headless. `nil` means "layout has not established a viewport yet" (the
  /// launch ordering, where the surface is themed before it has a window), and
  /// then a retheme falls back to the plain synchronous full pass.
  var visibleRangeProvider: (() -> NSRange?)?

  /// Fired once a DEFERRED retheme's full-document pass has run. A full refresh
  /// strips `.backgroundColor` document-wide, which is where the find-match
  /// washes live; with the pass deferred it lands AFTER `applyTheme` already
  /// repainted them, so the surface needs a second chance to put them back.
  var onRethemeCompleted: (() -> Void)?

  /// Fired after a SCOPED pass repaints `range`, with the range it painted.
  ///
  /// A scoped pass runs `resetBaseAttributes` over its range, which strips
  /// `.backgroundColor` — the attribute the find-match washes live in. The
  /// deferred sweep starts at offset 0 and walks the document one chunk per
  /// frame, so a find session with matches near the TOP lost its washes on the
  /// first chunk and, with `onRethemeCompleted` as the only signal, got them
  /// back only after the LAST one. On a large document that is the whole length
  /// of the sweep with the matches invisible.
  ///
  /// Scoped, so the surface repaints only the matches the pass actually touched
  /// rather than the whole cached set on every chunk.
  var onHighlightingRepainted: ((NSRange) -> Void)?

  /// Fired after every CHARACTER edit, with the lowest offset the edit touched
  /// and the change in length.
  ///
  /// For consumers holding offset-keyed caches. The caret→line resolver keys an
  /// anchor on it: text below the reported offset is untouched, so an anchor at
  /// or before it survives, and only one further back has to be thrown away.
  /// Attribute-only edits do not fire it — a repaint moves no text.
  var onCharactersEdited: ((_ location: Int, _ delta: Int) -> Void)?

  /// Full-document refresh passes performed so far. Exposed so the perf pins can
  /// prove what the timings say: a skin switch on a large document must not run
  /// one synchronously, and a burst of switches must collapse into ONE.
  private(set) var fullRefreshCount = 0

  // MARK: - Deferred retheme sweep

  /// Next character offset the deferred sweep still has to paint, or `nil` when
  /// no sweep is in flight.
  private var rethemeSweepCursor: Int?
  private var rethemeWorkItem: DispatchWorkItem?

  /// Rolling estimate of what a reset + both highlighters cost per character,
  /// used to size the next chunk from a TIME budget rather than a fixed
  /// character count. Seeded from the measured debug figure and then replaced by
  /// real measurements, because a release build is several times faster and a
  /// chunk frozen at the debug size would make the sweep needlessly long there.
  private var rethemeSecondsPerCharacter = MarkdownTextStorage.seedSecondsPerCharacter

  /// Chunks completed in the current (or most recent) sweep, and the longest any
  /// single chunk held the main thread. Both exist for the perf pins: the whole
  /// point of chunking is that no single chunk blocks longer than a frame.
  private(set) var rethemeChunkCount = 0
  private(set) var longestRethemeChunkDuration: TimeInterval = 0

  /// Longest RANGE any single chunk painted. The duration above is the property
  /// that matters but it is a wall-clock measurement on a shared machine; this
  /// is the same contract stated deterministically, and it is what a fenced
  /// block used to blow open — the expansion could hand one chunk the entire
  /// block however big it was.
  private(set) var longestRethemeChunkLength = 0

  /// Longest RANGE any single synchronous highlight pass painted, chunked or
  /// not — the reset, the markdown regexes and the fenced-code rules all run
  /// over exactly this range, so it is the whole cost of one run-loop turn
  /// expressed in the one unit that does not vary with the machine.
  ///
  /// `longestRethemeChunkLength` above only sees the deferred SWEEP. A pass that
  /// never entered the sweep — the debounced full refresh a fence-touching edit
  /// schedules — is invisible to it, which is exactly how an unbounded
  /// whole-document pass survived next to a chunking pin that was green.
  private(set) var longestSynchronousHighlightLength = 0

  /// Whether a sweep still has ranges to paint. Exposed so a pin can land an
  /// edit at a moment that is provably MID-sweep instead of guessing a delay.
  var isRethemeSweepInFlight: Bool { rethemeSweepCursor != nil || !clearingSteps.isEmpty }

  // MARK: Clearing phase of the sweep

  /// Work the sweep does BEFORE it paints, in order: strip the old colouring
  /// off a range back to front, or paint the viewport. See `startRethemeSweep`.
  enum SweepStep: Equatable {
    case clear(NSRange)
    case paintViewport(NSRange)
  }

  /// Pending clearing-phase steps; empty once the painting phase runs.
  private(set) var clearingSteps: [SweepStep] = []

  /// Everything from this offset to the end of the document carries no old
  /// colouring any more (it is cleared, or already painted). Painting at or
  /// after it is cheap; `nil` when nothing has been cleared yet.
  private var clearedFrom: Int?

  /// The last viewport painted ahead of the sweep, so a still viewport is not
  /// repainted on every tick.
  private var lastViewportPaint: NSRange?

  /// Characters one clearing step strips. Back to front, every run behind the
  /// block is already a single cleared run, so a block costs its own runs only:
  /// measured linear, 0.4 s for a coloured 3 MB debug document in total, where
  /// the same strip done front to back took 18 s.
  static let clearingBlockLength = 4_096

  /// Pins only: when set, every scoped repaint counts the attribute runs that
  /// lie AFTER the range it paints (capped at `tailRunCountCap`) into
  /// `mostRunsBehindAPaint`.
  ///
  /// That count, not the length of the range, is what a repaint costs on a
  /// coloured document: `NSTextStorage` keeps its runs in one contiguous array,
  /// and every attribute change that splits or merges a run moves the whole rest
  /// of it. A chunk of 2048 characters measured 0.6 ms at the end of a coloured
  /// 3 MB document and 30 ms at its start. The count is off in production
  /// because it is itself a walk over those runs.
  var measuresRunsBehindPaints = false
  private(set) var mostRunsBehindAPaint = 0
  static let tailRunCountCap = 5_000

  /// Wall time one chunk of the deferred sweep may spend on the main thread.
  ///
  /// Settable so the pins can force a many-chunk sweep without a megabyte
  /// fixture; production always uses the default. One 60 Hz frame is the budget
  /// because the chunk rides a frame: anything longer and the sweep is back to
  /// being a visible stall, just a smaller one.
  var rethemeChunkTimeBudget: TimeInterval = MarkdownTextStorage.defaultRethemeChunkTimeBudget

  static let defaultRethemeChunkTimeBudget: TimeInterval = 1.0 / 60.0

  /// How the next chunk of a deferred sweep gets onto the main thread, and after
  /// how long. Production always uses the timer below — see
  /// `scheduleNextRethemeChunk` for why it may not be a bare `main.async`.
  ///
  /// Injected the way `DocumentWindowRegistry` injects its launcher sweep, so a
  /// pin can DRIVE the sweep instead of waiting it out. A sweep is one timer per
  /// chunk and a big document is hundreds of chunks, so waiting on the real
  /// timers puts seconds of pure delay in front of an expectation — and an
  /// expectation with a fixed timeout around a hardware-dependent duration is a
  /// bet on how fast the machine is, not a pin. It also lets a pin read back the
  /// DELAY the storage asked for, which is the deterministic form of "the first
  /// chunk rides the frame budget, not the typing debounce".
  var scheduleRethemeChunk: (TimeInterval, DispatchWorkItem) -> Void =
    MarkdownTextStorage.timerRethemeChunkScheduler

  /// The production scheduler, named so a pin that swaps it can put it back.
  static let timerRethemeChunkScheduler: @Sendable (TimeInterval, DispatchWorkItem) -> Void = {
    delay, work in
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Measured on the running app: ~0.7 µs per character for a full reset + both
  /// highlighters in a debug build (860 ms for a 1.27 MB draft).
  static let seedSecondsPerCharacter: TimeInterval = 0.7e-6

  /// Chunk-length guard rails. The floor stops a pathological measurement from
  /// degenerating into a per-character crawl that would never finish; the
  /// ceiling stops one from swallowing the whole document and re-creating the
  /// single blocking pass this replaced.
  static let minimumRethemeChunkLength = 2_048
  static let maximumRethemeChunkLength = 262_144

  /// Cached, document-order list of every ``` fence line's `NSRange`.
  ///
  /// Whether a line sits inside a fenced code block depends on the PARITY of
  /// fences counted from the start of the document, so `codeBlockAwareRange`
  /// needs the full fence set — but recomputing it on every keystroke is the
  /// O(document-length) scan that caused per-keystroke typing lag. The set only
  /// changes when an edit touches a fence line, which the `requiresFullRefresh`
  /// path already detects, so we rebuild the cache there and reuse it for plain
  /// keystrokes. `nil` means "stale / not yet built" — rebuild on next use.
  private var fenceLineRangesCache: FenceLineIndex?

  /// Whether the fence cache is currently warm. Exposed so a pin can tell
  /// "rebased" from "dropped": both leave the colours right, but dropping puts
  /// the O(document) rescan back on every keystroke.
  var hasCachedFenceLineRanges: Bool { fenceLineRangesCache != nil }

  /// The cached fence lines as they stand now, for pins that compare them with a
  /// fresh scan. `nil` when the cache is cold. O(fences); pins only.
  var cachedFenceLineRanges: [NSRange]? {
    guard let cache = fenceLineRangesCache else { return nil }
    let textLength = textStorage?.length ?? 0
    return (0..<cache.count).map { cache.range(at: $0, textLength: textLength) }
  }

  /// Document-order fence lines with ONE pending shift: every entry from
  /// `shiftedFrom` on reads `shiftDelta` further along than it is stored.
  ///
  /// Typing in one place moves the same suffix of fences keystroke after
  /// keystroke, so that suffix's shift is accumulated here in O(log fences)
  /// instead of rewritten entry by entry. Only an edit that lands in front of a
  /// DIFFERENT suffix folds the pending shift into the stored entries — once
  /// per caret move across a fence, not once per keystroke.
  struct FenceLineIndex {
    private(set) var stored: [NSRange]
    private(set) var shiftedFrom: Int
    private(set) var shiftDelta: Int

    init(_ ranges: [NSRange]) {
      stored = ranges
      shiftedFrom = ranges.count
      shiftDelta = 0
    }

    var count: Int { stored.count }

    func location(at index: Int) -> Int {
      stored[index].location + (index >= shiftedFrom ? shiftDelta : 0)
    }

    /// The fence at `index`, clamped into the current text the way an eager
    /// rebase clamped it.
    func range(at index: Int, textLength: Int) -> NSRange {
      let location = min(max(0, location(at: index)), textLength)
      let length = min(max(0, stored[index].length), textLength - location)
      return NSRange(location: location, length: length)
    }

    /// Index of the first fence whose current `location` is `>= target`.
    func lowerBound(of target: Int) -> Int {
      var low = 0
      var high = stored.count
      while low < high {
        let mid = (low + high) / 2
        if location(at: mid) < target {
          low = mid + 1
        } else {
          high = mid
        }
      }
      return low
    }

    /// Moves every fence at or after `editLocation` by `delta`. Returns how many
    /// stored entries had to be rewritten to do it.
    mutating func shift(from editLocation: Int, by delta: Int) -> Int {
      guard delta != 0, !stored.isEmpty else { return 0 }
      let first = lowerBound(of: editLocation)
      guard first < stored.count else { return 0 }
      if shiftDelta == 0 || first == shiftedFrom {
        shiftedFrom = shiftDelta == 0 ? first : shiftedFrom
        shiftDelta += delta
        return 0
      }
      // Fold the pending shift in WITHOUT clamping. Those offsets are still in
      // the text as it was before THIS edit, so clamping them to the length after
      // it (a long deletion in front of them) would pin them to the wrong place
      // before this edit's own shift is applied. Clamping happens on read.
      let rewritten = stored.count - shiftedFrom
      for index in shiftedFrom..<stored.count {
        stored[index].location += shiftDelta
      }
      shiftedFrom = first
      shiftDelta = delta
      return rewritten
    }
  }

  /// Cached fence entries that edits have had to rewrite, summed over this
  /// storage's life. The cost of keeping the cache in step with typing, stated
  /// as work rather than time, so a pin can tell O(1) per keystroke from
  /// O(fences in the document) per keystroke on any machine.
  private(set) var rebasedFenceEntryCount = 0

  var syntaxHighlightingEnabled: Bool = true {
    didSet {
      refreshHighlighting()
    }
  }

  var fontSize: CGFloat = 14 {
    didSet {
      highlighter.baseFontSize = fontSize
      codeBlockHighlighter.baseFontSize = fontSize
      refreshHighlighting()
    }
  }

  /// Active theme tokens for the source panel. Forwarded to BOTH highlighters —
  /// the markdown one and the fenced-code one — before the full refresh, so
  /// every already-typed range (prose and code alike) picks up the new colours
  /// in the same pass. Pushing tokens after the refresh would leave fenced code
  /// on the previous skin until the next edit.
  var tokens: ThemeTokens = PensieveTheme.default.tokens {
    didSet {
      highlighter.tokens = tokens
      codeBlockHighlighter.tokens = tokens
      rethemeHighlighting()
    }
  }

  /// Documents at or below this length re-colour in ONE synchronous pass. A full
  /// reset + both highlighters measured ~0.7 µs per character in a debug build
  /// (860 ms for a 1.27 MB draft), so 20 000 characters is roughly a single
  /// 60 Hz frame: below it deferring buys no repaint and only adds a hop.
  static let synchronousRethemeCharacterBudget = 20_000

  /// Re-colours the document for a newly applied palette.
  ///
  /// A live skin switch used to call `refreshHighlighting()` — reset the base
  /// attributes and re-run BOTH highlighters over the WHOLE document,
  /// synchronously on the main thread. Measured on the running app that is
  /// 860 ms for a 1.27 MB draft, so the source pane's pixels trailed the click by
  /// seconds while the preview, a `WKWebView` rendered out of process, repainted
  /// at once. That asymmetry is the whole "preview switches, source stays on the
  /// old skin" report; clicking through skins queued one such pass per click and
  /// stacked them into 3.5–4.5 s.
  ///
  /// So: repaint what is on screen now, defer the rest. The viewport is widened
  /// to whole paragraphs and to any code block it touches — the same context the
  /// full pass would give it, so the visible text is not coloured as prose for
  /// the duration of the deferral — and re-highlighted inline. The rest of the
  /// document is then swept in frame-sized chunks.
  private func rethemeHighlighting() {
    guard let textStorage = textStorage else { return }
    let string = textStorage.string as NSString
    guard string.length > Self.synchronousRethemeCharacterBudget else {
      refreshHighlighting()
      return
    }
    // No fallback viewport on this path, on purpose: a retheme with no
    // established viewport is a surface that is themed before it is hosted, and
    // there is nothing on screen to prioritise — the plain synchronous pass is
    // both correct and cheap there.
    beginViewportFirstHighlighting(fallbackViewport: nil)
  }

  /// Re-colours after the document's text was replaced WHOLESALE — an open, an
  /// external reload, a rewrite that swaps the entire buffer.
  ///
  /// The same fix as the retheme, applied to the other pass that used to run the
  /// whole document synchronously. On a large document that pass IS the freeze:
  /// at the measured ~0.7 µs per character a megabyte is ~0.7 s on the main
  /// thread, landing in the same run-loop turn as the wholesale
  /// `replaceCharacters` and the first preview parse. The retheme path had
  /// already been cut into a synchronous viewport repaint plus a chunked
  /// background sweep and was wired only to skin switches; the load path called
  /// the full pass unconditionally, which is the gap this closes.
  ///
  /// Two differences from a retheme, both forced by WHEN this runs. The size gate
  /// is `LargeDocument`, not the 20 000-character retheme budget, so an ordinary
  /// document's open is byte-for-byte the pass it always was. And there IS a
  /// fallback viewport: at load time layout has usually not established one yet,
  /// and the honest answer for a file that is about to be shown from the top is
  /// the head of the document.
  func refreshHighlightingAfterFullTextReplacement() {
    guard let textStorage = textStorage else { return }
    let length = (textStorage.string as NSString).length
    guard LargeDocument.isLarge(length) else {
      refreshHighlighting()
      return
    }
    beginViewportFirstHighlighting(
      fallbackViewport: NSRange(
        location: 0, length: min(length, Self.synchronousRethemeCharacterBudget)))
  }

  /// Repaint what is on screen now, sweep the rest in frame-sized chunks.
  ///
  /// `fallbackViewport` is what to treat as "on screen" when layout has not
  /// established a viewport; `nil` means "there is no honest answer — fall back
  /// to the plain synchronous full pass".
  private func beginViewportFirstHighlighting(fallbackViewport: NSRange?) {
    guard let textStorage = textStorage else { return }
    let string = textStorage.string as NSString
    let laidOut = visibleRangeProvider?().map { clampedRange($0, textLength: string.length) }
    let viewportRange =
      (laidOut?.length ?? 0) > 0
      ? laidOut
      : fallbackViewport.map { clampedRange($0, textLength: string.length) }

    guard let viewportRange, viewportRange.length > 0 else {
      refreshHighlighting()
      return
    }

    // The sweep will cover every pending edit. Absorb its debounce just as a
    // synchronous full refresh does; otherwise a plain-document load queues
    // an unbounded scoped repaint behind this viewport-first pass.
    highlightWorkItem?.cancel()
    highlightWorkItem = nil
    pendingHighlightRange = nil
    pendingRequiresFullRefresh = false

    let scope = codeBlockAwareScope(
      for: scopedHighlightRange(for: viewportRange, in: string))
    startRethemeSweep(viewport: scope.range)
  }

  /// Starts (or restarts) the deferred sweep that carries the new palette across
  /// the rest of the document.
  ///
  /// The first cut of this fix queued ONE full-document pass behind the viewport
  /// repaint. That removed the stall from in front of the repaint but not from
  /// the main thread: measured on the running app, `applyTheme` fell from 860 ms
  /// to 150 ms, yet the remaining ~700 ms still landed as a single block one
  /// timer tick later, and click→pixels only came down from 3.5–4.5 s to 2.2 s.
  ///
  /// So the pass is cut into chunks sized from a TIME budget — one frame — and
  /// each chunk rides its own timer, yielding the main thread in between. The
  /// document is painted front to back; the viewport region is re-covered on the
  /// way past, which is wasted work but never a wrong colour, and it keeps the
  /// cursor arithmetic to a single monotonic offset.
  ///
  /// Chunking alone did not bound a chunk on a document that is ALREADY
  /// coloured — a skin switch after the open, the debounce after a fence edit.
  /// `NSTextStorage` keeps attribute runs in one contiguous array and every
  /// change that splits or merges a run moves all the runs behind it, so a chunk
  /// painted in front of the old colouring cost in proportion to the document:
  /// 2048 characters took 4.7 ms on a coloured 600 KB note and 22–87 ms on 3 MB.
  /// The sweep therefore first CLEARS the old colouring, back to front so every
  /// block has an already-cleared tail, leaving the viewport untouched; paints
  /// the viewport as soon as the text after it is cleared; clears the text before
  /// it; and only then paints front to back, always against a cleared tail.
  /// Text off screen shows the new skin's base style, not the old skin's colours,
  /// until the sweep reaches it. Ranges that carry a single run already (a fresh
  /// open) need no clearing, so the open path paints its viewport at once, as
  /// before. Clearing as much of the text after the viewport as one budget allows
  /// happens inline, so an ordinary document still repaints its viewport in the
  /// same turn.
  ///
  /// Restarting cancels whatever is in flight, so a burst of skin switches
  /// leaves exactly one sweep — the coalescing the previous cut got from
  /// cancelling its single work item.
  private func startRethemeSweep(viewport: NSRange) {
    rethemeWorkItem?.cancel()
    rethemeWorkItem = nil
    rethemeSweepCursor = nil
    clearingSteps = []
    clearedFrom = nil
    lastViewportPaint = nil
    rethemeChunkCount = 0
    longestRethemeChunkDuration = 0
    longestRethemeChunkLength = 0
    guard let textStorage = textStorage else { return }

    let length = textStorage.length
    let hole = clampedRange(viewport, textLength: length)
    let before = NSRange(location: 0, length: hole.location)
    var after = NSRange(location: NSMaxRange(hole), length: length - NSMaxRange(hole))

    if carriesOneRun(after, in: textStorage) {
      after.length = 0
      clearedFrom = NSMaxRange(hole)
    } else {
      let started = Date()
      while after.length > 0, Date().timeIntervalSince(started) < rethemeChunkTimeBudget {
        after = clearLastBlock(of: after, in: textStorage)
      }
    }
    if after.length == 0 {
      paintViewport(hole)
    } else {
      clearingSteps = [.clear(after), .paintViewport(hole)]
    }
    if !carriesOneRun(before, in: textStorage) {
      clearingSteps.append(.clear(before))
    }
    if clearingSteps.isEmpty {
      rethemeSweepCursor = 0
    }
    scheduleNextRethemeChunk()
  }

  /// Whether `range` is a single attribute run — nothing to clear. Stops at the
  /// first run boundary, so it is cheap either way.
  private func carriesOneRun(_ range: NSRange, in textStorage: NSTextStorage) -> Bool {
    guard range.length > 0 else { return true }
    var run = NSRange()
    _ = textStorage.attributes(at: range.location, longestEffectiveRange: &run, in: range)
    return NSMaxRange(run) >= NSMaxRange(range)
  }

  /// Strips the old colouring off the last block of `range`; returns the rest.
  private func clearLastBlock(of range: NSRange, in textStorage: NSTextStorage) -> NSRange {
    let range = clampedRange(range, textLength: textStorage.length)
    guard range.length > 0 else { return range }
    let start = max(range.location, NSMaxRange(range) - Self.clearingBlockLength)
    let block = NSRange(location: start, length: NSMaxRange(range) - start)
    textStorage.beginEditing()
    highlighter.resetBaseAttributes(textStorage, range: block)
    textStorage.endEditing()
    clearedFrom = min(clearedFrom ?? start, start)
    return NSRange(location: range.location, length: start - range.location)
  }

  private func paintViewport(_ range: NSRange) {
    let scope = codeBlockAwareScope(for: range)
    refreshHighlighting(in: scope)
    lastViewportPaint = scope.range
    if let cleared = clearedFrom, cleared <= NSMaxRange(scope.range) {
      clearedFrom = min(cleared, scope.range.location)
    } else if clearedFrom == nil, NSMaxRange(scope.range) >= (textStorage?.length ?? 0) {
      clearedFrom = scope.range.location
    }
  }

  /// One clearing-phase step: a block of a `.clear`, or the viewport paint.
  private func advanceClearing(in textStorage: NSTextStorage) {
    guard let step = clearingSteps.first else { return }
    switch step {
    case .clear(let range):
      let rest = clearLastBlock(of: range, in: textStorage)
      if rest.length == 0 {
        clearingSteps.removeFirst()
      } else {
        clearingSteps[0] = .clear(rest)
      }
    case .paintViewport(let range):
      clearingSteps.removeFirst()
      paintViewport(clampedRange(range, textLength: textStorage.length))
    }
  }

  /// Paints what is on screen now when that is cheap: during the painting phase
  /// anywhere not painted yet, during clearing only in the already-cleared tail.
  /// This is what gives a scroll in the middle of a sweep its priority.
  private func paintVisibleIfCheap(in textStorage: NSTextStorage) {
    guard let visible = visibleRangeProvider?() else { return }
    let length = textStorage.length
    let range = clampedRange(visible, textLength: length)
    guard range.length > 0 else { return }
    if let last = lastViewportPaint, NSIntersectionRange(last, range) == range { return }
    if let cursor = rethemeSweepCursor, NSMaxRange(range) <= cursor { return }
    if !clearingSteps.isEmpty {
      guard let cleared = clearedFrom, range.location >= cleared else { return }
    }
    let string = textStorage.string as NSString
    paintViewport(scopedHighlightRange(for: range, in: string))
  }

  private func cancelRethemeSweep() {
    rethemeWorkItem?.cancel()
    rethemeWorkItem = nil
    rethemeSweepCursor = nil
    clearingSteps = []
    clearedFrom = nil
    lastViewportPaint = nil
  }

  /// A chunk is scheduled on a TIMER, never `main.async`. Blocks enqueued on the
  /// main queue drain within the run-loop iteration that queued them, so a chain
  /// of `async` chunks would run back-to-back inside one iteration and add up to
  /// exactly the single blocking pass this replaced. The delay is the chunk
  /// budget itself: long enough to let the frame the previous chunk dirtied
  /// actually composite, short enough that the sweep is not idling.
  ///
  /// The FIRST chunk uses the same delay rather than the 70 ms typing debounce.
  /// It costs nothing perceptually — the viewport was already repainted
  /// synchronously — and it shortens the tail, which is what the operator hits
  /// when scrolling right after a switch.
  private func scheduleNextRethemeChunk() {
    let workItem = DispatchWorkItem { [weak self] in
      self?.applyNextRethemeChunk()
    }
    rethemeWorkItem = workItem
    scheduleRethemeChunk(rethemeChunkTimeBudget, workItem)
  }

  private func applyNextRethemeChunk() {
    rethemeWorkItem = nil
    guard let textStorage = textStorage else {
      cancelRethemeSweep()
      return
    }
    if !clearingSteps.isEmpty {
      let started = Date()
      repeat {
        advanceClearing(in: textStorage)
      } while !clearingSteps.isEmpty && Date().timeIntervalSince(started) < rethemeChunkTimeBudget
      paintVisibleIfCheap(in: textStorage)
      longestRethemeChunkDuration = max(
        longestRethemeChunkDuration, Date().timeIntervalSince(started))
      if clearingSteps.isEmpty {
        rethemeSweepCursor = 0
      }
      scheduleNextRethemeChunk()
      return
    }
    guard let cursor = rethemeSweepCursor else { return }
    paintVisibleIfCheap(in: textStorage)

    let string = textStorage.string as NSString
    guard cursor < string.length else {
      finishRethemeSweep()
      return
    }

    // Clamped against the CURRENT length on every turn: the document can shrink
    // between chunks (an undo, a delete, an external reload), and a cursor
    // captured before that must not index past the end.
    let planned = clampedRange(
      NSRange(location: cursor, length: plannedRethemeChunkLength()),
      textLength: string.length)
    let scope = codeBlockAwareScope(for: scopedHighlightRange(for: planned, in: string))
    let chunk = scope.range

    let started = Date()
    refreshHighlighting(in: scope)
    let elapsed = Date().timeIntervalSince(started)

    rethemeChunkCount += 1
    longestRethemeChunkDuration = max(longestRethemeChunkDuration, elapsed)
    longestRethemeChunkLength = max(longestRethemeChunkLength, chunk.length)
    if chunk.length > 0 {
      // Smoothed, so one noisy sample (a chunk that happened to straddle a big
      // fenced block) cannot halve or double every chunk that follows.
      rethemeSecondsPerCharacter =
        (rethemeSecondsPerCharacter + elapsed / Double(chunk.length)) / 2
    }

    // `codeBlockAwareRange` can widen BACKWARDS to swallow a block that opened
    // before the cursor, so the end of the painted chunk is the only honest next
    // cursor — and it must still advance, or a degenerate range would spin.
    let next = max(NSMaxRange(chunk), cursor + 1)
    if next >= string.length {
      finishRethemeSweep()
    } else {
      rethemeSweepCursor = next
      scheduleNextRethemeChunk()
    }
  }

  /// Chunk length that should fit the budget at the currently measured cost.
  private func plannedRethemeChunkLength() -> Int {
    let perCharacter = max(rethemeSecondsPerCharacter, 1e-9)
    let estimate = Int(rethemeChunkTimeBudget / perCharacter)
    return min(max(estimate, Self.minimumRethemeChunkLength), Self.maximumRethemeChunkLength)
  }

  /// Completion fires ONCE, after the last chunk — the find washes are repainted
  /// from here, and repainting them while the sweep still had ranges to strip
  /// would just erase them again.
  private func finishRethemeSweep() {
    cancelRethemeSweep()
    onRethemeCompleted?()
  }

  /// The source panel's base face for the active tokens and font size. Every
  /// surface that paints its own text (the text view, its typing attributes, the
  /// autocomplete ghost) reads it from here, so nothing can end up in a
  /// different family than the highlighter's own base attributes.
  var baseFont: NSFont {
    highlighter.baseFont
  }

  nonisolated override func processEditing(
    for textStorage: NSTextStorage, edited editMask: NSTextStorageEditActions,
    range newCharRange: NSRange, changeInLength delta: Int,
    invalidatedRange invalidatedCharRange: NSRange
  ) {

    super.processEditing(
      for: textStorage, edited: editMask, range: newCharRange, changeInLength: delta,
      invalidatedRange: invalidatedCharRange)

    // TextKit invokes this override on the UI thread; keep its legacy
    // nonisolated entry point and assert that boundary before touching UI state.
    let editedString = textStorage.string
    let editedCharacters = editMask.contains(.editedCharacters)
    // NSTextContentStorage's nonisolated Objective-C override cannot express this UI-only
    // subclass contract. This local alias is consumed synchronously by the checked actor
    // entry below; it is never stored, sent to a task, or exposed as Sendable.
    nonisolated(unsafe) let uiStorage = self
    MainActor.assumeIsolated {
      uiStorage.processUIEdit(
        editedString: editedString, editedCharacters: editedCharacters,
        newCharRange: newCharRange, delta: delta)
    }
  }

  private func processUIEdit(
    editedString: String, editedCharacters: Bool, newCharRange: NSRange,
    delta: Int
  ) {
    if editedCharacters {
      let oldString = lastProcessedString as NSString
      let newString = editedString as NSString
      // TextKit's invalidated range includes attribute fixing beyond the edit.
      // Treating that as changed Markdown can reach a neighbouring fence and
      // repaint the entire document on each character or soft line break.
      // Only the character edit determines syntax and offset-cache changes.
      let editedRange = clampedRange(newCharRange, textLength: newString.length)
      let scopedRange = scopedHighlightRange(for: editedRange, in: newString)
      let requiresFullRefresh = editTouchesFence(
        oldString: oldString,
        newString: newString,
        newCharRange: newCharRange,
        delta: delta
      )

      scheduleHighlightingRefresh(
        for: scopedRange,
        editedRange: editedRange,
        delta: delta,
        requiresFullRefresh: requiresFullRefresh
      )
      lastProcessedString = editedString
      onCharactersEdited?(editedRange.location, delta)
    }
  }

  private func scheduleHighlightingRefresh(
    for scopedRange: NSRange,
    editedRange: NSRange,
    delta: Int,
    requiresFullRefresh: Bool
  ) {
    highlightWorkItem?.cancel()
    // The document moved under an in-flight retheme sweep. Everything BEFORE the
    // cursor already carries the new palette, so the sweep is rebased rather
    // than restarted: an edit ahead of the cursor shifts every remaining offset
    // by `delta`, and restarting from zero on each keystroke would let continuous
    // typing starve the sweep and leave the tail of a big document on the old
    // skin indefinitely. The edited range itself is repainted by this very pass,
    // so no range is left behind either way.
    if let cursor = rethemeSweepCursor {
      let rebased = editedRange.location <= cursor ? max(0, cursor + delta) : cursor
      rethemeSweepCursor = min(rebased, textStorage?.length ?? rebased)
    }
    // The clearing phase holds offsets too; they move with the text the same way.
    rebaseClearingState(editedRange: editedRange, delta: delta)
    if requiresFullRefresh {
      pendingRequiresFullRefresh = true
      pendingHighlightRange = nil
      // A fence line was touched/created/deleted, so the cached fence set is
      // stale. Drop it; it rebuilds lazily on the next `codeBlockAwareScope`.
      fenceLineRangesCache = nil
    } else {
      // The fence set did not CHANGE, but a length-changing edit moved where it
      // lives. The sweep cursor right above is rebased for exactly this reason
      // and the cache was not, so every offset in it stayed short by `delta`
      // forever: the expansion then started mid-code or stopped before the real
      // closing fence, `CodeBlockHighlighter` found no complete block, and the
      // code kept the prose reset.
      //
      // Rebased rather than dropped. Dropping on every length-changing edit
      // reinstates the O(document) fence rescan per keystroke that the cache
      // exists to prevent.
      rebaseFenceLineRangesCache(editedRange: editedRange, delta: delta)
    }
    if !requiresFullRefresh, !pendingRequiresFullRefresh {
      adjustPendingHighlightRange(
        for: editedRange,
        delta: delta,
        textLength: textStorage?.length ?? 0
      )
      // The fenced-block expansion is deferred to the apply, not folded in
      // here: it is bounded by the chunk ceiling, and a ceiling applied to each
      // of a burst of keystrokes and then unioned would not be a ceiling.
      pendingHighlightRange =
        pendingHighlightRange.map { NSUnionRange($0, scopedRange) } ?? scopedRange
    }

    let workItem = DispatchWorkItem { [weak self] in
      self?.applyScheduledHighlightingRefresh()
    }
    highlightWorkItem = workItem
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.highlightRefreshDelay, execute: workItem)
  }

  private func rebaseClearingState(editedRange: NSRange, delta: Int) {
    guard delta != 0 else { return }
    let textLength = textStorage?.length ?? 0
    func moved(_ range: NSRange) -> NSRange {
      var range = range
      if editedRange.location <= range.location {
        range.location = max(0, range.location + delta)
      } else if editedRange.location < NSMaxRange(range) {
        range.length = max(0, range.length + delta)
      }
      return clampedRange(range, textLength: textLength)
    }
    clearingSteps = clearingSteps.map { step in
      switch step {
      case .clear(let range): return .clear(moved(range))
      case .paintViewport(let range): return .paintViewport(moved(range))
      }
    }
    if let cleared = clearedFrom, editedRange.location <= cleared {
      clearedFrom = min(max(0, cleared + delta), textLength)
    }
    lastViewportPaint = lastViewportPaint.map(moved)
  }

  /// Shifts every cached fence line that sits AFTER the edit by `delta`.
  ///
  /// Only reached when `editTouchesFence` said no, which is a stronger statement
  /// than it looks: that check covers the whole paragraph range around the edit,
  /// so no cached fence can STRADDLE `editedRange`. Every fence is therefore
  /// wholly before it (unmoved) or wholly after it (shifted), and the single
  /// comparison below classifies both correctly.
  ///
  /// The shift itself is deferred (see `FenceLineIndex`): rewriting every fence
  /// after the caret on each keystroke made typing cost O(fences in the
  /// document) per character.
  private func rebaseFenceLineRangesCache(editedRange: NSRange, delta: Int) {
    guard delta != 0, var cached = fenceLineRangesCache else { return }
    rebasedFenceEntryCount += cached.shift(from: editedRange.location, by: delta)
    fenceLineRangesCache = cached
  }

  private func applyScheduledHighlightingRefresh() {
    guard !pendingRequiresFullRefresh else {
      applyDeferredFullRefresh()
      return
    }

    guard let scopedRange = pendingHighlightRange else {
      highlightWorkItem = nil
      return
    }

    pendingHighlightRange = nil
    highlightWorkItem = nil
    refreshHighlighting(in: codeBlockAwareScope(for: scopedRange))
  }

  /// The debounced pass an edit that TOUCHED A FENCE schedules, with the cost
  /// bound the retheme and the load path already had.
  ///
  /// This leg used to be a bare `refreshHighlighting()`: reset, twelve markdown
  /// regexes and the fence regex over the WHOLE document, synchronously, in the
  /// one run-loop turn the debounce timer fires on. Two independent samples of
  /// the shipped app (build 617, 17 MB markdown extract) caught the main thread
  /// inside exactly this call — 2437/2437 samples in
  /// `CodeBlockHighlighter.highlight(_:range:)` on the open, 2410/2410 in
  /// `SyntaxHighlighter.applyMarkdownAttributes` on the restore — with the
  /// neighbouring samples idle. The chunked sweep beside it was working; this
  /// pass simply never entered it.
  ///
  /// It reaches an ordinary open, too, not just typing: the wholesale
  /// `replaceCharacters` that applies a loaded file runs through `processEditing`
  /// and reports a fence-touching edit, so the very call that
  /// `refreshHighlightingAfterFullTextReplacement` was written to keep off the
  /// main thread was re-queued 70 ms behind it by the debounce.
  ///
  /// So: past `LargeDocument.sizeBudget` this becomes the same viewport-first
  /// repaint plus chunked sweep the other two large-document paths use — every
  /// kind of work the pass does is bounded by the chunk, because it is the SAME
  /// scoped pass. Below the gate it stays byte-for-byte the synchronous full
  /// refresh it always was, which is every ordinary note.
  private func applyDeferredFullRefresh() {
    guard let textStorage = textStorage else {
      refreshHighlighting()
      return
    }
    let length = (textStorage.string as NSString).length
    guard LargeDocument.isLarge(length) else {
      refreshHighlighting()
      return
    }

    // Cleared here rather than by the pass, because the pass being taken is the
    // scoped one — leaving the flag set would make the next keystroke schedule
    // another whole-document refresh for an edit that no longer needs one.
    pendingRequiresFullRefresh = false
    pendingHighlightRange = nil
    highlightWorkItem = nil
    // Same fallback as the load path, and for the same reason: a debounced pass
    // can land before layout has established a viewport, and the honest answer
    // for a document that has not been scrolled is its head.
    beginViewportFirstHighlighting(
      fallbackViewport: NSRange(
        location: 0, length: min(length, Self.synchronousRethemeCharacterBudget)))
  }

  func refreshHighlighting() {
    highlightWorkItem?.cancel()
    highlightWorkItem = nil
    pendingHighlightRange = nil
    pendingRequiresFullRefresh = false
    // A full pass paints every range the sweep still had queued, so the sweep is
    // absorbed rather than left running behind it. It still owes its completion
    // callback: this pass strips `.backgroundColor` document-wide exactly like
    // the last chunk would have, and the find washes have to come back.
    let absorbedSweep = isRethemeSweepInFlight
    cancelRethemeSweep()
    // Full refresh can follow a wholesale text replacement (document load,
    // font/syntax toggle), so invalidate the fence cache here too.
    fenceLineRangesCache = nil
    guard let textStorage = textStorage else { return }
    fullRefreshCount += 1
    let fullRange = NSRange(location: 0, length: textStorage.length)
    longestSynchronousHighlightLength = max(longestSynchronousHighlightLength, fullRange.length)

    // Prevent recursive processEditing calls for attribute changes
    textStorage.beginEditing()
    highlighter.resetBaseAttributes(textStorage, range: fullRange)
    if syntaxHighlightingEnabled {
      highlighter.highlight(textStorage, range: fullRange)
      codeBlockHighlighter.highlight(textStorage, range: fullRange)
    }
    textStorage.endEditing()
    lastProcessedString = textStorage.string
    if absorbedSweep {
      onRethemeCompleted?()
    }
  }

  private func runCount(after location: Int, in textStorage: NSTextStorage) -> Int {
    var runs = 0
    var cursor = location
    while cursor < textStorage.length, runs < Self.tailRunCountCap {
      var effective = NSRange()
      _ = textStorage.attributes(at: cursor, effectiveRange: &effective)
      runs += 1
      cursor = max(NSMaxRange(effective), cursor + 1)
    }
    return runs
  }

  private func refreshHighlighting(in scope: HighlightScope) {
    guard let textStorage = textStorage else { return }
    let string = textStorage.string as NSString
    let scopedRange = clampedRange(scope.range, textLength: string.length)
    longestSynchronousHighlightLength = max(longestSynchronousHighlightLength, scopedRange.length)
    if measuresRunsBehindPaints {
      mostRunsBehindAPaint = max(
        mostRunsBehindAPaint, runCount(after: NSMaxRange(scopedRange), in: textStorage))
    }

    textStorage.beginEditing()
    highlighter.resetBaseAttributes(textStorage, range: scopedRange)
    if syntaxHighlightingEnabled {
      highlighter.highlight(textStorage, range: scopedRange)
      // Only where a COMPLETE fence can exist — see `rangesOutsidePartialBlocks`.
      for piece in scope.rangesOutsidePartialBlocks(in: scopedRange) {
        codeBlockHighlighter.highlight(textStorage, range: piece)
      }
      // Blocks the range only slices. The fence regex above cannot see them, so
      // without this pass the code inside a big fence would keep the prose
      // reset the chunk had just applied.
      for block in scope.partialBlocks {
        codeBlockHighlighter.highlight(textStorage, range: scopedRange, in: block)
      }
    }
    textStorage.endEditing()
    lastProcessedString = textStorage.string
    onHighlightingRepainted?(scopedRange)
  }

  private func scopedHighlightRange(for range: NSRange, in string: NSString) -> NSRange {
    guard string.length > 0 else {
      return NSRange(location: 0, length: 0)
    }

    let contextRange = contextRangeAround(range, textLength: string.length)
    return string.paragraphRange(for: contextRange)
  }

  /// A range to repaint, plus any fenced block it lies inside that is too big to
  /// repaint whole.
  struct HighlightScope {
    let range: NSRange
    /// Blocks the range only partly covers, so `CodeBlockHighlighter` can still
    /// colour the slice as code without its fence regex finding the block.
    let partialBlocks: [CodeBlockHighlighter.BlockSlice]

    init(range: NSRange, partialBlocks: [CodeBlockHighlighter.BlockSlice] = []) {
      self.range = range
      self.partialBlocks = partialBlocks
    }

    /// `range` minus every partial block, in document order.
    ///
    /// The fence regex must NOT be run over a slice of a block it cannot
    /// complete. `(?s)```(.*?)\n(.*?)``` ` is lazy on both groups, so with no
    /// closing fence inside the slice it retries the tail scan from every line
    /// start in it — measured on the fenced fixture, that alone cost ~288 ms per
    /// chunk, WORSE than the unbounded expansion the clamp replaced. The blocks
    /// are disjoint and appended in document order, so the complement is one
    /// walk.
    func rangesOutsidePartialBlocks(in range: NSRange) -> [NSRange] {
      guard !partialBlocks.isEmpty else { return [range] }
      var pieces: [NSRange] = []
      var cursor = range.location
      let end = NSMaxRange(range)
      for block in partialBlocks {
        let blocked = NSIntersectionRange(block.blockRange, range)
        guard blocked.length > 0 else { continue }
        if blocked.location > cursor {
          pieces.append(NSRange(location: cursor, length: blocked.location - cursor))
        }
        cursor = max(cursor, NSMaxRange(blocked))
      }
      if cursor < end {
        pieces.append(NSRange(location: cursor, length: end - cursor))
      }
      return pieces
    }
  }

  /// Widens `range` to cover any fenced block it touches — but never past the
  /// chunk ceiling.
  ///
  /// The union used to be unbounded, on a range that had ALREADY been sized to
  /// `maximumRethemeChunkLength`, and then ran through `refreshHighlighting`
  /// synchronously. One ```swift fence bigger than a chunk therefore put the
  /// whole fence on the main thread in a single go — a reset, twelve markdown
  /// regexes, the fence regex, the per-language rules and a substring copy of
  /// the entire block. That is the blocking pass the chunked sweep was written
  /// to remove, reintroduced by the very expansion meant to keep the colours
  /// right.
  ///
  /// So: a block that fits is still swallowed whole (it is cheap, and the fence
  /// regex needs the complete block); a block that does not is left OUT of the
  /// repaint range and reported as a partial instead, which colours the slice
  /// from its known extent and language.
  private func codeBlockAwareScope(for range: NSRange) -> HighlightScope {
    guard let textStorage = textStorage else { return HighlightScope(range: range) }
    let string = textStorage.string as NSString
    var result = clampedRange(range, textLength: string.length)

    let fences = fenceLineRanges(in: string)
    guard fences.count >= 2 else { return HighlightScope(range: result) }

    // The ceiling never shrinks a range the caller already asked for; it only
    // stops the EXPANSION from growing one.
    let ceiling = max(result.length, plannedRethemeChunkLength())
    var partialBlocks: [CodeBlockHighlighter.BlockSlice] = []

    // Fences pair in document order: index 0 opens, 1 closes, 2 opens, ... .
    // A complete code block spans [open.location, NSMaxRange(close)). Blocks
    // are disjoint and sorted, so binary-search the first fence at/after
    // `result.location` and inspect only the few blocks bracketing `result`
    // instead of walking the whole document.
    let pivot = fences.lowerBound(of: result.location)

    // Candidate block-opener indices (even) near the pivot. Looking a couple of
    // pairs to each side covers a block that starts before `result` and the one
    // that starts after it.
    let firstOpener = max(0, ((pivot - 2) / 2) * 2)
    var openerIndex = firstOpener
    while openerIndex + 1 < fences.count {
      let open = fences.range(at: openerIndex, textLength: string.length)
      let close = fences.range(at: openerIndex + 1, textLength: string.length)
      let blockRange = NSRange(
        location: open.location,
        length: NSMaxRange(close) - open.location
      )

      // Sorted blocks: once a block starts past the end of `result`, no later
      // block can touch it either.
      if blockRange.location > NSMaxRange(result) {
        break
      }

      if rangesTouchOrIntersect(blockRange, result) {
        let union = NSUnionRange(result, blockRange)
        if union.length <= ceiling {
          result = union
        } else if let slice = blockSlice(open: open, close: close, in: string) {
          partialBlocks.append(slice)
        }
      }

      openerIndex += 2
    }

    return HighlightScope(range: result, partialBlocks: partialBlocks)
  }

  /// The (block, code, language) triple for a fenced block, read straight off
  /// its fence lines — the same information `CodeBlockHighlighter`'s regex would
  /// extract if the repaint range were wide enough to contain the whole block.
  private func blockSlice(open: NSRange, close: NSRange, in string: NSString)
    -> CodeBlockHighlighter.BlockSlice?
  {
    let codeStart = NSMaxRange(open)
    let codeEnd = close.location
    guard codeEnd > codeStart else { return nil }

    let infoRange = lineContentRange(from: open, in: string)
    // Drop the indent and the run of backticks, whatever its length: `isFenceLine`
    // accepts three OR MORE, and a fixed three would read "`swift" off a ````
    // fence and match no language table.
    let language = string.substring(with: infoRange)
      .drop(while: { $0 == "`" || $0 == " " || $0 == "\t" })
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    return CodeBlockHighlighter.BlockSlice(
      blockRange: NSRange(location: open.location, length: NSMaxRange(close) - open.location),
      codeRange: NSRange(location: codeStart, length: codeEnd - codeStart),
      language: language)
  }

  /// Returns the cached document-order fence-line ranges, rebuilding the cache
  /// with a single full-document walk if it is stale (`nil`). The rebuild only
  /// happens on full-refresh / fence-touching edits, never on plain keystrokes.
  private func fenceLineRanges(in string: NSString) -> FenceLineIndex {
    if let cached = fenceLineRangesCache {
      return cached
    }
    let computed = FenceLineIndex(computeFenceLineRanges(in: string))
    fenceLineRangesCache = computed
    return computed
  }

  private func computeFenceLineRanges(in string: NSString) -> [NSRange] {
    var fences: [NSRange] = []
    var location = 0
    while location < string.length {
      let lineRange = lineRange(at: location, in: string)
      let contentRange = lineContentRange(from: lineRange, in: string)
      if isFenceLine(in: string, range: contentRange) {
        fences.append(lineRange)
      }

      guard NSMaxRange(lineRange) > location else { break }
      location = NSMaxRange(lineRange)
    }
    return fences
  }

  private func editTouchesFence(
    oldString: NSString,
    newString: NSString,
    newCharRange: NSRange,
    delta: Int
  ) -> Bool {
    let oldCharRange = NSRange(
      location: newCharRange.location, length: max(0, newCharRange.length - delta))
    let oldAffectedRange = scopedHighlightRange(
      for: clampedRange(oldCharRange, textLength: oldString.length),
      in: oldString
    )
    let newAffectedRange = scopedHighlightRange(
      for: clampedRange(newCharRange, textLength: newString.length),
      in: newString
    )

    return containsFenceLine(in: oldString, range: oldAffectedRange)
      || containsFenceLine(in: newString, range: newAffectedRange)
  }

  private func adjustPendingHighlightRange(for editedRange: NSRange, delta: Int, textLength: Int) {
    guard delta != 0, var pendingRange = pendingHighlightRange else { return }

    if editedRange.location <= pendingRange.location {
      pendingRange.location = max(0, pendingRange.location + delta)
    } else if editedRange.location < NSMaxRange(pendingRange) {
      pendingRange.length = max(0, pendingRange.length + delta)
    }

    pendingHighlightRange = clampedRange(pendingRange, textLength: textLength)
  }

  private func clampedRange(_ range: NSRange, textLength: Int) -> NSRange {
    let location = min(max(0, range.location), textLength)
    let length = min(max(0, range.length), textLength - location)
    return NSRange(location: location, length: length)
  }

  private func contextRangeAround(_ range: NSRange, textLength: Int) -> NSRange {
    guard textLength > 0 else { return NSRange(location: 0, length: 0) }

    let clamped = clampedRange(range, textLength: textLength)
    let start = max(0, clamped.location - 1)
    let end = min(textLength, max(NSMaxRange(clamped), clamped.location) + 1)
    return NSRange(location: start, length: end - start)
  }

  private func containsFenceLine(in string: NSString, range: NSRange) -> Bool {
    let targetRange = clampedRange(range, textLength: string.length)
    guard string.length > 0 else { return false }

    var location = targetRange.location
    let end = max(targetRange.location, NSMaxRange(targetRange))
    while location < min(end, string.length) {
      let lineRange = lineRange(at: location, in: string)
      let contentRange = lineContentRange(from: lineRange, in: string)
      if isFenceLine(in: string, range: contentRange) {
        return true
      }

      guard NSMaxRange(lineRange) > location else { break }
      location = NSMaxRange(lineRange)
    }

    let currentLineRange = lineRange(at: targetRange.location, in: string)
    let currentContentRange = lineContentRange(from: currentLineRange, in: string)
    return targetRange.length == 0 && isFenceLine(in: string, range: currentContentRange)
  }

  private func isFenceLine(in string: NSString, range: NSRange) -> Bool {
    guard range.length > 0 else { return false }
    let line = string.substring(with: range).trimmingCharacters(in: .whitespaces)
    return line.hasPrefix("```")
  }

  private func lineRange(at location: Int, in string: NSString) -> NSRange {
    let safeLocation = min(max(0, location), max(0, string.length - 1))
    var lineStart = 0
    var lineEnd = 0
    var contentsEnd = 0
    string.getLineStart(
      &lineStart,
      end: &lineEnd,
      contentsEnd: &contentsEnd,
      for: NSRange(location: safeLocation, length: 0)
    )
    return NSRange(location: lineStart, length: lineEnd - lineStart)
  }

  private func lineContentRange(from lineRange: NSRange, in string: NSString) -> NSRange {
    var lineStart = 0
    var lineEnd = 0
    var contentsEnd = 0
    string.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: lineRange)
    return NSRange(location: lineStart, length: contentsEnd - lineStart)
  }

  private func rangesTouchOrIntersect(_ lhs: NSRange, _ rhs: NSRange) -> Bool {
    NSIntersectionRange(lhs, rhs).length > 0
      || NSMaxRange(lhs) == rhs.location
      || NSMaxRange(rhs) == lhs.location
  }
}
