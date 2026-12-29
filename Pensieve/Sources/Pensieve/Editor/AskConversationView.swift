import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The production transcript model behind the assembled Ask UI.
///
/// The thread owns the conversation; this model owns everything expensive
/// about SHOWING it: streaming coalesce (ten publications a second, immediate
/// final flush), Markdown parsing, and the bounded history window. Parsing
/// runs off MainActor through ONE latest-wins worker — a new delta never
/// spawns a new job, it replaces the pending request, and a stale result can
/// never overwrite newer text. Completed turns parse once per revision.
///
/// Three budget rules keep a long or frequently replaced conversation cheap:
/// UI snapshots and follow-tail scrolls are emitted only for structural
/// changes, actual coalesced publications and accepted parse results — never
/// per incoming delta; only the visible history window (plus the live turn)
/// is parsed eagerly, hidden turns wait for reveal; and parsed AST retention
/// is bounded to the window plus a recency budget, so retired threads cannot
/// accumulate stale documents. The owning thread keeps full history and
/// source; nothing here truncates it.
@MainActor
final class AskConversationModel: ObservableObject {
  struct ObservedTurn: Equatable {
    var id: String
    var roleLabel: String
    var text: String
    var isStreaming: Bool
    var revision: UInt64
  }

  /// Parsed documents outlive their turn's visibility only within this
  /// budget. Two window pages cover a scope round-trip without retaining
  /// every previously displayed thread.
  static let retentionBudget = AskTranscriptWindow.pageSize * 2
  private static let recencyTrackingLimit = retentionBudget * 2

  @Published private(set) var snapshot = AskTranscriptSnapshot(
    turns: [], hiddenCount: 0, totalCount: 0,
    showsJumpToLatest: false,
    jumpTitle: StreamScrollFollowState.jumpToLatestTitle,
    scrollRequests: 0)
  @Published private(set) var revealedTurnIDs: Set<String> = []

  /// How often the parser actually ran per turn. Diagnostic surface for the
  /// bounded-parse regressions; not read by any view.
  private(set) var parseInvocations: [String: Int] = [:]
  /// How many snapshots the model emitted. Diagnostic for the publication
  /// budget: a delta burst must not become a snapshot burst.
  private(set) var snapshotEmissions = 0

  private let clock: () -> TimeInterval
  private let parse: @Sendable (String) -> AskMarkdownDocument

  private var follow = StreamScrollFollowState()
  private var window = AskTranscriptWindow()
  private var turns: [ObservedTurn] = []
  /// Revision memory independent of the visible list. A turn that comes back
  /// with unchanged text keeps its revision, so its cached document is reused
  /// instead of re-parsed — and a low restarted revision can never be
  /// mistaken for newer text. Pruned with the same retention budget.
  private var observedRevisions: [String: (text: String, isStreaming: Bool, revision: UInt64)] =
    [:]
  private var schedulers: [String: AskMarkdownStreamScheduler] = [:]
  private var documents: [String: AskMarkdownDocument] = [:]
  private var parsedRevisions: [String: UInt64] = [:]
  private var latestRequests: [String: (text: String, revision: UInt64)] = [:]
  /// Access-ordered turn ids (least → most recent) for bounded retention.
  private var recency: [String] = []
  /// Thread generation. Bumped on `replaceThread`; a parse round that started
  /// before the bump drops its results instead of writing a retired thread's
  /// ASTs back into the cache.
  private var epoch: UInt64 = 0
  private var scrollRequests = 0
  private var worker: Task<Void, Never>?
  private var flushTasks: [String: Task<Void, Never>] = [:]

  deinit {
    for task in flushTasks.values { task.cancel() }
  }

  init(
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    parse: @escaping @Sendable (String) -> AskMarkdownDocument = { AskMarkdownParser.parse($0) }
  ) {
    self.clock = clock
    self.parse = parse
  }

  func parseCount(for id: String) -> Int { parseInvocations[id] ?? 0 }
  func document(for id: String) -> AskMarkdownDocument? { documents[id] }

  /// Full ordered turn IDs across the entire thread, including turns outside
  /// the 120-turn viewport window. Used by Select All and Shift+Click ranges.
  var allTurnIDs: [String] { turns.map(\.id) }

  /// All canonical messages in conversation order, including turns outside the
  /// viewport page or above the 64 KiB inline preview cap.
  func allMessages() -> [AskSelectedMessage] {
    turns.map { AskSelectedMessage(id: $0.id, roleLabel: $0.roleLabel, text: $0.text) }
  }

  /// Export from current thread text, not a parsed/coalesced snapshot or its
  /// oversized-message excerpt. Filtering preserves the conversation order.
  func selectedMessages(for ids: Set<String>) -> [AskSelectedMessage] {
    turns.compactMap { turn in
      guard ids.contains(turn.id) else { return nil }
      return AskSelectedMessage(id: turn.id, roleLabel: turn.roleLabel, text: turn.text)
    }
  }

  /// Concise thread title derived from the first user/dictation prompt.
  var suggestedTitle: String? {
    guard
      let prompt = turns.first(where: { $0.roleLabel == "You" || $0.roleLabel == "Dictation" })?
        .text
    else { return nil }
    let compact = prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !compact.isEmpty else { return nil }
    return compact.count > 64 ? String(compact.prefix(64)) + "…" : compact
  }

  /// Total parsed documents currently retained (bounded by the budget).
  var retainedDocumentCount: Int { documents.count }

  /// Test seam: are there parse requests queued or in flight?
  var hasPendingWork: Bool { !latestRequests.isEmpty || worker != nil }

  /// Test seam: await the current parse worker, if one is running. Pair with
  /// `hasPendingWork` to drain the queue deterministically instead of
  /// sleeping and hoping the worker resumed.
  func awaitParseWorker() async {
    if let worker { await worker.value }
  }

  static func roleLabel(for role: AskTurn.Role) -> String {
    switch role {
    case .user: return "You"
    case .assistant: return "Pensieve"
    case .dictation: return "Dictation"
    }
  }

