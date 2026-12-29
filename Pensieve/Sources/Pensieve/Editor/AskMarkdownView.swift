import AppKit
import SwiftUI

/// Turns a parsed link into an actionable attributed run. No I/O and no parse.
///
/// The link is an AppKit attribute. SwiftUI's `AttributeScopes` link subscript
/// crashes the current compiler (bindOverloadType), so the run stays on
/// `NSAttributedString` and is bridged cleanly into AppKit / SwiftUI.
enum AskMarkdownPresentation {
  static func run(_ value: String, font: NSFont, color: NSColor) -> NSMutableAttributedString {
    NSMutableAttributedString(
      string: value,
      attributes: [
        .font: font,
        .foregroundColor: color,
      ])
  }

  static func attachLink(_ piece: NSMutableAttributedString, url: String) {
    guard piece.length > 0 else { return }
    guard let destination = URL(string: url), destination.scheme != nil else { return }
    let range = NSRange(location: 0, length: piece.length)
    piece.addAttribute(.link, value: destination, range: range)
    piece.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
  }
}

/// Top-level block budget for one message. A multi-thousand-block answer
/// renders its first page and reveals more on demand — the outer lazy turn
/// list cannot virtualize a single huge message, so the message bounds
/// itself. The exact source stays whole for selection and Copy.
enum AskMarkdownBlockPaging {
  static let pageSize = 120
}

// MARK: - Segment Grouping (Prose vs Rich Interactive Cards)

/// Groups contiguous prose blocks (paragraphs, headings, lists, tasks, simple
/// blockquotes, thematic breaks) into ONE continuous selectable segment so the
/// reader can drag-select fluidly across an entire multi-paragraph answer,
/// while keeping fenced code blocks, tables, and callouts as dedicated cards
/// with their own copy controls and horizontal scroll viewports.
enum AskMarkdownSegmentKind: Equatable, Sendable {
  case prose([AskMarkdownBlock])
  case code(language: String?, content: String)
  case table(header: [AskMarkdownText], rows: [[AskMarkdownText]], columnCount: Int)
  case callout(kind: AskCalloutKind, children: [AskMarkdownBlock])
  case richBlockquote(children: [AskMarkdownBlock])
}

struct AskMarkdownSegment: Identifiable, Equatable, Sendable {
  let index: Int
  let kind: AskMarkdownSegmentKind

  var id: Int { index }

  static func segments(from blocks: [AskMarkdownBlock]) -> [AskMarkdownSegment] {
    var result: [AskMarkdownSegment] = []
    var proseBuffer: [AskMarkdownBlock] = []

    func flushProse() {
      guard !proseBuffer.isEmpty else { return }
      result.append(AskMarkdownSegment(index: result.count, kind: .prose(proseBuffer)))
      proseBuffer.removeAll(keepingCapacity: true)
    }

    for block in blocks {
      if isProseCompatible(block) {
        proseBuffer.append(block)
      } else {
        flushProse()
        switch block {
        case .code(let language, let content):
          result.append(
            AskMarkdownSegment(
              index: result.count, kind: .code(language: language, content: content)))
        case .table(let header, let rows, let columnCount):
          result.append(
            AskMarkdownSegment(
              index: result.count,
              kind: .table(header: header, rows: rows, columnCount: columnCount)))
        case .callout(let kind, _, let children):
          result.append(
            AskMarkdownSegment(
              index: result.count, kind: .callout(kind: kind, children: children)))
        case .blockquote(_, let children):
          result.append(
            AskMarkdownSegment(
              index: result.count, kind: .richBlockquote(children: children)))
        default:
          proseBuffer.append(block)
        }
      }
    }
    flushProse()
    return result
  }

  private static func isProseCompatible(_ block: AskMarkdownBlock) -> Bool {
    switch block {
    case .paragraph, .heading, .bullet, .ordered, .task, .thematicBreak:
      return true
    case .blockquote(_, let children):
      return children.allSatisfy(isProseCompatible)
    case .code, .table, .callout:
      return false
    }
  }
}

// MARK: - Attributed Prose Renderer + Bounded LRU Cache

extension NSAttributedString.Key {
  static let askBlockquoteDepth = NSAttributedString.Key("pensieve.ask.blockquoteDepth")
  static let askInlineCodePill = NSAttributedString.Key("pensieve.ask.inlineCodePill")
  static let askThematicBreak = NSAttributedString.Key("pensieve.ask.thematicBreak")
}

struct AskProseThemeFingerprint: Hashable, Sendable {
  let mode: Int
  let isDarkScheme: Bool
  let previewFamily: String
  let previewHeadingFamily: String
  let monoFamily: String
  let textCSS: String
  let mutedCSS: String
  let accentCSS: String
  let inlineCodeCSS: String
  let codeBackgroundCSS: String
  let borderCSS: String
  let sourceCSS: String

  init(tokens: ThemeTokens, isDarkScheme: Bool) {
    switch tokens.mode {
    case .none: self.mode = 0
    case .light: self.mode = 1
    case .dark: self.mode = 2
    }
    self.isDarkScheme = isDarkScheme
    self.previewFamily = tokens.previewFamily
    self.previewHeadingFamily = tokens.previewHeadingFamily
    self.monoFamily = tokens.monoFamily
    self.textCSS = tokens.text.css
    self.mutedCSS = tokens.muted.css
    self.accentCSS = tokens.accent.css
    self.inlineCodeCSS = tokens.srcInlineCode.css
    self.codeBackgroundCSS = tokens.codeBackground.css
    self.borderCSS = tokens.border.css
    self.sourceCSS = tokens.source.css
  }
}

