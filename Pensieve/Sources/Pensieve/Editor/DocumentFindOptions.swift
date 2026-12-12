import Foundation

enum DocumentFindStatus: Sendable {
  case ready, searching, invalidPattern, timedOut
}

/// Document search. Both replacement paths consume these same ranges.
struct DocumentFindOptions: Equatable, Sendable {
  var matchCase = false
  var wholeWords = false

  var useRegex = false

  func expression(for query: String) throws -> NSRegularExpression {
    var options: NSRegularExpression.Options = [.anchorsMatchLines]
    if !matchCase { options.insert(.caseInsensitive) }
    let expression = try NSRegularExpression(pattern: query, options: options)
    guard wholeWords else { return expression }
    // Put the constraints inside the expression so alternatives and lazy
    // quantifiers can backtrack to a match that ends on a word boundary.
    let word = #"[\p{L}\p{M}\p{N}\p{Pc}]"#
    let prefix = "(?<!\(word))(?:"
    let suffix = ")(?!\(word))"
    if let wrapped = try? NSRegularExpression(pattern: prefix + query + suffix, options: options) {
      return wrapped
    }
    // ICU permits a line comment or a quoted literal to end at EOF. Close
    // that lexical context explicitly before supplying the boundary suffix.
    if let uncommented = try? NSRegularExpression(
      pattern: prefix + query + "\n" + suffix, options: options)
    {
      return uncommented
    }
    return try NSRegularExpression(pattern: prefix + query + #"\E"# + suffix, options: options)
  }

  private func accepts(_ range: NSRange, in text: NSString) -> Bool {
    !wholeWords
      || (!Self.isWordScalar(in: text, at: range.location - 1)
        && !Self.isWordScalar(in: text, at: NSMaxRange(range)))
  }

  struct RegexResult: Sendable {
    let ranges: [NSRange]
    let status: DocumentFindStatus
  }

  /// Progress callbacks allow ICU to stop even between completed matches.
  /// A partial search must never be presented to either replacement path.
  @concurrent
  func regexMatches(in text: String, query: String, budget: Duration = .seconds(1)) async
    -> RegexResult
  {
    let deadline = ContinuousClock.now.advanced(by: budget)
    guard !Task.isCancelled, ContinuousClock.now < deadline else {
      return RegexResult(ranges: [], status: .timedOut)
    }
    guard let expression = try? expression(for: query) else {
      return RegexResult(ranges: [], status: .invalidPattern)
    }
    var ranges: [NSRange] = []
    var interrupted = false
    expression.enumerateMatches(
      in: text, options: [.reportProgress], range: NSRange(text.startIndex..., in: text)
    ) { match, flags, stop in
      if Task.isCancelled || ContinuousClock.now >= deadline || flags.contains(.internalError) {
        interrupted = true
        stop.pointee = true
      } else if let match, match.range.length > 0 {
        ranges.append(match.range)
      }
    }
    if interrupted || ContinuousClock.now >= deadline || Task.isCancelled {
      return RegexResult(ranges: [], status: .timedOut)
    }
    return RegexResult(ranges: ranges, status: .ready)
  }

  func literalMatches(in text: NSString, query: String) -> [NSRange] {
    guard !query.isEmpty else { return [] }
    let comparison: NSString.CompareOptions = matchCase ? [] : [.caseInsensitive]
    var ranges: [NSRange] = []
    var remaining = NSRange(location: 0, length: text.length)
    while remaining.length > 0 {
      let found = text.range(of: query, options: comparison, range: remaining)
      guard found.location != NSNotFound, found.length > 0 else { break }
      if accepts(found, in: text) {
        ranges.append(found)
      }
      let next = NSMaxRange(found)
      remaining = NSRange(location: next, length: text.length - next)
    }
    return ranges
  }

  /// Letters, combining marks, numbers and connector punctuation belong to a
  /// word. Decode at most two UTF-16 units, including supplementary letters;
  /// never copy or walk the document again for each boundary check.
  private static let wordCharacters = CharacterSet.alphanumerics
    .union(.nonBaseCharacters)

  private static func isWordScalar(in text: NSString, at index: Int) -> Bool {
    guard index >= 0, index < text.length else { return false }
    let unit = UInt32(text.character(at: index))
    let value: UInt32
    if (0xD800...0xDBFF).contains(unit), index + 1 < text.length {
      let low = UInt32(text.character(at: index + 1))
      guard (0xDC00...0xDFFF).contains(low) else { return false }
      value = 0x10000 + ((unit - 0xD800) << 10) + low - 0xDC00
    } else if (0xDC00...0xDFFF).contains(unit), index > 0 {
      let high = UInt32(text.character(at: index - 1))
      guard (0xD800...0xDBFF).contains(high) else { return false }
      value = 0x10000 + ((high - 0xD800) << 10) + unit - 0xDC00
    } else {
      value = unit
    }
    guard let scalar = UnicodeScalar(value) else { return false }
    return wordCharacters.contains(scalar)
      || scalar.properties.generalCategory == .connectorPunctuation
  }
}