  /// Observe the thread's current turns. Diffed by revision: an unchanged
  /// turn costs nothing. A snapshot is emitted only for structural changes
  /// (turn added/removed/reordered) or actual visible work — a bare
  /// subinterval delta publishes nothing. Parsing is requested only for the
  /// visible window; hidden history waits for `revealEarlier`.
  func observe(turns newTurns: [AskTurn]) {
    // One index build per pass: with a 10000-turn history, per-turn
    // contains/firstIndex lookups would be O(N²) on the UI actor.
    var indexByID: [String: Int] = [:]
    indexByID.reserveCapacity(turns.count)
    for (index, turn) in turns.enumerated() { indexByID[turn.id] = index }

    var seen: Set<String> = []
    var structural = false
    var visibleWork = false
    for turn in newTurns {
      let id = turn.id.uuidString
      seen.insert(id)
      let memory = observedRevisions[id]
      if memory?.text == turn.text, memory?.isStreaming == turn.isStreaming {
        // Unchanged since the last observation. If a thread change evicted it
        // from the visible list, put it back with its remembered revision —
        // the cached document still matches, so nothing reparses.
        if let memory, indexByID[id] == nil {
          turns.append(
            ObservedTurn(
              id: id,
              roleLabel: Self.roleLabel(for: turn.role),
              text: turn.text,
              isStreaming: turn.isStreaming,
              revision: memory.revision))
          structural = true
        }
        continue
      }
      let wasStreaming = memory?.isStreaming ?? false
      let revision = (memory?.revision ?? 0) &+ 1
      observedRevisions[id] = (text: turn.text, isStreaming: turn.isStreaming, revision: revision)
      let observed = ObservedTurn(
        id: id,
        roleLabel: Self.roleLabel(for: turn.role),
        text: turn.text,
        isStreaming: turn.isStreaming,
        revision: revision)
      if let index = indexByID[id] {
        turns[index] = observed
      } else {
        turns.append(observed)
        structural = true
      }
      touch(id)
      if ingestChange(observed, wasStreaming: wasStreaming) { visibleWork = true }
    }
    if turns.count != newTurns.count {
      turns.removeAll { !seen.contains($0.id) }
      structural = true
    }
    if structural {
      // The display list follows the thread's order; re-added turns
      // (thread change) and appends must not scramble it.
      let positions = Dictionary(
        newTurns.enumerated().map { ($0.element.id.uuidString, $0.offset) },
        uniquingKeysWith: { first, _ in first })
      turns.sort { (positions[$0.id] ?? .max) < (positions[$1.id] ?? .max) }
    }
    // Eager parse is due only for the window the user can actually see.
    requestParsesForVisibleTurns()
    if structural || visibleWork { publish() }
  }

  /// A streaming delta enters the coalescer; only a publication requests a
  /// parse and a UI refresh, so neither the parser nor SwiftUI sees every
  /// incoming delta. A genuine stream completion (was streaming, now final)
  /// is the terminal flush and publishes immediately. Returns whether
  /// visible work happened.
  private func ingestChange(_ turn: ObservedTurn, wasStreaming: Bool) -> Bool {
    if turn.isStreaming {
      var scheduler = schedulers[turn.id] ?? AskMarkdownStreamScheduler()
      defer { schedulers[turn.id] = scheduler }
      if let publication = scheduler.ingest(
        text: turn.text, generation: turn.revision, at: clock(), isFinal: false)
      {
        flushTasks[turn.id]?.cancel()
        flushTasks.removeValue(forKey: turn.id)
        requestParse(id: turn.id, text: publication.text, revision: publication.generation)
        noteContentChanged()
        return true
      }
      scheduleTrailingFlush(for: turn.id, generation: turn.revision)
      return false
    }
    flushTasks[turn.id]?.cancel()
    flushTasks.removeValue(forKey: turn.id)
    schedulers.removeValue(forKey: turn.id)
    // A live turn going final is visible even mid-gesture; a historical
    // completed turn changes nothing on screen by itself.
    guard wasStreaming else { return false }
    noteContentChanged()
    return true
  }