enum AskProseRenderer {
  /// Pure deterministic FNV-1a digest over a prose segment so the cache key
  /// distinguishes content changes even when callers omit an explicit revision.
  static func digest(of blocks: [AskMarkdownBlock]) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    func mix(_ byte: UInt8) {
      hash ^= UInt64(byte)
      hash &*= 0x100_0000_01b3
    }
    func mixString(_ value: String) {
      for byte in value.utf8 { mix(byte) }
      mix(0xff)
    }
    func mixBlock(_ block: AskMarkdownBlock) {
      switch block {
      case .paragraph(let text):
        mix(1)
        mixString(text.source)
      case .heading(let level, let text):
        mix(2)
        mix(UInt8(truncatingIfNeeded: level))
        mixString(text.source)
      case .bullet(let indent, let text):
        mix(3)
        mix(UInt8(truncatingIfNeeded: indent))
        mixString(text.source)
      case .ordered(let indent, let number, let text):
        mix(4)
        mix(UInt8(truncatingIfNeeded: indent))
        mixString(String(number))
        mixString(text.source)
      case .task(let indent, let done, let text):
        mix(5)
        mix(UInt8(truncatingIfNeeded: indent))
        mix(done ? 1 : 0)
        mixString(text.source)
      case .blockquote(let text, let children):
        mix(6)
        mixString(text.source)
        for child in children { mixBlock(child) }
      case .callout(let kind, let text, let children):
        mix(7)
        mixString(kind.rawValue)
        mixString(text.source)
        for child in children { mixBlock(child) }
      case .code(let language, let body):
        mix(8)
        mixString(language ?? "")
        mixString(body)
      case .table(let header, let rows, let columnCount):
        mix(9)
        mix(UInt8(truncatingIfNeeded: columnCount))
        for cell in header { mixString(cell.source) }
        for row in rows {
          for cell in row { mixString(cell.source) }
        }
      case .thematicBreak:
        mix(10)
      }
    }
    for block in blocks { mixBlock(block) }
    return hash
  }

  static func attributedString(
    for blocks: [AskMarkdownBlock],
    tokens: ThemeTokens,
    baseSize: CGFloat
  ) -> NSAttributedString {
    let output = NSMutableAttributedString()
    appendBlocks(blocks, to: output, tokens: tokens, baseSize: baseSize, quoteDepth: 0)
    trimTrailingParagraphSpacing(in: output)
    return NSAttributedString(attributedString: output)
  }

  private static func appendBlocks(
    _ blocks: [AskMarkdownBlock],
    to output: NSMutableAttributedString,
    tokens: ThemeTokens,
    baseSize: CGFloat,
    quoteDepth: Int
  ) {
    for (index, block) in blocks.enumerated() {
      let isLast = index == blocks.count - 1
      let nextBlock = isLast ? nil : blocks[index + 1]
      if output.length > 0 {
        output.append(NSAttributedString(string: "\n"))
      }
      switch block {
      case .paragraph(let text):
        let spacingAfter: CGFloat = isLast ? 0 : 8
        appendParagraph(
          text: text,
          to: output,
          tokens: tokens,
          size: baseSize,
          weight: .regular,
          color: quoteDepth > 0 ? tokens.muted.nsColor : tokens.text.nsColor,
          spacingBefore: 0,
          spacingAfter: spacingAfter,
          quoteDepth: quoteDepth)
      case .heading(let level, let text):
        let spacingBefore: CGFloat = output.length == 0 ? 0 : (level <= 2 ? 7 : 4)
        let spacingAfter: CGFloat = isLast ? 0 : 5
        appendParagraph(
          text: text,
          to: output,
          tokens: tokens,
          size: headingSize(level, baseSize: baseSize),
          weight: .bold,
          color: tokens.text.nsColor,
          spacingBefore: spacingBefore,
          spacingAfter: spacingAfter,
          quoteDepth: quoteDepth)
      case .bullet(let indent, let text):
        let marker = indent >= 2 ? "◦" : "•"
        let spacingAfter: CGFloat = isListLike(nextBlock) ? 3.5 : (isLast ? 0 : 8)
        appendListItem(
          marker: marker,
          markerColor: indent >= 2
            ? tokens.muted.nsColor.withAlphaComponent(0.8) : tokens.muted.nsColor,
          indent: indent,
          text: text,
          textColor: quoteDepth > 0 ? tokens.muted.nsColor : tokens.text.nsColor,
          to: output,
          tokens: tokens,
          baseSize: baseSize,
          spacingAfter: spacingAfter,
          quoteDepth: quoteDepth)
      case .ordered(let indent, let number, let text):
        let spacingAfter: CGFloat = isListLike(nextBlock) ? 3.5 : (isLast ? 0 : 8)
        appendListItem(
          marker: "\(number).",
          markerColor: tokens.muted.nsColor,
          indent: indent,
          text: text,
          textColor: quoteDepth > 0 ? tokens.muted.nsColor : tokens.text.nsColor,
          to: output,
          tokens: tokens,
          baseSize: baseSize,
          spacingAfter: spacingAfter,
          quoteDepth: quoteDepth)
      case .task(let indent, let done, let text):
        let spacingAfter: CGFloat = isListLike(nextBlock) ? 3.5 : (isLast ? 0 : 8)
        appendListItem(
          marker: done ? "☑" : "☐",
          markerColor: done ? tokens.srcInlineCode.nsColor : tokens.muted.nsColor,
          indent: indent,
          text: text,
          textColor: done ? tokens.muted.nsColor : tokens.text.nsColor,
          to: output,
          tokens: tokens,
          baseSize: baseSize,
          spacingAfter: spacingAfter,
          quoteDepth: quoteDepth)
      case .blockquote(let fallback, let children):
        let nested = children.isEmpty ? [.paragraph(fallback)] : children
        appendBlocks(
          nested, to: output, tokens: tokens, baseSize: baseSize, quoteDepth: quoteDepth + 1)
      case .thematicBreak:
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = 5
        style.paragraphSpacing = isLast ? 0 : 7
        style.minimumLineHeight = 10
        style.maximumLineHeight = 10
        let rule = NSAttributedString(
          string: "\u{200B}",
          attributes: [
            .font: proseFont(baseSize - 4, weight: .regular, tokens: tokens),
            .foregroundColor: NSColor.clear,
            .paragraphStyle: style,
            .askThematicBreak: true,
          ])
        output.append(rule)
      case .code, .table, .callout:
        break
      }
    }
  }

  private static func appendParagraph(
    text: AskMarkdownText,
    to output: NSMutableAttributedString,
    tokens: ThemeTokens,
    size: CGFloat,
    weight: NSFont.Weight,
    color: NSColor,
    spacingBefore: CGFloat,
    spacingAfter: CGFloat,
    quoteDepth: Int
  ) {
    let start = output.length
    let body = inlineAttributedString(
      text, size: size, color: color, weight: weight, tokens: tokens)
    if body.length == 0 {
      output.append(
        AskMarkdownPresentation.run(
          " ", font: proseFont(size, weight: weight, tokens: tokens), color: color))
    } else {
      output.append(body)
    }
    let range = NSRange(location: start, length: output.length - start)
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 4.5
    style.paragraphSpacingBefore = spacingBefore
    style.paragraphSpacing = spacingAfter
    let quoteInset = CGFloat(quoteDepth) * 14
    style.firstLineHeadIndent = quoteInset
    style.headIndent = quoteInset
    output.addAttribute(.paragraphStyle, value: style, range: range)
    if quoteDepth > 0 {
      output.addAttribute(.askBlockquoteDepth, value: quoteDepth, range: range)
    }
  }

  private static func appendListItem(
    marker: String,
    markerColor: NSColor,
    indent: Int,
    text: AskMarkdownText,
    textColor: NSColor,
    to output: NSMutableAttributedString,
    tokens: ThemeTokens,
    baseSize: CGFloat,
    spacingAfter: CGFloat,
    quoteDepth: Int
  ) {
    let start = output.length
    let markerFont = ThemeTokens.font(tokens.monoFamily, baseSize - 2, weight: .regular)
    output.append(
      AskMarkdownPresentation.run("\(marker)\t", font: markerFont, color: markerColor))
    let body = inlineAttributedString(
      text, size: baseSize, color: textColor, weight: .regular, tokens: tokens)
    output.append(body)
    let range = NSRange(location: start, length: output.length - start)
    let quoteInset = CGFloat(quoteDepth) * 14
    let indentPoints = quoteInset + CGFloat(min(indent, 4)) * 16
    let markerWidth = max(18, CGFloat(marker.count) * 8 + 8)
    let contentIndent = indentPoints + markerWidth
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 4.5
    style.paragraphSpacing = spacingAfter
    style.firstLineHeadIndent = indentPoints
    style.headIndent = contentIndent
    style.tabStops = [NSTextTab(textAlignment: .left, location: contentIndent)]
    output.addAttribute(.paragraphStyle, value: style, range: range)
    if quoteDepth > 0 {
      output.addAttribute(.askBlockquoteDepth, value: quoteDepth, range: range)
    }
  }

  static func inlineAttributedString(
    _ text: AskMarkdownText,
    size: CGFloat,
    color: NSColor,
    weight: NSFont.Weight,
    tokens: ThemeTokens
  ) -> NSMutableAttributedString {
    let result = NSMutableAttributedString()
    let inlineCodeColor = tokens.srcInlineCode.nsColor
    let codeBackgroundColor = tokens.codeBackground.nsColor
    let linkColor = tokens.legibleAccent
    for run in text.inlines {
      switch run {
      case .text(let value):
        result.append(
          AskMarkdownPresentation.run(
            value, font: proseFont(size, weight: weight, tokens: tokens), color: color))
      case .strong(let value):
        result.append(
          AskMarkdownPresentation.run(
            value, font: proseFont(size, weight: .bold, tokens: tokens), color: color))
      case .emphasis(let value):
        result.append(
          AskMarkdownPresentation.run(
            value,
            font: proseFont(size, weight: weight, italic: true, tokens: tokens),
            color: color))
      case .code(let value):
        let piece = AskMarkdownPresentation.run(
          value,
          font: ThemeTokens.font(tokens.monoFamily, max(10, size - 1), weight: .regular),
          color: inlineCodeColor)
        if piece.length > 0 {
          piece.addAttribute(
            .askInlineCodePill,
            value: codeBackgroundColor,
            range: NSRange(location: 0, length: piece.length))
        }
        result.append(piece)
      case .link(let label, let url):
        let piece = AskMarkdownPresentation.run(
          label, font: proseFont(size, weight: weight, tokens: tokens), color: linkColor)
        AskMarkdownPresentation.attachLink(piece, url: url)
        result.append(piece)
      }
    }
    return result
  }

  private static func trimTrailingParagraphSpacing(in text: NSMutableAttributedString) {
    guard text.length > 0 else { return }
    let full = text.string as NSString
    let lastParagraph = full.paragraphRange(for: NSRange(location: text.length - 1, length: 0))
    guard lastParagraph.length > 0 else { return }
    let existing =
      (text.attribute(.paragraphStyle, at: lastParagraph.location, effectiveRange: nil)
      as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
      ?? NSMutableParagraphStyle()
    existing.paragraphSpacing = 0
    text.addAttribute(.paragraphStyle, value: existing, range: lastParagraph)
  }

  private static func isListLike(_ block: AskMarkdownBlock?) -> Bool {
    guard let block else { return false }
    switch block {
    case .bullet, .ordered, .task: return true
    default: return false
    }
  }

  private static func headingSize(_ level: Int, baseSize: CGFloat) -> CGFloat {
    switch level {
    case 1: return baseSize + 7
    case 2: return baseSize + 4
    case 3: return baseSize + 2
    default: return baseSize + 1
    }
  }

  private static func proseFont(
    _ size: CGFloat, weight: NSFont.Weight, italic: Bool = false, tokens: ThemeTokens
  ) -> NSFont {
    let family = tokens.previewFamily.isEmpty ? tokens.previewHeadingFamily : tokens.previewFamily
    let font = ThemeTokens.font(family, size, weight: weight)
    guard italic else { return font }
    return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
  }
}

