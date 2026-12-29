import AppKit
import SwiftUI

enum StreamScrollFollowAction: Equatable, Sendable {
  case none
  case scrollToLiveEdge
}

/// Viewport follow for a streaming transcript. Content growth moves the
/// viewport only while the reader is on the live edge. Scrolling upward
/// pauses follow. Jump to latest is enough to resume it, even when the
/// viewport is still above the tail. Finishing the stream leaves a paused
/// reader where they are.
struct StreamScrollFollowState: Equatable, Sendable {
  enum Event: Equatable, Sendable {
    case contentChanged
    case userScrollBegan
    case userViewportChanged(isAtLiveEdge: Bool)
    case userScrollEnded(isAtLiveEdge: Bool)
    case jumpToLatest
    case threadChanged
    case streamFinished
  }

  private(set) var followingLive = true
  var showsJumpToLatest: Bool { !followingLive }

  static let jumpToLatestTitle = "Jump to latest"

  mutating func handle(_ event: Event) -> StreamScrollFollowAction {
    switch event {
    case .contentChanged:
      return followingLive ? .scrollToLiveEdge : .none
    case .userScrollBegan:
      followingLive = false
      return .none
    case .userViewportChanged:
      return .none
    case .userScrollEnded(let isAtLiveEdge):
      followingLive = isAtLiveEdge
      return .none
    case .jumpToLatest, .threadChanged:
      followingLive = true
      return .scrollToLiveEdge
    case .streamFinished:
      return .none
    }
  }

  static func followTailAfterScroll(
    contentBottom: CGFloat, viewportHeight: CGFloat, slack: CGFloat = 40
  ) -> Bool {
    contentBottom <= viewportHeight + slack
  }
}

enum BubbleTextDisposition: Equatable, Sendable {
  case inline
  case headPreview(headUTF8: Int)

  var sharesListSelectionOverlay: Bool {
    switch self {
    case .inline: return true
    case .headPreview: return false
    }
  }
}

enum OversizedBubblePolicy {
  static let inlineUTF8Cap = 65_536
  static let headPreviewUTF8 = 16_384

  static func disposition(utf8Count: Int) -> BubbleTextDisposition {
    utf8Count <= inlineUTF8Cap ? .inline : .headPreview(headUTF8: headPreviewUTF8)
  }

  static func headPreview(_ source: String, utf8Limit: Int) -> String {
    guard source.utf8.count > utf8Limit else { return source }
    var limit = utf8Limit
    while limit > 0 {
      let end = source.utf8.index(source.utf8.startIndex, offsetBy: limit)
      if let text = String(source.utf8[..<end]) { return text }
      limit -= 1
    }
    return ""
  }
}

/// Pins the scroll document to the viewport. A long token scrolls inside its
/// bubble instead of widening the transcript.
enum AskTranscriptWidthPolicy {
  static let listPadding: CGFloat = 20
  static let minimumReadable: CGFloat = 280

  static func documentWidth(for containerWidth: CGFloat) -> CGFloat {
    max(minimumReadable, containerWidth > 0 ? containerWidth : minimumReadable)
  }

  static func contentWidth(for containerWidth: CGFloat) -> CGFloat {
    max(0, containerWidth - listPadding * 2)
  }
}

struct AskTranscriptWindow: Equatable, Sendable {
  static let pageSize = 120
  var budget: Int = pageSize

  mutating func reset() { budget = Self.pageSize }

  mutating func revealEarlier() { budget += Self.pageSize }

  func visibleCount(total: Int) -> Int { min(max(total, 0), budget) }

  func hiddenCount(total: Int) -> Int { max(0, total - budget) }

  func visibleRange(total: Int) -> Range<Int> {
    let start = max(0, total - visibleCount(total: total))
    return start..<max(total, 0)
  }
}

struct AskTranscriptTurn: Identifiable, Equatable, Sendable {
  var id: String
  var latestSource: String
  var publishedSource: String
  var isStreaming: Bool
  var generation: UInt64
}

struct AskTranscriptRenderedTurn: Identifiable, Equatable, Sendable {
  var id: String
  var document: AskMarkdownDocument
  var isStreaming: Bool
  var disposition: BubbleTextDisposition
  var sharesListSelection: Bool
  var excerpt: String
  /// Who said it ("You" / "Pensieve" / "Dictation"). Empty when the pure
  /// engine produced the turn without scope context.
  var roleLabel: String = ""
  /// Monotonic text revision used to key the prose attributed-string cache.
  var revision: UInt64 = 0
}