  private func scheduleTrailingFlush(for id: String, generation: UInt64) {
    flushTasks[id]?.cancel()
    let currentEpoch = self.epoch
    flushTasks[id] = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(110))
      guard !Task.isCancelled else { return }
      await MainActor.run { [weak self] in
        guard let self, self.epoch == currentEpoch else { return }
        self.flushTrailingText(for: id, generation: generation)
      }
    }
  }

  private func flushTrailingText(for id: String, generation: UInt64) {
    flushTasks.removeValue(forKey: id)
    guard var scheduler = schedulers[id] else { return }
    let now = clock()
    guard let publication = scheduler.advance(to: now) else { return }
    schedulers[id] = scheduler
    requestParse(id: id, text: publication.text, revision: publication.generation)
    noteContentChanged()
    publish()
  }

  /// Eager parsing is bounded to the visible history window. Hidden turns
  /// keep only their revision memory; `revealEarlier` pulls their parse.
  private func requestParsesForVisibleTurns() {
    let range = window.visibleRange(total: turns.count)
    guard !turns.isEmpty else { return }
    for turn in turns[range] where !turn.isStreaming {
      requestParse(id: turn.id, text: turn.text, revision: turn.revision)
    }
  }

  /// Latest-wins: the pending request for a turn is replaced, never queued.
  private func requestParse(id: String, text: String, revision: UInt64) {
    if parsedRevisions[id] == revision { return }
    if latestRequests[id]?.revision == revision { return }
    latestRequests[id] = (text: text, revision: revision)
    touch(id)
    kickWorker()
  }

  /// One worker for the whole conversation. Each round drains the pending
  /// requests, parses them off MainActor, then applies only results that are
  /// still eligible: same thread epoch, the id still observed (live or within
  /// the recency budget), no newer request pending, and the result's revision
  /// still the current one. Retired or stale results are dropped, never
  /// reinserted after a prune. A snapshot is emitted only when an accepted
  /// result actually changed the visible content.
  private func kickWorker() {
    guard worker == nil else { return }
    worker = Task { [weak self] in
      guard let self else { return }
      defer { self.worker = nil }
      while !Task.isCancelled {
        let epoch = self.epoch
        let batch = self.latestRequests
        self.latestRequests.removeAll()
        if batch.isEmpty { return }
        let parse = self.parse
        let results: [(id: String, revision: UInt64, document: AskMarkdownDocument)] =
          await Task.detached(priority: .userInitiated) {
            batch.map { (id, request) in
              (id: id, revision: request.revision, document: parse(request.text))
            }
          }.value
        guard !Task.isCancelled else { return }
        var applied = false
        // A thread replacement while parsing retires the whole round: its
        // results drop — but the loop CONTINUES, so requests queued for the
        // new thread while this round was in flight drain right behind it
        // instead of being stranded until another observation.
        if self.epoch == epoch {
          for result in results {
            // A retired/evicted id has no observation left: drop the result
            // instead of reinserting it after the prune.
            guard let current = self.observedRevisions[result.id] else { continue }
            // A request queued while this round parsed is newer; it will be
            // parsed next round, so this stale result drops instead of
            // overwriting newer text.
            if let pending = self.latestRequests[result.id], pending.revision > result.revision {
              continue
            }
            guard result.revision == current.revision else { continue }
            guard result.revision >= (self.parsedRevisions[result.id] ?? 0) else { continue }
            self.parseInvocations[result.id, default: 0] += 1
            self.touch(result.id)
            self.documents[result.id] = result.document
            self.parsedRevisions[result.id] = result.revision
            applied = true
          }
        }
        if applied {
          self.noteContentChanged()
          self.publish()
        }
      }
    }
  }

  private func noteContentChanged() {
    if follow.handle(.contentChanged) == .scrollToLiveEdge {
      scrollRequests += 1
    }
  }

  /// A genuine user gesture began (tracking/interacting/decelerating — never
  /// programmatic animation, content growth or resize).
  func userScrollBegan() {
    _ = follow.handle(.userScrollBegan)
    publish()
  }

  /// A genuine user gesture ended; the settled position decides follow.
  func userScrollEnded(isAtLiveEdge: Bool) {
    _ = follow.handle(.userScrollEnded(isAtLiveEdge: isAtLiveEdge))
    publish()
  }

  func jumpToLatest() {
    if follow.handle(.jumpToLatest) == .scrollToLiveEdge {
      scrollRequests += 1
    }
    requestParsesForVisibleTurns()
    publish()
  }

  /// Revealing hidden history is exactly when its parse becomes due.
  func revealEarlier() {
    window.revealEarlier()
    requestParsesForVisibleTurns()
    publish()
  }

  func revealTurn(_ id: String) {
    revealedTurnIDs.insert(id)
  }

  /// A different conversation now owns the surface: the history window and
  /// follow state restart, retired pending parse work is dropped, and in-flight
  /// results from the old epoch are refused when they land. Parsed documents
  /// stay cached within the retention budget, so a quick scope round-trip
  /// does not re-parse.
  func replaceThread() {
    window.reset()
    schedulers.removeAll()
    latestRequests.removeAll()
    for task in flushTasks.values { task.cancel() }
    flushTasks.removeAll()
    epoch &+= 1
    if follow.handle(.threadChanged) == .scrollToLiveEdge {
      scrollRequests += 1
    }
    publish()
  }

  private func touch(_ id: String) {
    recency.removeAll { $0 == id }
    recency.append(id)
    if recency.count > Self.recencyTrackingLimit {
      recency.removeFirst(recency.count - Self.recencyTrackingLimit)
    }
  }

  /// Bounds AST retention to the live streaming turn plus a recency budget of
  /// actually used parses — never the whole thread. The visible window's
  /// turns are touched when their parse is requested, so ordinary history
  /// stays hot while a fully revealed 10000-turn backlog cannot retain every
  /// admitted AST forever: evicted entries simply re-parse lazily when a
  /// reveal or publication brings their turn back into use. Pending requests
  /// for evicted ids are dropped so retired work leaves nothing behind.
  /// Revision memory is cheap and stays for the live conversation plus the
  /// same recency budget.
  private func pruneRetention() {
    let liveIDs = Set(turns.map(\.id))
    var astKeep: Set<String> = []
    for turn in turns where turn.isStreaming { astKeep.insert(turn.id) }
    var budget = Self.retentionBudget
    var recencyKeep: Set<String> = []
    for id in recency.reversed() where budget > 0 {
      if recencyKeep.contains(id) { continue }
      recencyKeep.insert(id)
      budget -= 1
    }
    astKeep.formUnion(recencyKeep)
    documents = documents.filter { astKeep.contains($0.key) }
    parsedRevisions = parsedRevisions.filter { astKeep.contains($0.key) }
    parseInvocations = parseInvocations.filter { astKeep.contains($0.key) }
    latestRequests = latestRequests.filter { astKeep.contains($0.key) }
    let memoryKeep = liveIDs.union(recencyKeep)
    observedRevisions = observedRevisions.filter { memoryKeep.contains($0.key) }
    schedulers = schedulers.filter { liveIDs.contains($0.key) }
    recency = recency.filter { memoryKeep.contains($0) }
  }

  private func publish() {
    snapshotEmissions += 1
    let range = window.visibleRange(total: turns.count)
    let rendered = turns[range].map { turn -> AskTranscriptRenderedTurn in
      let document = documents[turn.id]
      let source = document?.source ?? turn.text
      let disposition = OversizedBubblePolicy.disposition(utf8Count: source.utf8.count)
      let excerpt: String
      if case .headPreview(let limit) = disposition {
        excerpt = OversizedBubblePolicy.headPreview(source, utf8Limit: limit)
      } else {
        excerpt = source
      }
      return AskTranscriptRenderedTurn(
        id: turn.id,
        document: document ?? AskMarkdownDocument(source: turn.text, blocks: []),
        isStreaming: turn.isStreaming,
        disposition: disposition,
        sharesListSelection: disposition.sharesListSelectionOverlay,
        excerpt: excerpt,
        roleLabel: turn.roleLabel,
        revision: turn.revision)
    }
    snapshot = AskTranscriptSnapshot(
      turns: rendered,
      hiddenCount: window.hiddenCount(total: turns.count),
      totalCount: turns.count,
      showsJumpToLatest: follow.showsJumpToLatest,
      jumpTitle: StreamScrollFollowState.jumpToLatestTitle,
      scrollRequests: scrollRequests)
    pruneRetention()
  }
}

/// What the transcript's scroll routing may tell the model. Only a real user
/// gesture produces these; geometry alone never does.
enum AskScrollIntent: Equatable, Sendable {
  case userScrollBegan
  case userScrollEnded(isAtLiveEdge: Bool)
}

/// Scroll phases with SwiftUI's `ScrollPhase` mapped into three truth values:
/// user-driven movement, programmatic animation, and rest.
enum AskScrollPhase: Equatable, Sendable {
  case userActive
  case programmatic
  case idle

  init(_ phase: ScrollPhase) {
    switch phase {
    case .idle: self = .idle
    case .tracking, .interacting, .decelerating: self = .userActive
    case .animating: self = .programmatic
    @unknown default: self = .programmatic
    }
  }
}

/// Genuine-user scroll routing for the production transcript. Programmatic
/// `scrollTo`, content growth during streaming and window resize all move the
/// scroll geometry; none of them is user intent. Geometry is remembered so a
/// gesture's END can be judged, but only phase transitions emit intents — a
/// manually paused follow stays paused through streams and resizes, and
/// Jump to latest stays the only automatic resume.
struct AskScrollIntentRouter: Equatable, Sendable {
  private(set) var userDriven = false
  private(set) var atLiveEdge = true