/// Bounded LRU cache of attributed prose strings keyed by turn, revision,
/// content digest, segment index, theme, and size. Prevents rebuilding
/// `NSAttributedString` on unrelated SwiftUI updates or during 10 Hz streaming.
@MainActor
final class AskProseRenderCache {
  struct Key: Hashable, Sendable {
    let turnID: String
    let revision: UInt64
    let segmentIndex: Int
    let contentDigest: UInt64
    let theme: AskProseThemeFingerprint
    let baseSize: Int
  }

  static let shared = AskProseRenderCache()

  private let maxEntries: Int
  private var storage: [Key: NSAttributedString] = [:]
  private var order: [Key] = []
  private(set) var buildCount = 0

  init(maxEntries: Int = 256) {
    self.maxEntries = max(16, maxEntries)
  }

  var count: Int { storage.count }

  func attributedString(
    for key: Key,
    blocks: [AskMarkdownBlock],
    tokens: ThemeTokens,
    baseSize: CGFloat,
    isStreaming: Bool
  ) -> NSAttributedString {
    if let cached = storage[key] {
      touch(key)
      return cached
    }
    buildCount += 1
    let built = AskProseRenderer.attributedString(
      for: blocks, tokens: tokens, baseSize: baseSize)
    // Transient streaming frames bypass the long-lived LRU so 10 Hz updates
    // never evict settled history turns.
    if !isStreaming {
      storage[key] = built
      order.append(key)
      while order.count > maxEntries {
        let oldest = order.removeFirst()
        storage.removeValue(forKey: oldest)
      }
    }
    return built
  }