struct AskTranscriptSnapshot: Equatable, Sendable {
  var turns: [AskTranscriptRenderedTurn]
  var hiddenCount: Int
  var totalCount: Int
  var showsJumpToLatest: Bool
  var jumpTitle: String
  var scrollRequests: Int
}

/// Transcript policies that do not belong in a view body: coalesce, cache,
/// follow-tail and the bounded render window. Every turn stays in `turns`.
struct AskTranscriptEngine: Equatable, Sendable {
  private(set) var cache = AskMarkdownCache()
  private(set) var scheduler = AskMarkdownStreamScheduler()
  private(set) var follow = StreamScrollFollowState()
  private(set) var window = AskTranscriptWindow()
  private(set) var turns: [AskTranscriptTurn] = []
  private(set) var scrollRequests = 0
  private var streamingID: String?

  mutating func complete(id: String, source: String, generation: UInt64) {
    cache.observe(id: id, generation: generation)
    _ = cache.finish(id: id, source: source, generation: generation)
    upsert(
      AskTranscriptTurn(
        id: id,
        latestSource: source,
        publishedSource: source,
        isStreaming: false,
        generation: generation))
  }

  @discardableResult
  mutating func ingest(
    id: String, text: String, generation: UInt64, at time: TimeInterval, isFinal: Bool
  ) -> AskStreamPublication? {
    if streamingID != id {
      flushPendingPublication()
      scheduler = AskMarkdownStreamScheduler()
      streamingID = id
    }
    cache.observe(id: id, generation: generation)
    guard
      let publication = scheduler.ingest(
        text: text, generation: generation, at: time, isFinal: isFinal)
    else {
      guard generation == scheduler.acceptedGeneration else { return nil }
      if let index = turns.firstIndex(where: { $0.id == id }) {
        turns[index].latestSource = text
        turns[index].generation = generation
        turns[index].isStreaming = !isFinal
      } else {
        turns.append(
          AskTranscriptTurn(
            id: id,
            latestSource: text,
            publishedSource: "",
            isStreaming: !isFinal,
            generation: generation))
      }
      return nil
    }
    _ = cache.finish(id: id, source: publication.text, generation: publication.generation)
    upsert(
      AskTranscriptTurn(
        id: id,
        latestSource: text,
        publishedSource: publication.text,
        isStreaming: !publication.isFinal,
        generation: publication.generation))
    noteContentChanged()
    return publication
  }

  @discardableResult
  mutating func advanceScheduler(to time: TimeInterval, id: String) -> AskStreamPublication? {
    guard let publication = scheduler.advance(to: time) else { return nil }
    _ = cache.finish(id: id, source: publication.text, generation: publication.generation)
    if let index = turns.firstIndex(where: { $0.id == id }) {
      turns[index].publishedSource = publication.text
    }
    noteContentChanged()
    return publication
  }

  mutating func userScrolledUp() {
    _ = follow.handle(.userScrollBegan)
  }

  mutating func userScrollEnded(isAtLiveEdge: Bool) {
    _ = follow.handle(.userScrollEnded(isAtLiveEdge: isAtLiveEdge))
  }

  mutating func jumpToLatest() {
    if follow.handle(.jumpToLatest) == .scrollToLiveEdge {
      scrollRequests += 1
    }
  }

  mutating func streamFinished() {
    _ = follow.handle(.streamFinished)
  }

  mutating func revealEarlier() {
    window.revealEarlier()
  }

  mutating func replaceThread() {
    window.reset()
    if follow.handle(.threadChanged) == .scrollToLiveEdge {
      scrollRequests += 1
    }
  }

  func snapshot() -> AskTranscriptSnapshot {
    let range = window.visibleRange(total: turns.count)
    let visible = turns[range].map { turn in
      let document =
        cache.document(id: turn.id)
        ?? AskMarkdownDocument(source: turn.publishedSource, blocks: [])
      let disposition = OversizedBubblePolicy.disposition(utf8Count: document.source.utf8.count)
      let excerpt: String
      if case .headPreview(let limit) = disposition {
        excerpt = OversizedBubblePolicy.headPreview(document.source, utf8Limit: limit)
      } else {
        excerpt = document.source
      }
      return AskTranscriptRenderedTurn(
        id: turn.id,
        document: document,
        isStreaming: turn.isStreaming,
        disposition: disposition,
        sharesListSelection: disposition.sharesListSelectionOverlay,
        excerpt: excerpt,
        revision: turn.generation)
    }
    return AskTranscriptSnapshot(
      turns: visible,
      hiddenCount: window.hiddenCount(total: turns.count),
      totalCount: turns.count,
      showsJumpToLatest: follow.showsJumpToLatest,
      jumpTitle: StreamScrollFollowState.jumpToLatestTitle,
      scrollRequests: scrollRequests)
  }