  mutating func phaseChanged(to phase: AskScrollPhase) -> [AskScrollIntent] {
    switch phase {
    case .userActive:
      userDriven = true
      return [.userScrollBegan]
    case .idle:
      guard userDriven else { return [] }
      userDriven = false
      return [.userScrollEnded(isAtLiveEdge: atLiveEdge)]
    case .programmatic:
      return []
    }
  }

  mutating func geometryChanged(isAtLiveEdge: Bool) -> [AskScrollIntent] {
    atLiveEdge = isAtLiveEdge
    return []
  }
}

/// The scrollable transcript slot: the bounded snapshot plus follow-tail
/// wiring, viewport-anchored `Jump to latest`, message selection & copy
/// toolbar, errors and activity. Nothing here parses or does I/O.
struct AskConversationTranscript: View {
  @ObservedObject var model: AskConversationModel
  @EnvironmentObject private var themeManager: ThemeManager
  var error: String?
  var providerError: String?
  var activity: String?
  var identifierPrefix: String
  var onSaveAsNote: (([AskSelectedMessage], String?) -> Bool)? = nil
  var onJumpOverlayFrame: (@MainActor (CGRect) -> Void)? = nil

  private let liveEdgeID = "pensieve.ask.liveEdge"
  private let viewportSpaceName = "pensieve.ask.transcript.viewport"
  /// The one horizontal inset of the transcript column; the markdown layout
  /// width is the slot width minus exactly this, so the readable column and
  /// the code/table viewports always see real geometry.
  static let horizontalPadding: CGFloat = 12
  @State private var scrollIntent = AskScrollIntentRouter()
  @State private var selection = AskMessageSelection()
  @State private var copyTask: Task<Void, Never>?
  @State private var isCopying = false
  @State private var copyError: String?
  @State private var feedbackMessage: String?
  @State private var feedbackGeneration = 0

  var body: some View {
    GeometryReader { outer in
      VStack(spacing: 4) {
        AskTranscriptToolbar(
          selectionActive: selection.isActive,
          selectedCount: selection.ids.count,
          totalTurnCount: model.snapshot.totalCount,
          allSelected: selection.isAllSelected(in: model.allTurnIDs),
          isCopying: isCopying,
          feedbackMessage: feedbackMessage,
          availableWidth: outer.size.width,
          identifierPrefix: identifierPrefix,
          tokens: themeManager.skin.tokens,
          canSaveAsNote: onSaveAsNote != nil,
          onBeginSelection: {
            selection.begin()
            // Streaming must not move the messages the user is selecting.
            model.userScrollBegan()
          },
          onToggleSelectAll: toggleSelectAll,
          onCopySelected: { copySelectedMessages(format: .markdown) },
          onCopySelectedPlain: { copySelectedMessages(format: .plainText) },
          onCopyThread: copyWholeThread,
          onSaveAsNote: saveMessagesAsNote,
          onDone: endSelection
        )
        ScrollViewReader { proxy in
          ScrollView {
            VStack(alignment: .leading, spacing: 6) {
              AskTranscriptView(
                snapshot: model.snapshot,
                tokens: themeManager.skin.tokens,
                containerWidth: max(0, outer.size.width - Self.horizontalPadding * 2),
                revealedTurnIDs: model.revealedTurnIDs,
                onRevealEarlier: { model.revealEarlier() },
                onRevealTurn: { id in model.revealTurn(id) },
                selectsMessages: selection.isActive,
                selectedMessageIDs: selection.ids,
                onSelectMessage: { id, extending in
                  selection.toggle(id, in: model.allTurnIDs, extending: extending)
                },
                onBeginSelectionWithMessage: { id in
                  selection.selectSingle(id, in: model.allTurnIDs)
                  model.userScrollBegan()
                },
                onCopyMessage: { turn, format in
                  copySingleTurn(turn, format: format)
                },
                onSaveMessageAsNote: onSaveAsNote.map { save in
                  { turn in
                    let message = currentMessage(for: turn)
                    if save([message], model.suggestedTitle) {
                      showFeedback("Saved note")
                    }
                  }
                }
              )
              AskTranscriptFooter(
                copyError: copyError,
                error: error,
                providerError: providerError,
                activity: activity,
                identifierPrefix: identifierPrefix
              )
              Color.clear
                .frame(height: 1)
                .id(liveEdgeID)
            }
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, 4)
          }
          // Anchored OUTSIDE the scrolling content so Jump to latest always
          // floats above the bottom edge of the visible transcript viewport.
          .overlay(alignment: .bottom) {
            if model.snapshot.showsJumpToLatest {
              AskJumpToLatestButton(
                title: model.snapshot.jumpTitle,
                tokens: themeManager.skin.tokens,
                identifier: "\(identifierPrefix).jumpToLatest",
                action: { model.jumpToLatest() }
              )
              .padding(.bottom, 10)
              .onGeometryChange(
                for: CGRect.self,
                of: { proxy in proxy.frame(in: .named(viewportSpaceName)) },
                action: { _, frame in onJumpOverlayFrame?(frame) }
              )
              .transition(.move(edge: .bottom).combined(with: .opacity))
            }
          }
          .coordinateSpace(.named(viewportSpaceName))
          .animation(.snappy(duration: 0.18), value: model.snapshot.showsJumpToLatest)
          .onChange(of: model.snapshot.scrollRequests) { _, _ in
            proxy.scrollTo(liveEdgeID, anchor: .bottom)
          }
          .onScrollGeometryChange(
            for: Bool.self,
            of: { geometry in
              StreamScrollFollowState.followTailAfterScroll(
                contentBottom: geometry.contentSize.height - geometry.contentOffset.y,
                viewportHeight: geometry.containerSize.height)
            },
            action: { _, isAtLiveEdge in
              // Geometry alone is not user intent: programmatic scrolls, content
              // growth and resize only inform the router's position memory.
              for intent in scrollIntent.geometryChanged(isAtLiveEdge: isAtLiveEdge) {
                apply(intent)
              }
            }
          )
          .onScrollPhaseChange { _, phase in
            for intent in scrollIntent.phaseChanged(to: AskScrollPhase(phase)) {
              apply(intent)
            }
          }
        }
      }
      .background {
        if selection.isActive {
          AskSelectionKeyBridge(
            isSelectionActive: selection.isActive,
            hasSelectedMessages: !selection.ids.isEmpty,
            hasSelectableMessages: model.snapshot.totalCount > 0,
            onAction: handleKeyboardShortcut)
        }
      }
    }
    .onChange(of: model.allTurnIDs) { _, allIDs in
      guard selection.isActive else { return }
      selection.retain(Set(allIDs))
    }
    .task(id: feedbackGeneration) {
      guard feedbackGeneration > 0 else { return }
      try? await Task.sleep(for: .milliseconds(2000))
      guard !Task.isCancelled else { return }
      feedbackMessage = nil
    }
    .onDisappear {
      copyTask?.cancel()
      copyTask = nil
      isCopying = false
    }
    .accessibilityIdentifier("\(identifierPrefix).turns")
  }

  private func handleKeyboardShortcut(_ action: AskKeyboardShortcutAction) {
    switch action {
    case .copySelected:
      copySelectedMessages(format: .markdown)
    case .selectAll:
      selection.selectAll(model.allTurnIDs)
    case .cancelSelection:
      endSelection()
    }
  }

  private func toggleSelectAll() {
    let all = model.allTurnIDs
    if selection.isAllSelected(in: all) {
      selection.clearSelection()
    } else {
      selection.selectAll(all)
    }
  }

  private func endSelection() {
    copyTask?.cancel()
    copyTask = nil
    isCopying = false
    copyError = nil
    selection.end()
  }

  private func currentMessage(for turn: AskTranscriptRenderedTurn) -> AskSelectedMessage {
    if let live = model.selectedMessages(for: [turn.id]).first {
      return live
    }
    return AskSelectedMessage(
      id: turn.id,
      roleLabel: turn.roleLabel.isEmpty ? "Message" : turn.roleLabel,
      text: turn.document.copyableSource)
  }

  private func copySingleTurn(_ turn: AskTranscriptRenderedTurn, format: AskCopyFormat) {
    let source = currentMessage(for: turn).text
    let text = format == .markdown ? source : AskMessageCopy.plainText(from: source)
    if AskMessageCopy.writeImmediate(text) {
      copyError = nil
      showFeedback(format == .markdown ? "Copied" : "Copied plain text")
    }
  }

  private func copySelectedMessages(format: AskCopyFormat) {
    let messages = model.selectedMessages(for: selection.ids)
    guard !messages.isEmpty, !isCopying else { return }
    copyMessagesAsync(messages, format: format, labelCount: messages.count)
  }

  private func copyWholeThread() {
    let messages = model.allMessages()
    guard !messages.isEmpty, !isCopying else { return }
    copyMessagesAsync(messages, format: .markdown, labelCount: messages.count, wholeThread: true)
  }

  private func copyMessagesAsync(
    _ messages: [AskSelectedMessage],
    format: AskCopyFormat,
    labelCount: Int,
    wholeThread: Bool = false
  ) {
    let pasteboard = NSPasteboard.general
    let changeCount = pasteboard.changeCount
    isCopying = true
    copyError = nil
    copyTask = Task { @MainActor in
      let text = await Task.detached(priority: .userInitiated) {
        switch format {
        case .markdown:
          return AskMessageCopy.source(messages)
        case .plainText:
          return AskMessageCopy.plainSource(messages)
        }
      }.value
      guard !Task.isCancelled else { return }
      if AskMessageCopy.write(text, to: pasteboard, expecting: changeCount) {
        if wholeThread {
          showFeedback("Copied thread · \(labelCount) \(labelCount == 1 ? "message" : "messages")")
        } else {
          showFeedback("Copied \(labelCount) \(labelCount == 1 ? "message" : "messages")")
        }
      } else {
        copyError = "Clipboard changed. Copy the selected messages again."
      }
      isCopying = false
      copyTask = nil
    }
  }

  private func saveMessagesAsNote() {
    guard let onSaveAsNote else { return }
    let messages =
      selection.isActive ? model.selectedMessages(for: selection.ids) : model.allMessages()
    guard !messages.isEmpty else { return }
    if onSaveAsNote(messages, model.suggestedTitle) {
      showFeedback("Saved note")
    }
  }

  private func showFeedback(_ message: String) {
    feedbackMessage = message
    feedbackGeneration += 1
  }

  private func apply(_ intent: AskScrollIntent) {
    switch intent {
    case .userScrollBegan:
      model.userScrollBegan()
    case .userScrollEnded(let isAtLiveEdge):
      model.userScrollEnded(isAtLiveEdge: isAtLiveEdge)
    }
  }
}