  func reset() {
    storage.removeAll()
    order.removeAll()
    buildCount = 0
  }

  private func touch(_ key: Key) {
    if let idx = order.firstIndex(of: key) {
      order.remove(at: idx)
      order.append(key)
    }
  }
}

// MARK: - Narrow AppKit Prose Surface (Unified Multi-Paragraph Selection)

@MainActor
private final class AskActiveProseSelectionRegistry {
  static let shared = AskActiveProseSelectionRegistry()
  weak var activeView: AskProseTextView?

  func activate(_ view: AskProseTextView) {
    if let previous = activeView, previous !== view {
      previous.setSelectedRange(NSRange(location: 0, length: 0))
    }
    activeView = view
  }

  func clearIfActive(_ view: AskProseTextView) {
    if activeView === view { activeView = nil }
  }
}

/// Lightweight, read-only, non-scrolling `NSTextView` backed by deterministic
/// TextKit 1 layout so SwiftUI `LazyVStack` gets exact synchronous heights and
/// users get native macOS drag-selection across headings, paragraphs, lists,
/// and blockquotes in a single sweep.
final class AskProseTextView: NSTextView {
  var isSelectionMode = false {
    didSet {
      isSelectable = !isSelectionMode
      if isSelectionMode {
        setSelectedRange(NSRange(location: 0, length: 0))
        AskActiveProseSelectionRegistry.shared.clearIfActive(self)
      }
    }
  }
  var showsStreamingCaret = false {
    didSet {
      if oldValue != showsStreamingCaret { needsDisplay = true }
    }
  }
  var blockquoteBarColor: NSColor = .controlAccentColor
  var thematicBreakColor: NSColor = .separatorColor
  var streamingCaretColor: NSColor = .systemOrange

  private var appliedKey: AskProseRenderCache.Key?
  private var appliedAttributed: NSAttributedString = NSAttributedString()
  private var cachedMeasurement: (key: AskProseRenderCache.Key, width: CGFloat, size: CGSize)?