  private mutating func flushPendingPublication() {
    guard let streamingID, let pending = scheduler.pending else { return }
    let generation = scheduler.acceptedGeneration
    cache.observe(id: streamingID, generation: generation)
    _ = cache.finish(id: streamingID, source: pending, generation: generation)
    if let index = turns.firstIndex(where: { $0.id == streamingID }) {
      turns[index].publishedSource = pending
      turns[index].latestSource = pending
    }
  }

  private mutating func noteContentChanged() {
    if follow.handle(.contentChanged) == .scrollToLiveEdge {
      scrollRequests += 1
    }
  }

  private mutating func upsert(_ turn: AskTranscriptTurn) {
    if let index = turns.firstIndex(where: { $0.id == turn.id }) {
      turns[index] = turn
    } else {
      turns.append(turn)
    }
  }
}

/// Scrolling transcript list. `Jump to latest` is intentionally anchored
/// OUTSIDE the `ScrollView` (on the viewport container in
/// `AskConversationTranscript`), never here on the scrolling document.
struct AskTranscriptView: View {
  var snapshot: AskTranscriptSnapshot
  var tokens: ThemeTokens
  var containerWidth: CGFloat
  var revealedTurnIDs: Set<String> = []
  var onRevealEarlier: () -> Void = {}
  var onRevealTurn: (String) -> Void = { _ in }
  var selectsMessages = false
  var selectedMessageIDs: Set<String> = []
  var onSelectMessage: (String, Bool) -> Void = { _, _ in }
  var onBeginSelectionWithMessage: (String) -> Void = { _ in }
  var onCopyMessage: (AskTranscriptRenderedTurn, AskCopyFormat) -> Void = { _, _ in }
  var onSaveMessageAsNote: ((AskTranscriptRenderedTurn) -> Void)? = nil