private struct AskTranscriptToolbar: View {
  let selectionActive: Bool
  let selectedCount: Int
  let totalTurnCount: Int
  let allSelected: Bool
  let isCopying: Bool
  let feedbackMessage: String?
  let availableWidth: CGFloat
  let identifierPrefix: String
  let tokens: ThemeTokens
  let canSaveAsNote: Bool
  let onBeginSelection: () -> Void
  let onToggleSelectAll: () -> Void
  let onCopySelected: () -> Void
  let onCopySelectedPlain: () -> Void
  let onCopyThread: () -> Void
  let onSaveAsNote: () -> Void
  let onDone: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      if selectionActive {
        Button(allSelected ? "Deselect all" : "Select all (\(totalTurnCount))") {
          onToggleSelectAll()
        }
        .disabled(totalTurnCount == 0)
        .accessibilityIdentifier("\(identifierPrefix).selectAll")

        Button(isCopying ? "Copying…" : "Copy selected · \(selectedCount)") {
          onCopySelected()
        }
        .foregroundStyle(
          selectedCount > 0 ? Color(nsColor: tokens.legibleAccent) : Color.secondary
        )
        .disabled(selectedCount == 0 || isCopying)
        .help("Copy selected messages as Markdown (⌘C)")
        .accessibilityIdentifier("\(identifierPrefix).copySelected")

        if availableWidth >= 460 {
          Button("Plain") {
            onCopySelectedPlain()
          }
          .foregroundStyle(.secondary)
          .disabled(selectedCount == 0 || isCopying)
          .help("Copy selected messages as plain text")
          .accessibilityIdentifier("\(identifierPrefix).copySelectedPlain")
        }

        if canSaveAsNote {
          Button {
            onSaveAsNote()
          } label: {
            Label("Save as note", systemImage: "doc.badge.plus")
          }
          .disabled(selectedCount == 0)
          .help("Save selected messages as a Markdown note")
          .accessibilityIdentifier("\(identifierPrefix).saveAsNote")
        }

        if availableWidth >= 600 {
          Text("Shift-click range")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

        Spacer(minLength: 0)

        if let feedbackMessage {
          feedbackBadge(feedbackMessage)
        }

        Button("Done", action: onDone)
          .help("Exit selection mode (Esc)")
          .accessibilityIdentifier("\(identifierPrefix).selectionDone")
      } else {
        if let feedbackMessage {
          feedbackBadge(feedbackMessage)
        }
        Spacer(minLength: 0)
        if totalTurnCount > 0 {
          Button(action: onCopyThread) {
            Label("Copy thread", systemImage: "doc.on.doc")
          }
          .disabled(isCopying)
          .help("Copy the entire conversation as Markdown")
          .accessibilityIdentifier("\(identifierPrefix).copyThread")

          if canSaveAsNote {
            Button(action: onSaveAsNote) {
              Label("Save as note", systemImage: "doc.badge.plus")
            }
            .help("Save the entire conversation as a Markdown note")
            .accessibilityIdentifier("\(identifierPrefix).saveAsNote")
          }
        }
        Button(action: onBeginSelection) {
          Label("Select messages", systemImage: "checkmark.circle")
        }
        .accessibilityIdentifier("\(identifierPrefix).selectMessages")
      }
    }
    .buttonStyle(.plain)
    .font(.system(size: 11, weight: .medium))
    .padding(.horizontal, AskConversationTranscript.horizontalPadding)
    .padding(.top, 2)
  }

  private func feedbackBadge(_ message: String) -> some View {
    Label(message, systemImage: "checkmark.circle.fill")
      .font(.system(size: 10.5, weight: .medium))
      .foregroundStyle(Color(nsColor: tokens.legibleAccent))
      .lineLimit(1)
      .accessibilityIdentifier("\(identifierPrefix).copyFeedback")
  }
}