  /// Pure, detached TextKit 1 measurement so SwiftUI `sizeThatFits` probes
  /// never mutate the live view's `textContainer` and can never be clamped by
  /// `NSTextView.minSize`/`maxSize`.
  static func measureAttributedHeight(
    _ attributed: NSAttributedString, forWidth proposedWidth: CGFloat
  ) -> CGSize {
    let width = max(1, floor(proposedWidth))
    let storage = NSTextStorage(attributedString: attributed)
    let manager = NSLayoutManager()
    let container = NSTextContainer(
      size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    manager.addTextContainer(container)
    storage.addLayoutManager(manager)
    manager.ensureLayout(for: container)
    let used = manager.usedRect(for: container)
    return CGSize(width: width, height: max(ceil(used.height), 16))
  }

  override var needsPanelToBecomeKey: Bool { isSelectable && !isSelectionMode }

  override func becomeFirstResponder() -> Bool {
    guard !isSelectionMode else { return false }
    let accepted = super.becomeFirstResponder()
    if accepted {
      AskActiveProseSelectionRegistry.shared.activate(self)
    }
    return accepted
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isSelectionMode else { return nil }
    return super.hitTest(point)
  }

  override func scrollWheel(with event: NSEvent) {
    nextResponder?.scrollWheel(with: event)
  }

  override func cancelOperation(_ sender: Any?) {
    if selectedRange().length > 0 {
      setSelectedRange(NSRange(location: 0, length: 0))
    } else {
      super.cancelOperation(sender)
    }
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    guard newSize.width > 1, let container = textContainer else { return }
    container.widthTracksTextView = false
    if abs(container.containerSize.width - newSize.width) > 0.5 {
      container.containerSize = NSSize(width: newSize.width, height: .greatestFiniteMagnitude)
      layoutManager?.textContainerChangedGeometry(container)
    }
  }

  func applyRendered(_ attributed: NSAttributedString, key: AskProseRenderCache.Key) {
    guard appliedKey != key else { return }
    let preservedSelection = selectedRange()
    appliedKey = key
    appliedAttributed = attributed
    cachedMeasurement = nil
    minSize = .zero
    maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textStorage?.setAttributedString(attributed)
    let length = attributed.length
    if preservedSelection.length > 0,
      preservedSelection.location + preservedSelection.length <= length
    {
      setSelectedRange(preservedSelection)
    } else if preservedSelection.length > 0 {
      setSelectedRange(NSRange(location: 0, length: 0))
    }
    needsDisplay = true
  }

  /// Pure synchronous measurement for `NSViewRepresentable.sizeThatFits`.
  /// Never sets `needsLayout` or mutates `frame` or the live `textContainer`.
  func measuredSize(forWidth proposedWidth: CGFloat) -> CGSize {
    let width = max(1, floor(proposedWidth))
    if let cached = cachedMeasurement,
      cached.key == appliedKey,
      cached.width == width
    {
      return cached.size
    }
    let size = Self.measureAttributedHeight(appliedAttributed, forWidth: width)
    if let appliedKey {
      cachedMeasurement = (key: appliedKey, width: width, size: size)
    }
    return size
  }

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard let storage = textStorage,
      let manager = layoutManager,
      let container = textContainer,
      storage.length > 0
    else { return }

    let visibleGlyphs = manager.glyphRange(forBoundingRect: rect, in: container)
    let visibleChars = manager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
    guard visibleChars.length > 0 else { return }

    // 1. Blockquote accent bars
    storage.enumerateAttribute(.askBlockquoteDepth, in: visibleChars, options: []) {
      value, range, _ in
      guard let depth = value as? Int, depth > 0 else { return }
      let glyphRange = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      let bounding = manager.boundingRect(forGlyphRange: glyphRange, in: container)
      guard !bounding.isEmpty else { return }
      blockquoteBarColor.setFill()
      for level in 0..<depth {
        let barX = CGFloat(level) * 14 + 2
        let barRect = NSRect(
          x: barX,
          y: bounding.minY + 1,
          width: 2.5,
          height: max(4, bounding.height - 2))
        NSBezierPath(roundedRect: barRect, xRadius: 1, yRadius: 1).fill()
      }
    }

    // 2. Inline code rounded pills
    storage.enumerateAttribute(.askInlineCodePill, in: visibleChars, options: []) {
      value, range, _ in
      guard let pillColor = value as? NSColor else { return }
      let glyphRange = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      manager.enumerateEnclosingRects(
        forGlyphRange: glyphRange,
        withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
        in: container
      ) { lineRect, _ in
        let padded = lineRect.insetBy(dx: -2.5, dy: -0.5)
        pillColor.setFill()
        NSBezierPath(roundedRect: padded, xRadius: 4, yRadius: 4).fill()
      }
    }

    // 3. Thematic break hairlines
    storage.enumerateAttribute(.askThematicBreak, in: visibleChars, options: []) {
      value, range, _ in
      guard (value as? Bool) == true else { return }
      let glyphRange = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      let bounding = manager.boundingRect(forGlyphRange: glyphRange, in: container)
      let ruleRect = NSRect(
        x: 0,
        y: floor(bounding.midY),
        width: bounds.width,
        height: 1)
      thematicBreakColor.setFill()
      ruleRect.fill()
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard showsStreamingCaret,
      let manager = layoutManager
    else { return }
    let glyphCount = manager.numberOfGlyphs
    let caretOrigin: NSPoint
    if glyphCount > 0 {
      let lastIndex = glyphCount - 1
      let lineRect = manager.lineFragmentUsedRect(
        forGlyphAt: lastIndex, effectiveRange: nil)
      let glyphLocation = manager.location(forGlyphAt: lastIndex)
      let lastCharEnd = lineRect.minX + glyphLocation.x + 8
      caretOrigin = NSPoint(
        x: min(max(lineRect.maxX + 2, lastCharEnd), max(0, bounds.width - 7)),
        y: lineRect.minY + max(0, (lineRect.height - 15) / 2))
    } else {
      caretOrigin = NSPoint(x: 0, y: 1)
    }
    let caretRect = NSRect(origin: caretOrigin, size: NSSize(width: 7, height: 15))
    streamingCaretColor.setFill()
    NSBezierPath(roundedRect: caretRect, xRadius: 1.5, yRadius: 1.5).fill()
  }
}

struct AskSelectableProseView: NSViewRepresentable, Equatable {
  let blocks: [AskMarkdownBlock]
  let cacheKey: AskProseRenderCache.Key
  let tokens: ThemeTokens
  let containerWidth: CGFloat
  let baseSize: CGFloat
  let showsCaret: Bool
  let isStreaming: Bool
  let isSelectionDisabled: Bool

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.cacheKey == rhs.cacheKey
      && abs(lhs.containerWidth - rhs.containerWidth) < 0.5
      && lhs.showsCaret == rhs.showsCaret
      && lhs.isStreaming == rhs.isStreaming
      && lhs.isSelectionDisabled == rhs.isSelectionDisabled
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> AskProseTextView {
    let textStorage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    let textContainer = NSTextContainer(
      size: NSSize(width: max(1, containerWidth), height: CGFloat.greatestFiniteMagnitude))
    textContainer.lineFragmentPadding = 0
    textContainer.widthTracksTextView = false
    layoutManager.addTextContainer(textContainer)
    textStorage.addLayoutManager(layoutManager)

    let view = AskProseTextView(frame: .zero, textContainer: textContainer)
    textContainer.widthTracksTextView = false
    view.minSize = .zero
    view.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    view.isEditable = false
    view.isSelectable = !isSelectionDisabled
    view.isSelectionMode = isSelectionDisabled
    view.drawsBackground = false
    view.textContainerInset = .zero
    view.isVerticallyResizable = false
    view.isHorizontallyResizable = false
    view.isAutomaticLinkDetectionEnabled = false
    view.isAutomaticDataDetectionEnabled = false
    view.displaysLinkToolTips = true
    view.usesAdaptiveColorMappingForDarkAppearance = false
    view.delegate = context.coordinator
    updateNSView(view, context: context)
    return view
  }

  func updateNSView(_ nsView: AskProseTextView, context: Context) {
    nsView.isSelectionMode = isSelectionDisabled
    nsView.showsStreamingCaret = showsCaret
    nsView.blockquoteBarColor = tokens.legibleAccent.withAlphaComponent(0.6)
    nsView.thematicBreakColor = tokens.border.nsColor
    nsView.streamingCaretColor = tokens.warning.nsColor
    nsView.linkTextAttributes = [
      .foregroundColor: tokens.legibleAccent,
      .underlineStyle: NSUnderlineStyle.single.rawValue,
      .cursor: NSCursor.pointingHand,
    ]
    if context.coordinator.appliedKey != cacheKey {
      context.coordinator.appliedKey = cacheKey
      let rendered = AskProseRenderCache.shared.attributedString(
        for: cacheKey,
        blocks: blocks,
        tokens: tokens,
        baseSize: baseSize,
        isStreaming: isStreaming)
      nsView.applyRendered(rendered, key: cacheKey)
    }
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView: AskProseTextView, context: Context
  ) -> CGSize? {
    let proposed = proposal.width ?? 0
    let fallback = containerWidth > 1 ? containerWidth : AskTranscriptWidthPolicy.minimumReadable
    let width = max(1, proposed > 1 ? proposed : fallback)
    return nsView.measuredSize(forWidth: width)
  }