  var body: some View {
    // Lazy inside the caller's scroll view. The snapshot is already a bounded
    // window; this stack does not materialize the hidden history.
    LazyVStack(alignment: .leading, spacing: 12) {
      if snapshot.hiddenCount > 0 {
        Button(action: onRevealEarlier) {
          Text(earlierTitle)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(nsColor: tokens.muted.nsColor))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show earlier messages")
      }
      ForEach(snapshot.turns) { turn in
        AskTranscriptTurnRow(
          turn: turn,
          tokens: tokens,
          containerWidth: containerWidth,
          isRevealed: revealedTurnIDs.contains(turn.id),
          selectsMessages: selectsMessages,
          isSelected: selectedMessageIDs.contains(turn.id),
          onRevealTurn: onRevealTurn,
          onSelectMessage: onSelectMessage,
          onBeginSelectionWithMessage: onBeginSelectionWithMessage,
          onCopyMessage: onCopyMessage,
          onSaveMessageAsNote: onSaveMessageAsNote
        )
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(
      maxWidth: AskTranscriptWidthPolicy.documentWidth(for: containerWidth), alignment: .topLeading
    )
    .clipped()
  }

  private var earlierTitle: String {
    let count = snapshot.hiddenCount
    return "Show earlier · \(count) turn\(count == 1 ? "" : "s")"
  }
}

/// Unary per-turn row struct giving each turn its own SwiftUI invalidation
/// scope, full-card click selection in Select Messages mode, and a
/// non-overlapping action bar under every completed turn (including >64 KiB
/// `headPreview` and `plainFallback` turns).
private struct AskTranscriptTurnRow: View {
  let turn: AskTranscriptRenderedTurn
  let tokens: ThemeTokens
  let containerWidth: CGFloat
  let isRevealed: Bool
  let selectsMessages: Bool
  let isSelected: Bool
  let onRevealTurn: (String) -> Void
  let onSelectMessage: (String, Bool) -> Void
  let onBeginSelectionWithMessage: (String) -> Void
  let onCopyMessage: (AskTranscriptRenderedTurn, AskCopyFormat) -> Void
  let onSaveMessageAsNote: ((AskTranscriptRenderedTurn) -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      roleHeader
      contentBody
        .allowsHitTesting(!selectsMessages)
      if !turn.isStreaming && !selectsMessages {
        AskMessageActionBar(
          turn: turn,
          tokens: tokens,
          isOversizedCollapsed: isOversizedCollapsed,
          onCopyMarkdown: { onCopyMessage(turn, .markdown) },
          onCopyPlain: { onCopyMessage(turn, .plainText) },
          onSelect: { onBeginSelectionWithMessage(turn.id) }
        )
      }
    }
    .padding(selectsMessages ? 9 : 0)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      if selectsMessages {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(
            Color(nsColor: tokens.legibleAccent).opacity(isSelected ? 0.12 : 0.03)
          )
      }
    }
    .overlay {
      if selectsMessages {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(
            isSelected
              ? Color(nsColor: tokens.legibleAccent).opacity(0.8)
              : Color(nsColor: tokens.border.nsColor).opacity(0.55),
            lineWidth: isSelected ? 1.5 : 1)
      }
    }
    .overlay {
      if selectsMessages {
        Button {
          let shiftHeld =
            NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            || NSEvent.modifierFlags.contains(.shift)
          onSelectMessage(turn.id, shiftHeld)
        } label: {
          Color.clear
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          isSelected
            ? "Deselect \(turn.roleLabel.isEmpty ? "message" : turn.roleLabel) message"
            : "Select \(turn.roleLabel.isEmpty ? "message" : turn.roleLabel) message"
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("pensieve.ask.select.\(turn.id)")
      }
    }
    .contextMenu {
      if !turn.isStreaming {
        Button("Copy Markdown", systemImage: "doc.on.doc") {
          onCopyMessage(turn, .markdown)
        }
        Button("Copy Plain Text", systemImage: "text.alignleft") {
          onCopyMessage(turn, .plainText)
        }
        Divider()
        Button(
          isSelected ? "Deselect Message" : "Select Message",
          systemImage: isSelected ? "checkmark.circle.fill" : "checkmark.circle"
        ) {
          if selectsMessages {
            onSelectMessage(turn.id, false)
          } else {
            onBeginSelectionWithMessage(turn.id)
          }
        }
        if let onSaveMessageAsNote {
          Button("Save Message as Note…", systemImage: "doc.badge.plus") {
            onSaveMessageAsNote(turn)
          }
        }
      }
    }
    .accessibilityIdentifier(
      turn.isStreaming ? "pensieve.ask.stream" : "pensieve.ask.turn.\(turn.id)")
  }

  private var isOversizedCollapsed: Bool {
    if case .headPreview = turn.disposition {
      return !isRevealed
    }
    return false
  }

  private var effectiveContentWidth: CGFloat {
    let base = AskTranscriptWidthPolicy.contentWidth(for: containerWidth)
    return max(0, base - (selectsMessages ? 18 : 0))
  }

  @ViewBuilder
  private var roleHeader: some View {
    if selectsMessages {
      HStack(spacing: 6) {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(Color(nsColor: tokens.legibleAccent))
        Text(turn.roleLabel.isEmpty ? "Message" : turn.roleLabel)
          .foregroundStyle(Color(nsColor: tokens.muted.nsColor))
        Spacer(minLength: 0)
        if isSelected {
          Text("Selected")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color(nsColor: tokens.legibleAccent))
        }
      }
      .font(.system(size: 10.5, weight: .medium))
    } else if !turn.roleLabel.isEmpty {
      Text(turn.roleLabel)
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(Color(nsColor: tokens.muted.nsColor))
        .accessibilityAddTraits(.isHeader)
    }
  }

