import Foundation

/// Pure, testable document measurements for the editor status bar.
///
/// This is the Swift foundation for the TextForge status surface (see the
/// `unicode-puzzles-portal` reference): the counting semantics mirror
/// TextForge's `measureText` so a future Swift TextForge can share this type.
///
///   * `characters` — Unicode *scalar* count (code points). Matches JS
///     `Array.from(text).length`, NOT UTF-16 `.count` (a 😀 is one character,
///     not two).
///   * `bytes` — UTF-8 byte length, matching `TextEncoder().encode(text)`.
///   * `words` — whitespace-delimited runs; markdown punctuation rides along
///     with its word, which is what a writer expects from a word count.
///   * `lines` — newline count + 1; an empty document is one line.
struct DocumentMetrics: Equatable {
  let characters: Int
  let words: Int
  let lines: Int
  let bytes: Int

  static let empty = DocumentMetrics(characters: 0, words: 0, lines: 1, bytes: 0)

  static func measure(_ text: String) -> DocumentMetrics {
    if text.isEmpty { return .empty }

    let bytes = text.utf8.count
    var characters = 0
    var words = 0
    var lines = 1
    var inWord = false

    for scalar in text.unicodeScalars {
      characters += 1
      let value = scalar.value
      if value == 0x0A {
        lines += 1
        inWord = false
      } else if value < 0x80 {
        if value == 0x20 || (value >= 0x09 && value <= 0x0D) {
          inWord = false
        } else if !inWord {
          inWord = true
          words += 1
        }
      } else if scalar.properties.isWhitespace {
        inWord = false
      } else if !inWord {
        inWord = true
        words += 1
      }
    }

    return DocumentMetrics(
      characters: characters,
      words: words,
      lines: lines,
      bytes: bytes
    )
  }
}

/// Caches `DocumentMetrics` for the last measured `String` value so unrelated
/// status-bar refreshes (caret movement, mode toggles, theme switches) never
/// re-scan a large document when its text has not changed. Compares exact UTF-8
/// representations (with an O(1) shared-storage fast path) instead of canonical
/// `String` equality so canonically equivalent Unicode forms (e.g. `"\u{00E9}"`
/// vs `"e\u{0301}"`) never reuse stale scalar or byte counts.
@MainActor
final class DocumentMetricsCache {
  private var cachedText: String?
  private var cachedMetrics: DocumentMetrics = .empty
  private(set) var recomputationCount: Int = 0

  func metrics(for text: String) -> DocumentMetrics {
    if let cachedText, Self.hasIdenticalUTF8(cachedText, text) {
      return cachedMetrics
    }
    let measured = DocumentMetrics.measure(text)
    cachedText = text
    cachedMetrics = measured
    recomputationCount += 1
    return measured
  }

  private static func hasIdenticalUTF8(_ lhs: String, _ rhs: String) -> Bool {
    guard lhs.utf8.count == rhs.utf8.count else { return false }
    if let sameStorage = lhs.utf8.withContiguousStorageIfAvailable({ lhsBuffer in
      rhs.utf8.withContiguousStorageIfAvailable { rhsBuffer in
        if lhsBuffer.baseAddress == rhsBuffer.baseAddress {
          return true
        }
        guard let lhsBase = lhsBuffer.baseAddress, let rhsBase = rhsBuffer.baseAddress else {
          return lhsBuffer.isEmpty && rhsBuffer.isEmpty
        }
        return memcmp(lhsBase, rhsBase, lhsBuffer.count) == 0
      }
    }), let sameStorage {
      return sameStorage
    }
    return lhs.utf8.elementsEqual(rhs.utf8)
  }
}

/// 1-based caret line/column plus a code-point offset, derived from the
/// UTF-16 selection offset reported by AppKit's `NSTextView`.
///
/// The column is counted in Unicode scalars (TextForge's `Array.from(lastLine)`
/// semantics), so a caret after an emoji reads as column 2, not column 3.
struct CaretPosition: Equatable {
  let line: Int
  let column: Int
  let offset: Int

  static let start = CaretPosition(line: 1, column: 1, offset: 0)

  /// Resolve a caret position from a UTF-16 offset into `text` (the unit AppKit
  /// hands back from `selectedRange().location`). Out-of-range offsets clamp to
  /// the document bounds so a stale selection never crashes the status bar.
  ///
  /// Walks `text.utf16` in a single allocation-free pass (no `NSString` copy,
  /// no line-array split), collapsing valid UTF-16 surrogate pairs into one
  /// Unicode scalar and splitting lines on `"\n"` (`0x000A`).
  static func resolve(utf16Offset: Int, in text: String) -> CaretPosition {
    guard utf16Offset > 0, !text.isEmpty else { return .start }

    var line = 1
    var column = 1
    var offset = 0
    var utf16Consumed = 0
    var pendingHighSurrogate = false

    for unit in text.utf16 {
      if utf16Consumed >= utf16Offset {
        break
      }
      utf16Consumed += 1

      if pendingHighSurrogate {
        pendingHighSurrogate = false
        if (0xDC00...0xDFFF).contains(unit) {
          // Low surrogate completes the pair already counted on its high unit.
          continue
        }
      }

      if unit == 0x000A {
        line += 1
        column = 1
        offset += 1
      } else {
        if (0xD800...0xDBFF).contains(unit) {
          pendingHighSurrogate = true
        }
        column += 1
        offset += 1
      }
    }

    return CaretPosition(line: line, column: column, offset: offset)
  }

  /// Counts Unicode scalars inside `[utf16Offset, utf16Offset + utf16Length)`
  /// in a single UTF-16 pass without copying substrings.
  static func scalarCount(utf16Offset: Int, utf16Length: Int, in text: String) -> Int {
    guard utf16Length > 0, !text.isEmpty else { return 0 }
    let startOffset = max(utf16Offset, 0)
    let endOffset = startOffset + utf16Length

    var utf16Index = 0
    var scalars = 0
    var pendingHighSurrogate = false

    for unit in text.utf16 {
      if utf16Index >= endOffset {
        break
      }
      let inRange = utf16Index >= startOffset
      utf16Index += 1

      if !inRange {
        continue
      }

      if pendingHighSurrogate {
        pendingHighSurrogate = false
        if (0xDC00...0xDFFF).contains(unit) {
          continue
        }
      }

      if (0xD800...0xDBFF).contains(unit) {
        pendingHighSurrogate = true
      }
      scalars += 1
    }

    return scalars
  }
}