  static func dismantleNSView(_ nsView: AskProseTextView, coordinator: Coordinator) {
    AskActiveProseSelectionRegistry.shared.clearIfActive(nsView)
    nsView.delegate = nil
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var appliedKey: AskProseRenderCache.Key?

    func textView(
      _ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int
    ) -> Bool {
      let destination: URL?
      if let url = link as? URL {
        destination = url
      } else if let raw = link as? String {
        destination = URL(string: raw)
      } else {
        destination = nil
      }
      guard let url = destination,
        let scheme = url.scheme?.lowercased(),
        scheme == "http" || scheme == "https" || scheme == "mailto"
      else { return false }
      NSWorkspace.shared.open(url)
      return true
    }
  }
}

// MARK: - Main Markdown View & Rich Segment Cards

/// Native rendering of an already-parsed Ask document.
///
/// The view does not parse. Prose blocks render inside unified selectable
/// `NSTextView` segments so drag-selection flows effortlessly across headings,
/// paragraphs, lists, tasks, and blockquotes. Code blocks and tables keep
/// dedicated horizontal viewports with explicit Copy controls. Copy of the
/// entire message lives in the non-overlapping action bar under each turn.
struct AskMarkdownView: View {
  var document: AskMarkdownDocument
  var tokens: ThemeTokens
  var containerWidth: CGFloat
  var turnID: String = ""
  var revision: UInt64 = 0
  var showsCaret: Bool = false
  var isSelectionMode: Bool = false
  var blockPageSize: Int = AskMarkdownBlockPaging.pageSize

  @Environment(\.colorScheme) private var colorScheme
  @State private var revealedBlockCount: Int?

  var body: some View {
    let total = document.blocks.count
    let revealed = min(revealedBlockCount ?? blockPageSize, total)
    let visibleBlocks = Array(document.blocks.prefix(revealed))
    let segments = AskMarkdownSegment.segments(from: visibleBlocks)
    let themeFingerprint = AskProseThemeFingerprint(
      tokens: tokens, isDarkScheme: colorScheme == .dark)

    VStack(alignment: .leading, spacing: 8) {
      AskMarkdownSegmentStack(
        segments: segments,
        tokens: tokens,
        themeFingerprint: themeFingerprint,
        containerWidth: containerWidth,
        turnID: turnID,
        revision: revision,
        showsCaretOnLast: showsCaret,
        isStreaming: showsCaret,
        isSelectionMode: isSelectionMode,
        baseSize: 14
      )
      if revealed < total {
        Button {
          revealedBlockCount = min(revealed + blockPageSize, total)
        } label: {
          Text("Show more of this reply · \(total - revealed) remaining")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(nsColor: tokens.legibleAccent))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show more of this reply")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct AskMarkdownSegmentStack: View {
  let segments: [AskMarkdownSegment]
  let tokens: ThemeTokens
  let themeFingerprint: AskProseThemeFingerprint
  let containerWidth: CGFloat
  let turnID: String
  let revision: UInt64
  let showsCaretOnLast: Bool
  let isStreaming: Bool
  let isSelectionMode: Bool
  let baseSize: CGFloat

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(segments) { segment in
        AskMarkdownSegmentRow(
          segment: segment,
          tokens: tokens,
          themeFingerprint: themeFingerprint,
          containerWidth: containerWidth,
          turnID: turnID,
          revision: revision,
          showsCaret: showsCaretOnLast && segment.index == segments.count - 1,
          isStreaming: isStreaming,
          isSelectionMode: isSelectionMode,
          baseSize: baseSize)
      }
    }
  }
}

private struct AskMarkdownSegmentRow: View {
  let segment: AskMarkdownSegment
  let tokens: ThemeTokens
  let themeFingerprint: AskProseThemeFingerprint
  let containerWidth: CGFloat
  let turnID: String
  let revision: UInt64
  let showsCaret: Bool
  let isStreaming: Bool
  let isSelectionMode: Bool
  let baseSize: CGFloat

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      switch segment.kind {
      case .prose(let blocks):
        let key = AskProseRenderCache.Key(
          turnID: turnID,
          revision: revision,
          segmentIndex: segment.index,
          contentDigest: AskProseRenderer.digest(of: blocks),
          theme: themeFingerprint,
          baseSize: Int(baseSize.rounded()))
        AskSelectableProseView(
          blocks: blocks,
          cacheKey: key,
          tokens: tokens,
          containerWidth: containerWidth,
          baseSize: baseSize,
          showsCaret: showsCaret,
          isStreaming: isStreaming,
          isSelectionDisabled: isSelectionMode
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: .leading)
      case .code(let language, let content):
        AskCodeBlockView(
          language: language,
          content: content,
          tokens: tokens,
          containerWidth: containerWidth,
          baseSize: baseSize,
          isSelectionMode: isSelectionMode)
      case .table(let header, let rows, let columnCount):
        AskTableBlockView(
          header: header,
          rows: rows,
          columnCount: columnCount,
          tokens: tokens,
          containerWidth: containerWidth,
          baseSize: baseSize,
          isSelectionMode: isSelectionMode)
      case .callout(let kind, let children):
        AskCalloutBlockView(
          kind: kind,
          children: children,
          tokens: tokens,
          themeFingerprint: themeFingerprint,
          containerWidth: containerWidth,
          turnID: "\(turnID)#callout-\(segment.index)",
          revision: revision,
          isStreaming: isStreaming,
          isSelectionMode: isSelectionMode,
          baseSize: baseSize)
      case .richBlockquote(let children):
        HStack(alignment: .top, spacing: 9) {
          RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(Color(nsColor: tokens.legibleAccent).opacity(0.55))
            .frame(width: 2.5)
          AskMarkdownSegmentStack(
            segments: AskMarkdownSegment.segments(from: children),
            tokens: tokens,
            themeFingerprint: themeFingerprint,
            containerWidth: max(0, containerWidth - 12),
            turnID: "\(turnID)#quote-\(segment.index)",
            revision: revision,
            showsCaretOnLast: false,
            isStreaming: isStreaming,
            isSelectionMode: isSelectionMode,
            baseSize: baseSize)
        }
      }
    }
  }
}