private struct AskTranscriptFooter: View {
  let copyError: String?
  let error: String?
  let providerError: String?
  let activity: String?
  let identifierPrefix: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if let copyError {
        Text(copyError)
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("\(identifierPrefix).copyError")
      }
      if let error {
        Text(error)
          .font(.system(size: 10.5))
          .foregroundStyle(.red)
          .accessibilityIdentifier("\(identifierPrefix).error")
      }
      if let providerError {
        Text(providerError)
          .font(.system(size: 10.5))
          .foregroundStyle(.red)
          .accessibilityIdentifier("\(identifierPrefix).providerError")
      }
      if let activity {
        HStack {
          Text(activity).font(.caption).foregroundStyle(.secondary)
          Spacer()
        }
        .accessibilityIdentifier("\(identifierPrefix).activity")
      }
    }
  }
}

/// Viewport-pinned Jump to latest pill. Uses Liquid Glass on macOS 26+ when
/// transparency is allowed, falling back cleanly to the theme surface on
/// macOS 15 or when Reduce Transparency is active.
struct AskJumpToLatestButton: View {
  let title: String
  let tokens: ThemeTokens
  let identifier: String
  let action: () -> Void
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    Button(action: action) {
      Label(title, systemImage: "arrow.down")
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(Color(nsColor: tokens.text.nsColor))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .modifier(AskJumpPillSurface(tokens: tokens, reduceTransparency: reduceTransparency))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title)
    .accessibilityIdentifier(identifier)
  }
}

private struct AskJumpPillSurface: ViewModifier {
  let tokens: ThemeTokens
  let reduceTransparency: Bool

  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(macOS 26, *), !reduceTransparency {
        content
          .glassEffect(.regular.interactive(), in: .capsule)
      } else {
        fallback(content)
      }
    #else
      fallback(content)
    #endif
  }

  private func fallback(_ content: Content) -> some View {
    content
      .background {
        Capsule()
          .fill(Color(nsColor: tokens.source.nsColor))
      }
      .overlay {
        Capsule()
          .strokeBorder(Color(nsColor: tokens.border.nsColor).opacity(0.85), lineWidth: 1)
      }
      .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
  }
}

/// Narrow AppKit key-event bridge active ONLY during message selection mode.
/// Routes `⌘C`, `⌘A`, and `Esc` through `AskKeyboardShortcutPolicy` so neither
/// `AskDraftEditor` nor the main Markdown editor nor an active text selection
/// inside `AskProseTextView` is ever hijacked.
private struct AskSelectionKeyBridge: NSViewRepresentable {
  let isSelectionActive: Bool
  let hasSelectedMessages: Bool
  let hasSelectableMessages: Bool
  let onAction: (AskKeyboardShortcutAction) -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    context.coordinator.hostView = view
    context.coordinator.update(self)
    context.coordinator.installMonitorIfNeeded()
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.hostView = nsView
    context.coordinator.update(self)
    context.coordinator.installMonitorIfNeeded()
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.teardown()
  }

  @MainActor
  final class Coordinator {
    weak var hostView: NSView?
    private var monitor: Any?
    private var isSelectionActive = false
    private var hasSelectedMessages = false
    private var hasSelectableMessages = false
    private var onAction: ((AskKeyboardShortcutAction) -> Void)?

    func update(_ parent: AskSelectionKeyBridge) {
      isSelectionActive = parent.isSelectionActive
      hasSelectedMessages = parent.hasSelectedMessages
      hasSelectableMessages = parent.hasSelectableMessages
      onAction = parent.onAction
    }

    func installMonitorIfNeeded() {
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self else { return event }
        return self.handle(event)
      }
    }

    func teardown() {
      if let monitor {
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
      }
      onAction = nil
      hostView = nil
    }

    isolated deinit {
      if let monitor {
        NSEvent.removeMonitor(monitor)
      }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
      guard let hostView, let window = hostView.window, event.window === window else {
        return event
      }
      let firstResponder = window.firstResponder
      let isTextInput: Bool
      let hasActiveTextSelection: Bool
      if let textView = firstResponder as? NSTextView {
        isTextInput = textView.isEditable
        hasActiveTextSelection = textView.selectedRange().length > 0
      } else {
        isTextInput = false
        hasActiveTextSelection = false
      }

      let isInsideAsk: Bool
      if window is NonActivatingTaflaPanel {
        isInsideAsk = true
      } else if let responderView = firstResponder as? NSView {
        if let hostingRoot = askSurfaceHostingRoot(from: hostView) {
          isInsideAsk = responderView.isDescendant(of: hostingRoot)
        } else {
          isInsideAsk = true
        }
      } else {
        // Window itself is first responder (no text editor active).
        isInsideAsk = true
      }

      let context = AskKeyboardShortcutPolicy.Context(
        isSelectionActive: isSelectionActive,
        hasSelectedMessages: hasSelectedMessages,
        hasSelectableMessages: hasSelectableMessages,
        isTextInputFirstResponder: isTextInput,
        hasActiveTextSelection: hasActiveTextSelection,
        isResponderInsideAsk: isInsideAsk)

      guard
        let action = AskKeyboardShortcutPolicy.resolve(
          charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
          keyCode: event.keyCode,
          modifiers: event.modifierFlags,
          context: context)
      else {
        return event
      }
      onAction?(action)
      return nil
    }

    private func askSurfaceHostingRoot(from view: NSView) -> NSView? {
      var cursor: NSView? = view
      while let current = cursor {
        if current is AskDockAnchorView { return current }
        cursor = current.superview
      }
      return view.window?.contentView
    }
  }
}