  @ViewBuilder
  private var contentBody: some View {
    if turn.document.blocks.isEmpty {
      // The first off-main parse for this revision has not landed yet (or the
      // text is genuinely block-free); show the bounded plain text instead
      // of parsing here or rendering blank.
      AskPlainFallbackTurnView(turn: turn, tokens: tokens)
    } else {
      switch turn.disposition {
      case .inline:
        AskMarkdownView(
          document: turn.document,
          tokens: tokens,
          containerWidth: effectiveContentWidth,
          turnID: turn.id,
          revision: turn.revision,
          showsCaret: turn.isStreaming,
          isSelectionMode: selectsMessages)
      case .headPreview:
        if isRevealed {
          AskMarkdownView(
            document: turn.document,
            tokens: tokens,
            containerWidth: effectiveContentWidth,
            turnID: turn.id,
            revision: turn.revision,
            showsCaret: turn.isStreaming,
            isSelectionMode: selectsMessages)
        } else {
          VStack(alignment: .leading, spacing: 6) {
            Text(turn.excerpt)
              .font(.system(size: 13))
              .foregroundStyle(Color(nsColor: tokens.text.nsColor))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
            Button("Show full message") { onRevealTurn(turn.id) }
              .buttonStyle(.plain)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(Color(nsColor: tokens.legibleAccent))
          }
        }
      }
    }
  }
}

private struct AskPlainFallbackTurnView: View {
  let turn: AskTranscriptRenderedTurn
  let tokens: ThemeTokens

  var body: some View {
    HStack(alignment: .bottom, spacing: 2) {
      Text(turn.excerpt.isEmpty && turn.isStreaming ? "…" : turn.excerpt)
        .font(.system(size: 13))
        .foregroundStyle(Color(nsColor: tokens.text.nsColor))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
      if turn.isStreaming {
        Rectangle()
          .fill(Color(nsColor: tokens.warning.nsColor))
          .frame(width: 7, height: 15)
          .accessibilityLabel("Streaming")
      }
    }
  }
}

/// Non-overlapping footer action bar below EVERY completed message (including
/// oversized >64 KiB `headPreview` and `plainFallback` turns).
private struct AskMessageActionBar: View {
  let turn: AskTranscriptRenderedTurn
  let tokens: ThemeTokens
  let isOversizedCollapsed: Bool
  let onCopyMarkdown: () -> Void
  let onCopyPlain: () -> Void
  let onSelect: () -> Void

  @State private var copiedKind: AskCopyFormat?
  @State private var feedbackGeneration = 0

  var body: some View {
    let muted = Color(nsColor: tokens.muted.nsColor)
    let accent = Color(nsColor: tokens.legibleAccent)
    let hasContent = !turn.document.copyableSource.isEmpty

    HStack(spacing: 10) {
      Button {
        guard hasContent else { return }
        onCopyMarkdown()
        copiedKind = .markdown
        feedbackGeneration += 1
      } label: {
        Label(
          copiedKind == .markdown ? "Copied" : "Copy",
          systemImage: copiedKind == .markdown ? "checkmark" : "doc.on.doc"
        )
        .foregroundStyle(copiedKind == .markdown ? accent : muted)
      }
      .buttonStyle(.plain)
      .disabled(!hasContent)
      .help("Copy full Markdown source")
      .accessibilityLabel(copiedKind == .markdown ? "Copied Markdown" : "Copy Markdown")
      .accessibilityIdentifier("pensieve.ask.turn.copy.\(turn.id)")

      Button {
        guard hasContent else { return }
        onCopyPlain()
        copiedKind = .plainText
        feedbackGeneration += 1
      } label: {
        Label(
          copiedKind == .plainText ? "Copied" : "Copy Plain",
          systemImage: copiedKind == .plainText ? "checkmark" : "text.alignleft"
        )
        .foregroundStyle(copiedKind == .plainText ? accent : muted)
      }
      .buttonStyle(.plain)
      .disabled(!hasContent)
      .help("Copy plain text without Markdown formatting")
      .accessibilityLabel(copiedKind == .plainText ? "Copied plain text" : "Copy plain text")
      .accessibilityIdentifier("pensieve.ask.turn.copyPlain.\(turn.id)")

      Button(action: onSelect) {
        Label("Select", systemImage: "checkmark.circle")
          .foregroundStyle(muted)
      }
      .buttonStyle(.plain)
      .help("Select messages to copy or save as a note")
      .accessibilityIdentifier("pensieve.ask.turn.beginSelect.\(turn.id)")

      if isOversizedCollapsed {
        Text("Full copy ready")
          .foregroundStyle(muted.opacity(0.85))
      }

      Spacer(minLength: 0)
    }
    .font(.system(size: 10.5, weight: .medium))
    .padding(.top, 2)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("pensieve.ask.turn.actions.\(turn.id)")
    .task(id: feedbackGeneration) {
      guard feedbackGeneration > 0 else { return }
      try? await Task.sleep(for: .milliseconds(1500))
      guard !Task.isCancelled else { return }
      copiedKind = nil
    }
  }
}