private struct AskCalloutBlockView: View {
  let kind: AskCalloutKind
  let children: [AskMarkdownBlock]
  let tokens: ThemeTokens
  let themeFingerprint: AskProseThemeFingerprint
  let containerWidth: CGFloat
  let turnID: String
  let revision: UInt64
  let isStreaming: Bool
  let isSelectionMode: Bool
  let baseSize: CGFloat

  var body: some View {
    let tint =
      kind == .warning || kind == .caution
      ? Color(nsColor: tokens.warning.nsColor)
      : Color(nsColor: tokens.legibleAccent)
    VStack(alignment: .leading, spacing: 6) {
      Label(kind.label, systemImage: kind.systemImage)
        .font(Font(ThemeTokens.font(tokens.monoFamily, baseSize - 4, weight: .semibold)))
        .foregroundStyle(tint)
      if !children.isEmpty {
        AskMarkdownSegmentStack(
          segments: AskMarkdownSegment.segments(from: children),
          tokens: tokens,
          themeFingerprint: themeFingerprint,
          containerWidth: max(0, containerWidth - 22),
          turnID: turnID,
          revision: revision,
          showsCaretOnLast: false,
          isStreaming: isStreaming,
          isSelectionMode: isSelectionMode,
          baseSize: baseSize)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 11)
    .padding(.vertical, 9)
    .background { tint.opacity(0.08) }
    .overlay(alignment: .leading) {
      Rectangle().fill(tint.opacity(0.8)).frame(width: 2.5)
    }
    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

private struct AskCodeBlockView: View {
  let language: String?
  let content: String
  let tokens: ThemeTokens
  let containerWidth: CGFloat
  let baseSize: CGFloat
  let isSelectionMode: Bool

  @State private var copyGeneration = 0
  @State private var showCopied = false

  var body: some View {
    let longest =
      content.split(separator: "\n", omittingEmptySubsequences: false).map(\.count).max()
      ?? 0
    let innerWidth = max(0, containerWidth - 22)
    let plan = AskMarkdownOverflow.plan(
      containerWidth: innerWidth, codeCharacters: longest, tableColumns: 0)
    let mutedColor = Color(nsColor: tokens.muted.nsColor)
    let bodyColor = Color(nsColor: tokens.text.nsColor)
    let monoFont = Font(ThemeTokens.font(tokens.monoFamily, baseSize - 1, weight: .regular))
    let headerFont = Font(ThemeTokens.font(tokens.monoFamily, baseSize - 4, weight: .medium))

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Text(language?.isEmpty == false ? (language ?? "code") : "code")
          .font(headerFont)
          .foregroundStyle(mutedColor)
          .lineLimit(1)
        Spacer(minLength: 4)
        if !isSelectionMode {
          Button {
            if AskMessageCopy.writeImmediate(content) {
              copyGeneration += 1
            }
          } label: {
            Label(
              showCopied ? "Copied" : "Copy",
              systemImage: showCopied ? "checkmark" : "doc.on.doc"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(showCopied ? Color(nsColor: tokens.legibleAccent) : mutedColor)
          }
          .buttonStyle(.plain)
          .help("Copy code block")
          .accessibilityLabel(showCopied ? "Copied code block" : "Copy code block")
          .accessibilityIdentifier("pensieve.ask.code.copy")
        }
      }
      ScrollView(.horizontal, showsIndicators: true) {
        Text(content.isEmpty ? " " : content)
          .font(monoFont)
          .foregroundStyle(bodyColor)
          .lineSpacing(4)
          .fixedSize(horizontal: true, vertical: true)
          .frame(minWidth: plan.codeContentWidth, alignment: .leading)
      }
      .textSelection(.enabled)
      .frame(width: plan.codeViewportWidth, alignment: .leading)
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 8)
    .background {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color(nsColor: tokens.codeBackground.nsColor))
    }
    .overlay {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(Color(nsColor: tokens.border.nsColor).opacity(0.6), lineWidth: 1)
    }
    .task(id: copyGeneration) {
      guard copyGeneration > 0 else { return }
      showCopied = true
      try? await Task.sleep(for: .milliseconds(1500))
      guard !Task.isCancelled else { return }
      showCopied = false
    }
  }
}

private struct AskTableBlockView: View {
  let header: [AskMarkdownText]
  let rows: [[AskMarkdownText]]
  let columnCount: Int
  let tokens: ThemeTokens
  let containerWidth: CGFloat
  let baseSize: CGFloat
  let isSelectionMode: Bool

  @State private var revealedTableRows: Int?
  @State private var copyGeneration = 0
  @State private var showCopied = false

  var body: some View {
    let visible = AskMarkdownTableBudget.visibleRowCount(
      total: rows.count, revealed: revealedTableRows)
    let shownRows = Array(rows.prefix(visible))
    let scanCount = AskMarkdownTableBudget.weightScanCount(
      visible: visible, total: rows.count)
    let plan = AskMarkdownOverflow.plan(
      containerWidth: containerWidth, codeCharacters: 0, tableColumns: columnCount)
    let weights = AskMarkdownParser.columnWeights(
      header: header.map(\.source),
      rows: shownRows.prefix(scanCount).map { $0.map(\.source) },
      count: columnCount)

    VStack(alignment: .leading, spacing: 4) {
      if !isSelectionMode {
        HStack {
          Spacer(minLength: 0)
          Button {
            let markdown = AskMessageCopy.markdownTable(header: header, rows: rows)
            if AskMessageCopy.writeImmediate(markdown) {
              copyGeneration += 1
            }
          } label: {
            Label(
              showCopied ? "Copied" : "Copy table",
              systemImage: showCopied ? "checkmark" : "doc.on.doc"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(
              showCopied
                ? Color(nsColor: tokens.legibleAccent) : Color(nsColor: tokens.muted.nsColor))
          }
          .buttonStyle(.plain)
          .help("Copy full table as Markdown")
          .accessibilityLabel(showCopied ? "Copied table" : "Copy table")
          .accessibilityIdentifier("pensieve.ask.table.copy")
        }
      }
      ScrollView(.horizontal, showsIndicators: true) {
        AskMarkdownTableLayout(
          columns: columnCount, rowCount: shownRows.count + 1, weights: weights
        ) {
          ForEach(0..<columnCount, id: \.self) { column in
            tableCell(cell(header, column), isHeader: true, isLastRow: shownRows.isEmpty)
          }
          ForEach(Array(shownRows.enumerated()), id: \.offset) { index, row in
            ForEach(0..<columnCount, id: \.self) { column in
              tableCell(
                cell(row, column),
                isHeader: false,
                isLastRow: index == shownRows.count - 1)
            }
          }
        }
        .frame(minWidth: plan.tableContentWidth)
      }
      .textSelection(.enabled)
      .frame(width: plan.tableViewportWidth, alignment: .leading)
      .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .strokeBorder(Color(nsColor: tokens.border.nsColor).opacity(0.5), lineWidth: 1)
      }
      if visible < rows.count {
        Button {
          revealedTableRows = AskMarkdownTableBudget.nextReveal(
            current: visible, total: rows.count)
        } label: {
          Text("Show more rows · \(rows.count - visible) remaining")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(nsColor: tokens.legibleAccent))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show more table rows")
      }
    }
    .task(id: copyGeneration) {
      guard copyGeneration > 0 else { return }
      showCopied = true
      try? await Task.sleep(for: .milliseconds(1500))
      guard !Task.isCancelled else { return }
      showCopied = false
    }
  }