/// The composer slot shared by both scopes: attachment chips, the naturally
/// growing draft editor with attachment paste routing, the attach control,
/// and Send/Stop. Stop cancels the turn; it never hides the surface.
struct AskConversationComposer: View {
  @ObservedObject var store: AskAttachmentStore
  @Binding var draft: String
  @EnvironmentObject private var themeManager: ThemeManager
  var isBusy: Bool
  var canSend: Bool
  var placeholder: String
  var identifierPrefix: String
  var draftAccessibilityIdentifier: String
  var submitAccessibilityIdentifier: String
  var onSend: () -> Void
  var onStop: () -> Void

  @State private var inputError: String?

  var body: some View {
    let tokens = themeManager.skin.tokens
    VStack(alignment: .leading, spacing: 4) {
      AskAttachmentChipsView(
        store: store, tokens: tokens, identifierPrefix: identifierPrefix)
      if let inputError {
        Text(inputError)
          .font(.system(size: 10.5))
          .foregroundStyle(.red)
          .lineLimit(2)
          .accessibilityIdentifier("\(identifierPrefix).attachmentError")
      }
      HStack(alignment: .bottom, spacing: 8) {
        AskAttachmentMenu(
          store: store, tokens: tokens, identifierPrefix: identifierPrefix,
          onError: { inputError = $0 })
        ZStack(alignment: .topLeading) {
          if draft.isEmpty {
            Text(placeholder)
              .font(.callout)
              .foregroundStyle(.tertiary)
              .padding(.top, 2)
              .padding(.leading, 5)
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
          AskDraftEditor(
            text: $draft,
            isEnabled: !isBusy,
            onSubmit: onSend,
            attachmentPasteHandler: { pasteboard in
              AskAttachmentInput.handlePaste(
                pasteboard, store: store, onError: { inputError = $0 })
            },
            accessibilityIdentifier: draftAccessibilityIdentifier
          )
          .font(.callout)
          .scrollContentBackground(.hidden)
          .frame(minHeight: AskDraftEditor.minHeight, maxHeight: AskDraftEditor.maxHeight)
          .fixedSize(horizontal: false, vertical: true)
          .disabled(isBusy)
          .accessibilityLabel(placeholder)
        }
        if isBusy {
          Button("Stop", action: onStop)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("\(identifierPrefix).stop")
        } else {
          Button("Ask", action: onSend)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canSend)
            .accessibilityIdentifier(submitAccessibilityIdentifier)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(.quaternary.opacity(0.55))
      }
      .overlay {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
      }
    }
    .padding(.horizontal, 12)
    .onDrop(of: [.fileURL, .png, .tiff, .image], isTargeted: nil) { providers in
      handleDrop(providers)
      return true
    }
  }

  /// Drops land here when they miss the draft text view itself. File URLs
  /// keep their identity; raw image data is staged like a paste.
  private func handleDrop(_ providers: [NSItemProvider]) {
    for provider in providers {
      if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        _ = provider.loadObject(ofClass: NSURL.self) { reading, _ in
          guard let url = (reading as? URL) ?? (reading as? NSURL).map({ $0 as URL }) else {
            return
          }
          Task { @MainActor in
            AskAttachmentInput.attach(urls: [url], store: store, onError: { inputError = $0 })
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.png.identifier) {
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) {
          data, _ in
          guard let data, !data.isEmpty else { return }
          Task { @MainActor in
            do {
              _ = try await store.stageImage(data: data, fileExtension: "png")
            } catch {
              inputError = error.localizedDescription
            }
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.tiff.identifier) {
          data, _ in
          guard let data, !data.isEmpty else { return }
          Task { @MainActor in
            do {
              _ = try await store.stageImage(data: data, fileExtension: "tiff")
            } catch {
              inputError = error.localizedDescription
            }
          }
        }
      }
    }
  }
}

/// Pure formatter for the D5 active target label (`model · host` for API-key
/// endpoints, or `Grok` / `Codex` / `On-device` for account / local MLX lanes).
enum AskTargetLabel {
  static func format(
    provider: AskProvider,
    model: String,
    endpoint: String
  ) -> String {
    switch provider {
    case .grok:
      return "Grok"
    case .codex:
      return "Codex"
    case .onDevice:
      return "On-device"
    case .apiKey:
      let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
      let host = hostDisplay(from: endpoint)
      switch (cleanModel.isEmpty, host) {
      case (false, let host?):
        return "\(cleanModel) · \(host)"
      case (false, nil):
        return cleanModel
      case (true, let host?):
        return host
      case (true, nil):
        return "Not configured"
      }
    }
  }

  static func hostDisplay(from endpoint: String) -> String? {
    let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let url = URL(string: trimmed), let host = url.host, !host.isEmpty
    else { return nil }
    let scheme = url.scheme?.lowercased()
    if let port = url.port {
      let isDefaultPort =
        (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
      if !isDefaultPort {
        return "\(host):\(port)"
      }
    }
    return host
  }
}

/// Pure formatting helpers for Ask thread history items and context-drift
/// detection so the header chrome stays clean and directly unit-testable.
enum AskHistoryPresentation {
  static func title(for record: AskHistoryRecord, maxLength: Int = 48) -> String {
    guard
      let firstPrompt = record.turns.first(where: {
        $0.role == .user || $0.role == .dictation
      })?.text
    else { return "New conversation" }
    let compact = firstPrompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !compact.isEmpty else { return "New conversation" }
    guard compact.count > maxLength else { return compact }
    return String(compact.prefix(max(1, maxLength - 1))) + "…"
  }

  static func turnCountLabel(for count: Int) -> String {
    switch count {
    case 0: return "Empty"
    case 1: return "1 turn"
    default: return "\(count) turns"
    }
  }

  static func relativeTimestamp(for date: Date, relativeTo now: Date = Date()) -> String {
    let delta = now.timeIntervalSince(date)
    if abs(delta) < 60 {
      return "Just now"
    }
    if abs(delta) < 7 * 86_400 {
      let formatter = RelativeDateTimeFormatter()
      formatter.unitsStyle = .abbreviated
      return formatter.localizedString(for: date, relativeTo: now)
    }
    return date.formatted(date: .abbreviated, time: .shortened)
  }

  static func menuLabel(for record: AskHistoryRecord, relativeTo now: Date = Date()) -> String {
    let heading = title(for: record)
    let turns = turnCountLabel(for: record.turns.count)
    let when = relativeTimestamp(for: record.updatedAt, relativeTo: now)
    return "\(heading) — \(turns) · \(when)"
  }
}

enum AskContextMembership {
  /// Returns the display name of the active editor file when it is NOT covered
  /// by the thread's immutable context, or `nil` when the file is in context
  /// (or no editable buffer is open).
  static func activeFileOutsideContext(
    context: AskContext,
    hasEditableBuffer: Bool,
    activeDocument: DocumentRef?,
    activeDraftID: UUID?,
    activeTitle: String
  ) -> String? {
    guard hasEditableBuffer else { return nil }
    if let activeDocument {
      let activeURL = AskContext.canonicalURL(activeDocument.url)
      if context.files.contains(where: { $0.url.path == activeURL.path }) {
        return nil
      }
      if context.roots.contains(where: { WorkspaceScanner.contains(activeURL, in: $0) }) {
        return nil
      }
      return activeDocument.url.lastPathComponent
    }
    if let activeDraftID, context.draftID == activeDraftID {
      return nil
    }
    let trimmed = activeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "Untitled" : trimmed
  }
}

/// Provider menu, active target (`model · host`) label, and readiness chip —
/// the ONE header row the assembled surface carries.
struct AskProviderHeader: View {
  @ObservedObject var grokAccount: GrokAccount
  @ObservedObject var codexAccount: CodexAccount
  var apiKey: String
  var apiKeyProvider: CompletionProviderShape
  var readinessContext: AskEndpointContext?
  var activeProvider: AskProvider? = nil
  var model: String = ""
  var endpoint: String = ""
  var isStreaming: Bool
  var compact: Bool = false
  var openProviderSettings: @MainActor () -> Void = {
    _ = PensieveSettingsWindowController.shared.show(section: .ai)
  }
  @EnvironmentObject private var themeManager: ThemeManager

  private var provider: AskProvider {
    if let activeProvider { return activeProvider }
    if grokAccount.snapshot.askUsesGrok {
      return grokAccount.snapshot.askProvider(apiKey: apiKey)
    }
    return codexAccount.snapshot.askProvider(apiKey: apiKey)
  }

  private var targetLabel: String {
    let resolvedModel = model.isEmpty ? (readinessContext?.model ?? "") : model
    let resolvedEndpoint = endpoint.isEmpty ? (readinessContext?.endpoint ?? "") : endpoint
    return AskTargetLabel.format(
      provider: provider, model: resolvedModel, endpoint: resolvedEndpoint)
  }

  var body: some View {
    providerMenu
    targetChip
    readinessChip
  }

  private var providerMenu: some View {
    let grok = grokAccount.snapshot
    let codex = codexAccount.snapshot
    let menuTitle =
      provider == .onDevice
      ? "On-device"
      : (grok.askUsesGrok ? "Grok" : (codex.askUsesCodex ? "Codex" : apiKeyProvider.displayName))
    return Menu {
      Button {
        Task {
          if grok.askUsesGrok {
            await grokAccount.useAPIKeyProviderForAsk(apiKeyProvider)
          } else {
            await codexAccount.useAPIKeyProviderForAsk(apiKeyProvider)
          }
        }
      } label: {
        providerItemLabel(
          "\(apiKeyProvider.displayName) (API key)",
          isSelected: !grok.askUsesGrok && !codex.askUsesCodex)
      }
      Button {
        Task { await grokAccount.useGrokForAsk() }
      } label: {
        providerItemLabel("Grok (xAI account)", isSelected: grok.askUsesGrok)
      }
      .disabled(!grok.isSignedIn)
      Button {
        Task { await codexAccount.useCodexForAsk() }
      } label: {
        providerItemLabel("Codex (OpenAI account)", isSelected: codex.askUsesCodex)
      }
      .disabled(!codex.isSignedIn)
      if !grok.isSignedIn || !codex.isSignedIn {
        Divider()
        if !grok.isSignedIn {
          Button("Sign In to Grok…") { openProviderSettings() }
        }
        if !codex.isSignedIn {
          Button("Sign In to Codex…") { openProviderSettings() }
        }
      }
    } label: {
      Text(menuTitle)
        .font(.system(size: 10.5))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .overlay(statusCapsule)
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .disabled(isStreaming)
    .help("Choose which provider answers Ask")
    .accessibilityIdentifier("pensieve.ask.provider")
  }

  private var targetChip: some View {
    let tooltip: String
    if case .apiKey = provider {
      let m = model.isEmpty ? (readinessContext?.model ?? "") : model
      let e = endpoint.isEmpty ? (readinessContext?.endpoint ?? "") : endpoint
      tooltip = "Active target: \(m) (\(e))"
    } else {
      tooltip = "Active target: \(targetLabel)"
    }
    return Text(targetLabel)
      .font(.system(size: 10.5, design: .monospaced))
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.middle)
      .frame(maxWidth: compact ? 150 : 240, alignment: .leading)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(.quaternary.opacity(0.45))
      }
      .help(tooltip)
      .accessibilityLabel("Target \(targetLabel)")
      .accessibilityIdentifier("pensieve.ask.target")
  }

  @ViewBuilder
  private func providerItemLabel(_ title: String, isSelected: Bool) -> some View {
    if isSelected {
      Label(title, systemImage: "checkmark")
    } else {
      Text(title)
    }
  }

  @ViewBuilder
  private var readinessChip: some View {
    let ready = AskReadiness.isReady(provider, context: readinessContext)
    let label = AskReadiness.chipLabel(for: provider, context: readinessContext)
    Group {
      if compact {
        Circle().fill(ready ? Color.green : warningColor).frame(width: 7, height: 7)
      } else {
        Text(label)
          .font(.system(size: 10.5))
          .foregroundStyle(ready ? AnyShapeStyle(.secondary) : AnyShapeStyle(warningColor))
          .lineLimit(1)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .overlay(statusCapsule)
      }
    }
    .help(ready ? label : AskReadiness.notReadyMessage(for: provider))
    .accessibilityLabel(label)
    .accessibilityIdentifier("pensieve.ask.ready")
  }

  private var statusCapsule: some View {
    RoundedRectangle(cornerRadius: 5, style: .continuous)
      .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
  }

  private var warningColor: Color {
    Color(themeManager.skin.tokens.warning.nsColor)
  }
}