  private func cell(_ row: [AskMarkdownText], _ column: Int) -> AskMarkdownText {
    column < row.count ? row[column] : AskMarkdownText(source: "", inlines: [])
  }

  private func tableCell(_ text: AskMarkdownText, isHeader: Bool, isLastRow: Bool) -> some View {
    let size = isHeader ? baseSize - 2 : baseSize - 1
    let attributed = AttributedString(
      AskProseRenderer.inlineAttributedString(
        text,
        size: size,
        color: tokens.text.nsColor,
        weight: isHeader ? .semibold : .regular,
        tokens: tokens))
    return Text(attributed)
      .lineSpacing(3)
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background {
        isHeader ? Color(nsColor: tokens.codeBackground.nsColor) : Color.clear
      }
      .overlay(alignment: .bottom) {
        if !isLastRow {
          Rectangle()
            .fill(Color(nsColor: tokens.border.nsColor).opacity(isHeader ? 0.9 : 0.45))
            .frame(height: 1)
        }
      }
  }
}

/// Column widths follow the longest cell, floored so one long column cannot
/// crush its neighbours, then placed row-major.
struct AskMarkdownTableLayout: Layout {
  var columns: Int
  var rowCount: Int
  var weights: [CGFloat]
  var minColumn: CGFloat = AskMarkdownOverflow.minColumn

  struct Cache {
    var columnWidths: [CGFloat] = []
    var rowHeights: [CGFloat] = []
    var width: CGFloat = -1
  }

  func makeCache(subviews: Subviews) -> Cache { Cache() }

  private func columnWidths(for total: CGFloat) -> [CGFloat] {
    guard columns > 0 else { return [] }
    var widths = [CGFloat](repeating: minColumn, count: columns)
    var active = Array(0..<columns)
    var remaining = total
    while !active.isEmpty {
      let weightSum = active.reduce(CGFloat(0)) { $0 + weight($1) }
      guard weightSum > 0 else {
        let each = max(minColumn, remaining / CGFloat(active.count))
        for column in active { widths[column] = each }
        break
      }
      var pinned: [Int] = []
      for column in active where remaining * weight(column) / weightSum < minColumn {
        pinned.append(column)
      }
      if pinned.isEmpty {
        for column in active {
          widths[column] = remaining * weight(column) / weightSum
        }
        break
      }
      for column in pinned {
        widths[column] = minColumn
        remaining -= minColumn
      }
      active.removeAll { pinned.contains($0) }
      if remaining <= 0 { break }
    }
    return widths
  }

  private func weight(_ column: Int) -> CGFloat {
    column < weights.count ? weights[column] : 1
  }

  private func resolve(_ subviews: Subviews, total: CGFloat, cache: inout Cache) {
    if cache.width == total, !cache.columnWidths.isEmpty { return }
    let widths = columnWidths(for: max(total, CGFloat(columns) * minColumn))
    var heights = [CGFloat](repeating: 0, count: max(rowCount, 0))
    for (offset, subview) in subviews.enumerated() {
      let row = offset / max(columns, 1)
      let column = offset % max(columns, 1)
      guard row < heights.count, column < widths.count else { continue }
      let height = subview.sizeThatFits(ProposedViewSize(width: widths[column], height: nil)).height
      heights[row] = max(heights[row], height)
    }
    cache.columnWidths = widths
    cache.rowHeights = heights
    cache.width = total
  }

  func sizeThatFits(
    proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
  ) -> CGSize {
    let total = proposal.width ?? max(320, CGFloat(columns) * minColumn)
    resolve(subviews, total: total, cache: &cache)
    return CGSize(
      width: max(total, cache.columnWidths.reduce(0, +)), height: cache.rowHeights.reduce(0, +))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
  ) {
    resolve(subviews, total: bounds.width, cache: &cache)
    let widths = cache.columnWidths
    let heights = cache.rowHeights
    var xOffsets = [CGFloat](repeating: 0, count: columns)
    var accX: CGFloat = 0
    for column in 0..<columns where column < widths.count {
      xOffsets[column] = accX
      accX += widths[column]
    }
    var yOffsets = [CGFloat](repeating: 0, count: rowCount)
    var accY: CGFloat = 0
    for row in 0..<rowCount where row < heights.count {
      yOffsets[row] = accY
      accY += heights[row]
    }
    for (offset, subview) in subviews.enumerated() {
      let row = offset / max(columns, 1)
      let column = offset % max(columns, 1)
      guard row < rowCount, column < columns, row < heights.count, column < widths.count else {
        subview.place(at: bounds.origin, proposal: ProposedViewSize(width: 0, height: 0))
        continue
      }
      subview.place(
        at: CGPoint(x: bounds.minX + xOffsets[column], y: bounds.minY + yOffsets[row]),
        proposal: ProposedViewSize(width: widths[column], height: heights[row]))
    }
  }
}
