import Foundation

/// Pure-Swift lexical normalization, Markdown heading extraction, Polish/English stemming,
/// two-stage FTS5 query construction, BM25 + concept-coverage scoring, and single-pass snippet
/// matching. Single owner shared by `IndexDatabase` (sidebar search) and `WorkspaceSearchTool`
/// (Ask `workspace_search`).
enum SearchQueryEngine {
  struct QueryConcept: Sendable, Equatable {
    let term: String
    let stem: String
    let termUTF8: [UInt8]
    let stemUTF8: [UInt8]
    var hasDistinctStem: Bool { stem != term }

    init(term: String, stem: String) {
      self.term = term
      self.stem = stem
      self.termUTF8 = Array(term.utf8)
      self.stemUTF8 = Array(stem.utf8)
    }
  }

  struct QueryPlan: Sendable, Equatable {
    let rawQuery: String
    let foldedQuery: String
    let foldedQueryUTF8: [UInt8]
    let allTerms: [String]
    let concepts: [QueryConcept]
    let conceptsAreASCII: Bool
    let isSingleIdentifierQuery: Bool
    let minimumShouldMatch: Int
    let strictFTSQuery: String
    let stemmedAndFTSQuery: String?
    let relaxedOrFTSQuery: String?
  }

  enum MatchStage: Sendable, Equatable {
    case strictAnd
    case stemmedAnd
    case relaxedOr
    case substringFallback
  }

  struct CandidateInput: Sendable {
    let title: String
    let displayPath: String
    let headings: String
    let body: String
    let bm25Score: Double
    let stage: MatchStage
  }

  struct ScoredMatch: Sendable, Equatable {
    let matchKind: WorkspaceSearchResult.MatchKind
    let score: Int
    let bodyMatched: Bool
    let matchedConceptCount: Int
  }

  /// SQLite expression mirroring `fold(_:)` for non-decomposing stroked Latin letters (`ł`, `ø`,
  /// `đ`) prior to FTS5 `unicode61 remove_diacritics 2` tokenization.
  nonisolated static func sqlStrokeFoldExpression(_ column: String) -> String {
    "replace(replace(replace(replace(replace(replace(\(column), 'ł', 'l'), 'Ł', 'L'), 'ø', 'o'), 'Ø', 'O'), 'đ', 'd'), 'Đ', 'D')"
  }

  // MARK: - Canonical O(1) Polish & Latin Folding

  /// Folds ASCII uppercase, combining diacritics, Polish/European precomposed diacritics, and
  /// non-decomposing stroked Latin characters (`ł/Ł -> l`, `ø/Ø -> o`, `đ/Đ -> d`) to lowercase
  /// UTF-8 in a single pass with zero Foundation/ICU overhead on ASCII, Polish, European Latin,
  /// punctuation, arrows, box-drawing, and emoji scalars.
  nonisolated static func fold(_ text: String) -> String {
    guard !text.isEmpty else { return "" }
    var bytes = [UInt8]()
    bytes.reserveCapacity(text.utf8.count)
    appendFoldedUTF8(of: text, to: &bytes)
    return String(decoding: bytes, as: UTF8.self)
  }

  private nonisolated static func appendFoldedUTF8(of text: String, to out: inout [UInt8]) {
    var copy = text
    copy.withUTF8 { buffer in
      appendFoldedUTF8(from: buffer, to: &out)
    }
  }

  private nonisolated static func appendFoldedUTF8(
    from buffer: UnsafeBufferPointer<UInt8>,
    to out: inout [UInt8]
  ) {
    let count = buffer.count
    var idx = 0
    while idx < count {
      let b0 = buffer[idx]
      if b0 < 0x80 {
        out.append((b0 >= 65 && b0 <= 90) ? (b0 &+ 32) : b0)
        idx += 1
      } else if b0 >= 0xC2 && b0 <= 0xDF && idx + 1 < count {
        let b1 = buffer[idx + 1]
        let cp = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
        if cp <= 0x017F, let ascii = foldedLatinASCIIByte(for: cp) {
          out.append(ascii)
        } else if cp >= 0x0300 && cp <= 0x036F {
          // Strip NFD combining diacritical marks.
        } else if cp <= 0x00BF {
          out.append(b0)
          out.append(b1)
        } else if let scalar = Unicode.Scalar(cp) {
          appendFallbackFoldedScalarUTF8(scalar, to: &out)
        }
        idx += 2
      } else if b0 >= 0xE0 && b0 <= 0xEF && idx + 2 < count {
        let b1 = buffer[idx + 1]
        let b2 = buffer[idx + 2]
        // Fast passthrough for punctuation/arrows/box-drawing/symbols/CJK (U+2000...U+FFFF).
        if b0 >= 0xE2 {
          out.append(b0)
          out.append(b1)
          out.append(b2)
        } else {
          let cp =
            (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
          if let scalar = Unicode.Scalar(cp) {
            appendFallbackFoldedScalarUTF8(scalar, to: &out)
          }
        }
        idx += 3
      } else if b0 >= 0xF0 && b0 <= 0xF4 && idx + 3 < count {
        // 4-byte UTF-8 (emoji, supplementary symbols): pass through directly.
        out.append(b0)
        out.append(buffer[idx + 1])
        out.append(buffer[idx + 2])
        out.append(buffer[idx + 3])
        idx += 4
      } else {
        out.append(b0)
        idx += 1
      }
    }
  }

  private nonisolated static func appendFoldedScalar(
    _ scalar: Unicode.Scalar,
    to out: inout String
  ) {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(4)
    appendFoldedScalarUTF8(scalar, to: &bytes)
    if !bytes.isEmpty {
      out.append(String(decoding: bytes, as: UTF8.self))
    }
  }

  private nonisolated static func appendFoldedScalarUTF8(
    _ scalar: Unicode.Scalar,
    to out: inout [UInt8]
  ) {
    let value = scalar.value
    if value < 128 {
      out.append((value >= 65 && value <= 90) ? UInt8(value + 32) : UInt8(value))
      return
    }
    if value >= 0x0300 && value <= 0x036F {
      return
    }
    if value <= 0x017F, let ascii = foldedLatinASCIIByte(for: value) {
      out.append(ascii)
      return
    }
    if (value >= 0x00A0 && value <= 0x00BF) || value >= 0x2000 {
      for byte in scalar.utf8 {
        out.append(byte)
      }
      return
    }
    appendFallbackFoldedScalarUTF8(scalar, to: &out)
  }

  private nonisolated static func appendFallbackFoldedScalarUTF8(
    _ scalar: Unicode.Scalar,
    to out: inout [UInt8]
  ) {
    let folded = String(scalar)
      .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
      .lowercased()
    for foldedScalar in folded.unicodeScalars {
      switch foldedScalar.value {
      case 0x0141, 0x0142: out.append(0x6C)  // 'l'
      case 0x00D8, 0x00F8: out.append(0x6F)  // 'o'
      case 0x0110, 0x0111: out.append(0x64)  // 'd'
      default:
        for byte in foldedScalar.utf8 {
          out.append(byte)
        }
      }
    }
  }

  /// Fast O(1) lookup for Polish, Nordic, Central/Western European precomposed Latin scalars.
  private nonisolated static func foldedLatinASCIIByte(for value: UInt32) -> UInt8? {
    switch value {
    // Polish + Latin-1 / Latin-Extended-A 'a'
    case 0x00C0...0x00C5, 0x00E0...0x00E5, 0x0100...0x0105:
      return 0x61  // 'a'
    // 'c' (ć, č, ç)
    case 0x00C7, 0x00E7, 0x0106...0x010D:
      return 0x63  // 'c'
    // 'd' (đ, ď)
    case 0x010E...0x0111:
      return 0x64  // 'd'
    // 'e' (ę, é, è, ê, ë, ě)
    case 0x00C8...0x00CB, 0x00E8...0x00EB, 0x0112...0x011B:
      return 0x65  // 'e'
    // 'g'
    case 0x011C...0x0123:
      return 0x67  // 'g'
    // 'h'
    case 0x0124...0x0127:
      return 0x68  // 'h'
    // 'i'
    case 0x00CC...0x00CF, 0x00EC...0x00EF, 0x0128...0x0131:
      return 0x69  // 'i'
    // 'j'
    case 0x0134, 0x0135:
      return 0x6A  // 'j'
    // 'k'
    case 0x0136, 0x0137:
      return 0x6B  // 'k'
    // 'l' (ł, Ł, ĺ, ľ)
    case 0x0139...0x0142:
      return 0x6C  // 'l'
    // 'n' (ń, ñ, ň)
    case 0x00D1, 0x00F1, 0x0143...0x0148:
      return 0x6E  // 'n'
    // 'o' (ó, ö, ô, õ, ò, ø, ő)
    case 0x00D2...0x00D6, 0x00D8, 0x00F2...0x00F6, 0x00F8, 0x014C...0x0151:
      return 0x6F  // 'o'
    // 'r' (ŕ, ř)
    case 0x0154...0x0159:
      return 0x72  // 'r'
    // 's' (ś, š, ş)
    case 0x015A...0x0161:
      return 0x73  // 's'
    // 't' (ť, ţ)
    case 0x0162...0x0167:
      return 0x74  // 't'
    // 'u' (ú, ü, û, ù, ů, ű)
    case 0x00D9...0x00DC, 0x00F9...0x00FC, 0x0168...0x0173:
      return 0x75  // 'u'
    // 'w'
    case 0x0174, 0x0175:
      return 0x77  // 'w'
    // 'y'
    case 0x00DD, 0x00FD, 0x00FF, 0x0176...0x0178:
      return 0x79  // 'y'
    // 'z' (ź, ż, ž)
    case 0x0179...0x017E:
      return 0x7A  // 'z'
    default:
      return nil
    }
  }

  // MARK: - Markdown Heading & Title Extraction (Fence-Aware)

  /// Extracts ATX Markdown headings (`#`..`######`) while ignoring YAML frontmatter and fenced
  /// code blocks (```` ``` ```` and `~~~`) so shell/Python `# comments` never pollute the index.
  nonisolated static func extractMarkdownHeadings(from body: String, maxBytes: Int = 16_384)
    -> String
  {
    guard !body.isEmpty else { return "" }
    var headings: [String] = []
    var totalBytes = 0
    forEachHeading(in: body) { _, text in
      guard totalBytes < maxBytes else { return false }
      headings.append(text)
      totalBytes += text.utf8.count + 1
      return true
    }
    return headings.joined(separator: "\n")
  }

  /// Extracts the first ATX H1 (`# Title`) outside frontmatter and fenced code blocks.
  nonisolated static func extractTitle(fromMarkdown body: String, fallback: String) -> String {
    var found: String?
    forEachHeading(in: body) { level, text in
      if level == 1 {
        found = text
        return false
      }
      return true
    }
    return found ?? fallback
  }

  private nonisolated static func forEachHeading(
    in body: String,
    visitor: (_ level: Int, _ text: String) -> Bool
  ) {
    var lineIndex = 0
    var inFrontmatter = false
    var fenceChar: Character?
    var fenceLength = 0

    for rawLine in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
      defer { lineIndex += 1 }

      // Optional YAML frontmatter at top of file.
      if lineIndex == 0 && line.trimmingCharacters(in: .whitespaces) == "---" {
        inFrontmatter = true
        continue
      }
      if inFrontmatter {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "---" || trimmed == "..." {
          inFrontmatter = false
        }
        continue
      }

      // CommonMark fenced code block tracking (up to 3 leading spaces).
      var leadingSpaces = 0
      var idx = line.startIndex
      while idx < line.endIndex && line[idx] == " " && leadingSpaces < 3 {
        leadingSpaces += 1
        idx = line.index(after: idx)
      }
      let remainder = line[idx...]

      if let activeChar = fenceChar {
        if let runLength = fenceRunLength(in: remainder, char: activeChar),
          runLength >= fenceLength
        {
          let afterFence = remainder.dropFirst(runLength)
          if afterFence.allSatisfy({ $0 == " " || $0 == "\t" }) {
            fenceChar = nil
            fenceLength = 0
          }
        }
        continue
      }

      if let first = remainder.first, first == "`" || first == "~",
        let runLength = fenceRunLength(in: remainder, char: first), runLength >= 3
      {
        let info = remainder.dropFirst(runLength)
        if first == "~" || !info.contains("`") {
          fenceChar = first
          fenceLength = runLength
          continue
        }
      }

      // ATX heading: 1..6 '#' followed by space/tab (or end of line).
      guard remainder.first == "#" else { continue }
      var hashes = 0
      var scan = remainder.startIndex
      while scan < remainder.endIndex && remainder[scan] == "#" && hashes < 7 {
        hashes += 1
        scan = remainder.index(after: scan)
      }
      guard (1...6).contains(hashes), scan < remainder.endIndex,
        remainder[scan] == " " || remainder[scan] == "\t"
      else { continue }

      var heading = remainder[scan...].trimmingCharacters(in: .whitespaces)
      // Strip optional CommonMark closing '#' sequence preceded by space/tab.
      while heading.hasSuffix("#") {
        let stripped = heading.dropLast()
        if stripped.isEmpty {
          heading = ""
          break
        }
        if stripped.last == "#" {
          heading = String(stripped)
        } else if stripped.last == " " || stripped.last == "\t" {
          heading = stripped.trimmingCharacters(in: .whitespaces)
          break
        } else {
          break
        }
      }
      guard !heading.isEmpty else { continue }
      if !visitor(hashes, heading) {
        return
      }
    }
  }

  private nonisolated static func fenceRunLength(in slice: Substring, char: Character) -> Int? {
    var count = 0
    for ch in slice {
      if ch == char {
        count += 1
      } else {
        break
      }
    }
    return count > 0 ? count : nil
  }

  // MARK: - Tokenization, Stopwords & Polish/English Stemming

  /// Splits folded text into alphanumeric tokens matching FTS5 `unicode61` boundaries.
  nonisolated static func tokenize(_ text: String) -> [String] {
    let folded = fold(text)
    var tokens: [String] = []
    forEachToken(inFolded: folded) { token in
      tokens.append(String(token))
      return true
    }
    return tokens
  }

  /// Zero-copy token walker over already-folded text.
  private nonisolated static func forEachToken(
    inFolded text: String,
    visitor: (Substring) -> Bool
  ) {
    var tokenStart: String.Index?
    var idx = text.startIndex
    while idx < text.endIndex {
      let ch = text[idx]
      if ch.isLetter || ch.isNumber {
        if tokenStart == nil {
          tokenStart = idx
        }
      } else if let start = tokenStart {
        if !visitor(text[start..<idx]) { return }
        tokenStart = nil
      }
      idx = text.index(after: idx)
    }
    if let start = tokenStart {
      _ = visitor(text[start..<text.endIndex])
    }
  }

  /// Compact Polish + English function-word list (already folded to lowercase ASCII).
  private nonisolated static let stopwords: Set<String> = [
    // Polish
    "a", "albo", "ale", "ani", "az", "bardzo", "bez", "bo", "by", "byc", "byl", "byla", "bylo",
    "byly", "beda", "bedzie", "co", "cos", "czy", "czyli", "dla", "dlaczego", "do", "gdy",
    "gdzie", "go", "i", "ich", "im", "inne", "innych", "iz", "ja", "jak", "jaka", "jakie",
    "jaki", "jakis", "je", "jednak", "jego", "jej", "jest", "jestem", "jesli", "jezeli", "juz",
    "kazdy", "kiedy", "kilka", "kto", "ktora", "ktore", "ktory", "ktorych", "ktorym", "lub",
    "ma", "maja", "mam", "mamy", "mnie", "mna", "moze", "mozna", "mu", "my", "na", "nad", "nam",
    "nami", "nas", "nawet", "nic", "nie", "niego", "niej", "nim", "niz", "no", "o", "od", "on",
    "ona", "one", "oni", "ono", "oraz", "po", "pod", "pomiedzy", "ponad", "poniewaz", "poprzez",
    "przed", "przez", "przy", "rowniez", "sa", "sie", "sobie", "swoj", "swoje", "ta", "tak",
    "taka", "takie", "taki", "tam", "te", "tego", "tej", "ten", "teraz", "tez", "to", "toba",
    "tobie", "tu", "tutaj", "twoj", "ty", "tych", "tylko", "tym", "u", "w", "wam", "was", "we",
    "wedlug", "wiec", "wiecej", "wszystek", "wszystkie", "wszystkich", "wszystko", "z", "za",
    "zaden", "zamiast", "ze", "zeby",
    // English
    "about", "above", "after", "again", "against", "all", "am", "an", "and", "any", "are", "as",
    "at", "be", "because", "been", "before", "being", "below", "between", "both", "but", "by",
    "can", "could", "did", "does", "doing", "down", "during", "each", "few", "for", "from",
    "further", "had", "has", "have", "having", "he", "her", "here", "hers", "herself", "him",
    "himself", "his", "how", "if", "in", "into", "is", "it", "its", "itself", "just", "me",
    "more", "most", "my", "myself", "nor", "not", "now", "of", "off", "once", "only", "or",
    "other", "our", "ours", "out", "over", "own", "same", "she", "should", "so", "some", "such",
    "than", "that", "the", "their", "theirs", "them", "themselves", "then", "there", "these",
    "they", "this", "those", "through", "too", "under", "until", "up", "very", "via", "was",
    "were", "what", "when", "where", "which", "while", "who", "whom", "why", "will", "with",
    "would", "you", "your", "yours",
  ]

  /// Conservative, deterministic Polish + English inflectional suffix stemmer operating on
  /// folded lowercase tokens. Preserves a minimum root length of 4 characters (3 for simple
  /// 4-letter English `-s` plurals like `tabs -> tab`) and never mutates tokens containing digits.
  nonisolated static func stem(_ foldedToken: String) -> String {
    let count = foldedToken.count
    guard count >= 4 else { return foldedToken }
    // Preserve code/version tokens like `iterm2`, `fts5`, `sqlite3`, `b2`.
    if foldedToken.utf8.contains(where: { $0 >= 48 && $0 <= 57 }) {
      return foldedToken
    }
    if count == 4 {
      if foldedToken.hasSuffix("s"),
        !foldedToken.hasSuffix("ss"),
        !foldedToken.hasSuffix("is"),
        !foldedToken.hasSuffix("us")
      {
        return String(foldedToken.dropLast())
      }
      return foldedToken
    }

    // Ordered longest-suffix-first so multi-character Polish/English inflections match cleanly.
    let minRoot = 4
    for suffix in orderedInflectionSuffixes {
      guard count - suffix.count >= minRoot, foldedToken.hasSuffix(suffix) else { continue }
      if suffix == "s",
        foldedToken.hasSuffix("ss") || foldedToken.hasSuffix("is") || foldedToken.hasSuffix("us")
      {
        continue
      }
      return String(foldedToken.dropLast(suffix.count))
    }
    return foldedToken
  }

  private nonisolated static let orderedInflectionSuffixes: [String] = [
    // Length 8
    "owaniami", "owaniach", "ywaniami", "ywaniach", "acyjnych",
    // Length 7
    "owaniom", "owaniem", "ywaniom", "ywaniem", "osciami", "osciach", "owanych",
    "acyjnym", "acyjnego", "acyjnej",
    // Length 6
    "owania", "owaniu", "owanie", "ywania", "ywaniu", "ywanie", "osciom", "owanym",
    "owymi", "yjnych", "yjnymi", "yjnego", "yjnemu", "icznych", "icznymi", "icznego", "icznemu",
    "acyjne", "acyjna", "acyjny", "eniami", "eniach", "aniami", "aniach", "ations",
    // Length 5
    "oscia", "owego", "owemu", "yjnym", "yjnej", "icznym", "icznej", "owych",
    "ieniu", "ienie", "ienia", "eniem", "aniem", "ation", "ments", "iness", "ities",
    // Length 4
    "osci", "enia", "eniu", "enie", "ania", "aniu", "anie", "iami", "iach", "owej",
    "yjne", "yjna", "yjny", "iczne", "iczna", "iczny", "ment", "ings", "ness", "able", "ible",
    // Length 3
    "osc", "ami", "ach", "owi", "iom", "ego", "emu", "ych", "ich", "ymi", "imi",
    "owe", "owa", "owy", "aja", "uja", "uje", "ala", "alo", "ali", "aly", "ila", "ilo", "ili",
    "ily", "yla", "ylo", "yli", "yly", "ing", "ies", "ied", "ers", "est", "ion",
    // Length 2
    "ow", "om", "em", "ie", "iu", "ia", "ej", "ji", "ja", "je", "ek",
    "ac", "yc", "ec", "ed", "es",
    // Length 1
    "a", "e", "i", "o", "u", "y", "s",
  ]

  // MARK: - Two-Stage Query Planning

  nonisolated static func makeQueryPlan(for rawQuery: String) -> QueryPlan {
    let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let foldedQuery = fold(trimmed)
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    let allTerms = tokenize(trimmed)
    let isSingleIdentifierQuery =
      !trimmed.contains(where: \.isWhitespace) && allTerms.count >= 2

    var seen = Set<String>()
    var contentConcepts: [QueryConcept] = []
    for term in allTerms where !stopwords.contains(term) {
      if seen.insert(term).inserted {
        contentConcepts.append(QueryConcept(term: term, stem: stem(term)))
      }
    }
    if contentConcepts.isEmpty {
      seen.removeAll()
      for term in allTerms where seen.insert(term).inserted {
        contentConcepts.append(QueryConcept(term: term, stem: stem(term)))
      }
    }

    let strictFTSQuery =
      allTerms
      .map { ftsPrefixTerm($0) }
      .joined(separator: " AND ")

    let stemmedAndCandidate: String
    if isSingleIdentifierQuery || contentConcepts.isEmpty {
      stemmedAndCandidate = strictFTSQuery
    } else {
      stemmedAndCandidate =
        contentConcepts
        .map { conceptClause($0) }
        .joined(separator: " AND ")
    }
    let stemmedAndFTSQuery: String? =
      (!stemmedAndCandidate.isEmpty && stemmedAndCandidate != strictFTSQuery)
      ? stemmedAndCandidate
      : nil

    let minShouldMatch: Int
    let relaxedOrFTSQuery: String?
    if !isSingleIdentifierQuery && contentConcepts.count >= 3 {
      minShouldMatch = max(2, contentConcepts.count / 3)
      relaxedOrFTSQuery =
        contentConcepts
        .map { conceptClause($0) }
        .joined(separator: " OR ")
    } else {
      minShouldMatch = contentConcepts.count
      relaxedOrFTSQuery = nil
    }

    let conceptsAreASCII = contentConcepts.allSatisfy {
      $0.termUTF8.allSatisfy { $0 < 128 } && $0.stemUTF8.allSatisfy { $0 < 128 }
    }

    return QueryPlan(
      rawQuery: trimmed,
      foldedQuery: foldedQuery,
      foldedQueryUTF8: Array(foldedQuery.utf8),
      allTerms: allTerms,
      concepts: contentConcepts,
      conceptsAreASCII: conceptsAreASCII,
      isSingleIdentifierQuery: isSingleIdentifierQuery,
      minimumShouldMatch: minShouldMatch,
      strictFTSQuery: strictFTSQuery,
      stemmedAndFTSQuery: stemmedAndFTSQuery,
      relaxedOrFTSQuery: relaxedOrFTSQuery
    )
  }

  private nonisolated static func ftsPrefixTerm(_ token: String) -> String {
    "\"\(token)\"*"
  }

  private nonisolated static func conceptClause(_ concept: QueryConcept) -> String {
    if concept.hasDistinctStem {
      return "(\(ftsPrefixTerm(concept.term)) OR \(ftsPrefixTerm(concept.stem)))"
    }
    return ftsPrefixTerm(concept.term)
  }

  // MARK: - BM25 + Distinct-Concept Coverage Scoring

  /// Evaluates a candidate against `plan`, combining SQLite's column-weighted BM25 score with
  /// distinct-concept coverage and structural exactness boosts (`title` > `path` > `headings` >
  /// `body`). Returns `nil` when a relaxed-OR candidate falls below `plan.minimumShouldMatch`.
  nonisolated static func scoreCandidate(
    _ candidate: CandidateInput,
    plan: QueryPlan
  ) -> ScoredMatch? {
    let titleBytes = foldedUTF8Bytes(of: candidate.title)
    let pathBytes = foldedUTF8Bytes(of: candidate.displayPath)
    let headingsBytes = candidate.headings.isEmpty ? [] : foldedUTF8Bytes(of: candidate.headings)
    let bodyBytes = foldedUTF8Bytes(of: candidate.body)

    let phraseBytes = plan.foldedQueryUTF8
    let phraseNonEmpty = !phraseBytes.isEmpty
    let titleContainsPhrase =
      phraseNonEmpty && containsUTF8Substring(titleBytes, needle: phraseBytes)
    let pathContainsPhrase =
      phraseNonEmpty && containsUTF8Substring(pathBytes, needle: phraseBytes)
    let headingsContainsPhrase =
      phraseNonEmpty && !headingsBytes.isEmpty
      && containsUTF8Substring(headingsBytes, needle: phraseBytes)
    let bodyContainsPhrase =
      phraseNonEmpty && containsUTF8Substring(bodyBytes, needle: phraseBytes)

    let concepts = plan.concepts
    let conceptCount = concepts.count

    let titleMask = matchConcepts(concepts, areASCII: plan.conceptsAreASCII, inUTF8: titleBytes)
    let pathMask = matchConcepts(concepts, areASCII: plan.conceptsAreASCII, inUTF8: pathBytes)
    let headingsMask =
      headingsBytes.isEmpty
      ? ConceptMatchMask(count: conceptCount)
      : matchConcepts(concepts, areASCII: plan.conceptsAreASCII, inUTF8: headingsBytes)
    let bodyMask = matchConcepts(concepts, areASCII: plan.conceptsAreASCII, inUTF8: bodyBytes)

    var totalMatched = 0
    var exactMatched = 0
    var titleMatched = 0
    var pathMatched = 0
    var headingsMatched = 0
    var bodyMatchedCount = 0

    for i in 0..<conceptCount {
      let tAny = titleMask.any[i]
      let pAny = pathMask.any[i]
      let hAny = headingsMask.any[i]
      let bAny = bodyMask.any[i]
      if tAny { titleMatched += 1 }
      if pAny { pathMatched += 1 }
      if hAny { headingsMatched += 1 }
      if bAny { bodyMatchedCount += 1 }
      if tAny || pAny || hAny || bAny {
        totalMatched += 1
      }
      if titleMask.exact[i] || pathMask.exact[i] || headingsMask.exact[i] || bodyMask.exact[i] {
        exactMatched += 1
      }
    }

    if candidate.stage == .relaxedOr && totalMatched < plan.minimumShouldMatch {
      return nil
    }

    let matchKind: WorkspaceSearchResult.MatchKind
    if titleContainsPhrase || (conceptCount > 0 && titleMatched == conceptCount) {
      matchKind = .title
    } else if pathContainsPhrase || (conceptCount > 0 && pathMatched == conceptCount) {
      matchKind = .path
    } else if candidate.stage == .relaxedOr && titleMatched >= plan.minimumShouldMatch
      && titleMatched >= pathMatched
    {
      matchKind = .title
    } else if candidate.stage == .relaxedOr && pathMatched >= plan.minimumShouldMatch {
      matchKind = .path
    } else {
      matchKind = .body
    }

    var score = 0.0
    switch candidate.stage {
    case .strictAnd:
      score += 120.0
    case .stemmedAnd:
      score += 85.0
    case .relaxedOr:
      score += 0.0
    case .substringFallback:
      score += 10.0
    }

    let denom = Double(max(1, conceptCount))
    let coverage = Double(totalMatched) / denom
    let exactCoverage = Double(exactMatched) / denom
    // Quadratic + linear distinct-concept coverage guarantees multi-concept hits outrank
    // single-term repetition.
    score += coverage * coverage * 65.0 + Double(totalMatched) * 14.0 + exactCoverage * 15.0

    // Structural field boosts (title > path > headings > body).
    if titleContainsPhrase {
      score += 48.0
    } else if conceptCount > 0 && titleMatched == conceptCount {
      score += 30.0
    } else if titleMatched > 0 {
      score += (Double(titleMatched) / denom) * 18.0
    }

    if pathContainsPhrase {
      score += 36.0
    } else if conceptCount > 0 && pathMatched == conceptCount {
      score += 22.0
    } else if pathMatched > 0 {
      score += (Double(pathMatched) / denom) * 12.0
    }

    if headingsContainsPhrase {
      score += 20.0
    } else if conceptCount > 0 && headingsMatched == conceptCount {
      score += 14.0
    } else if headingsMatched > 0 {
      score += (Double(headingsMatched) / denom) * 10.0
    }

    if bodyContainsPhrase {
      score += 10.0
    }

    // SQLite FTS5 bm25() returns negative scores (more negative = stronger match).
    let bm25Magnitude = max(0.0, -candidate.bm25Score)
    score += min(bm25Magnitude * 2.5, 65.0)

    let quantized = max(1, Int((score * 100.0).rounded()))
    return ScoredMatch(
      matchKind: matchKind,
      score: quantized,
      bodyMatched: bodyContainsPhrase || bodyMatchedCount > 0,
      matchedConceptCount: totalMatched
    )
  }

  private struct ConceptMatchMask {
    var exact: [Bool]
    var any: [Bool]

    init(count: Int) {
      self.exact = Array(repeating: false, count: count)
      self.any = Array(repeating: false, count: count)
    }
  }

  private nonisolated static func foldedUTF8Bytes(of text: String) -> [UInt8] {
    guard !text.isEmpty else { return [] }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(text.utf8.count)
    appendFoldedUTF8(of: text, to: &bytes)
    return bytes
  }

  /// Fast raw UTF-8 byte substring check avoiding Swift's Unicode canonical-equivalence overhead
  /// on already-folded byte buffers.
  private nonisolated static func containsUTF8Substring(_ haystack: [UInt8], needle: [UInt8])
    -> Bool
  {
    let nLen = needle.count
    let hLen = haystack.count
    guard nLen > 0, hLen >= nLen else { return false }
    let first = needle[0]
    let lastStart = hLen - nLen
    if nLen == 1 {
      for idx in 0...lastStart where haystack[idx] == first {
        return true
      }
      return false
    }
    let lastByte = needle[nLen - 1]
    var idx = 0
    while idx <= lastStart {
      if haystack[idx] == first && haystack[idx + nLen - 1] == lastByte {
        var matched = true
        var offset = 1
        while offset < nLen - 1 {
          if haystack[idx + offset] != needle[offset] {
            matched = false
            break
          }
          offset += 1
        }
        if matched { return true }
      }
      idx += 1
    }
    return false
  }

  /// Single-pass UTF-8 token-prefix matcher matching FTS5 prefix semantics (`term*` and `stem*`)
  /// without Swift grapheme-cluster iteration or substring false positives.
  private nonisolated static func matchConcepts(
    _ concepts: [QueryConcept],
    areASCII: Bool,
    inUTF8 utf8: [UInt8]
  ) -> ConceptMatchMask {
    let count = concepts.count
    var mask = ConceptMatchMask(count: count)
    guard count > 0, !utf8.isEmpty else { return mask }

    if areASCII {
      var remainingExact = count
      let len = utf8.count
      var idx = 0
      while idx < len {
        let byte = utf8[idx]
        if isASCIIAlnum(byte) {
          let start = idx
          idx += 1
          while idx < len && isASCIIAlnum(utf8[idx]) {
            idx += 1
          }
          let tokenLen = idx - start
          for i in 0..<count {
            if mask.exact[i] { continue }
            let concept = concepts[i]
            if hasUTF8Prefix(utf8, start: start, length: tokenLen, prefix: concept.termUTF8) {
              mask.exact[i] = true
              mask.any[i] = true
              remainingExact -= 1
              if remainingExact == 0 { return mask }
            } else if !mask.any[i], concept.hasDistinctStem,
              hasUTF8Prefix(utf8, start: start, length: tokenLen, prefix: concept.stemUTF8)
            {
              mask.any[i] = true
            }
          }
        } else {
          idx += 1
        }
      }
      return mask
    }

    let text = String(decoding: utf8, as: UTF8.self)
    var remainingExact = count
    forEachToken(inFolded: text) { token in
      for i in 0..<count {
        if mask.exact[i] { continue }
        let concept = concepts[i]
        if token.hasPrefix(concept.term) {
          mask.exact[i] = true
          mask.any[i] = true
          remainingExact -= 1
          if remainingExact == 0 { return false }
        } else if !mask.any[i], concept.hasDistinctStem, token.hasPrefix(concept.stem) {
          mask.any[i] = true
        }
      }
      return true
    }
    return mask
  }

  private nonisolated static func isASCIIAlnum(_ byte: UInt8) -> Bool {
    (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
  }

  private nonisolated static func hasUTF8Prefix(
    _ buffer: [UInt8],
    start: Int,
    length: Int,
    prefix: [UInt8]
  ) -> Bool {
    let prefixLen = prefix.count
    guard length >= prefixLen else { return false }
    for offset in 0..<prefixLen {
      if buffer[start + offset] != prefix[offset] {
        return false
      }
    }
    return true
  }

  // MARK: - Single-Pass Folded Snippet Extraction

  /// Finds the best matching range in `original` (preferring full phrase, then exact concept,
  /// then stemmed concept) in a single folded UTF-8 pass without combinatorial `polishLVariants`
  /// or per-line heap String allocations.
  nonisolated static func firstMatchRange(
    in original: String,
    plan: QueryPlan
  ) -> Range<String.Index>? {
    guard !original.isEmpty else { return nil }

    var exactLineRange: Range<String.Index>?
    var exactNeedle: String?
    var stemLineRange: Range<String.Index>?
    var stemNeedle: String?

    let orderedExact: [(String, [UInt8])] = plan.concepts
      .map { ($0.term, $0.termUTF8) }
      .sorted { $0.1.count > $1.1.count }
    let orderedStems: [(String, [UInt8])] = plan.concepts
      .filter(\.hasDistinctStem)
      .map { ($0.stem, $0.stemUTF8) }
      .sorted { $0.1.count > $1.1.count }

    let phraseBytes = plan.foldedQueryUTF8
    let utf8View = original.utf8
    var lineBytes: [UInt8] = []
    lineBytes.reserveCapacity(256)

    var cursor = utf8View.startIndex
    while cursor < utf8View.endIndex {
      var lineEnd = cursor
      while lineEnd < utf8View.endIndex {
        let byte = utf8View[lineEnd]
        if byte == 0x0A || byte == 0x0D {
          break
        }
        lineEnd = utf8View.index(after: lineEnd)
      }

      if lineEnd > cursor {
        lineBytes.removeAll(keepingCapacity: true)
        let slice = original[cursor..<lineEnd]
        appendFoldedUTF8(ofSubstring: slice, to: &lineBytes)

        if !phraseBytes.isEmpty,
          containsUTF8Substring(lineBytes, needle: phraseBytes),
          let range = mapFoldedNeedle(
            plan.foldedQuery, inOriginalSlice: slice, requireTokenPrefix: false)
        {
          return range
        }
        if exactLineRange == nil,
          let exact = firstMatchingUTF8TokenNeedle(
            orderedExact, areASCII: plan.conceptsAreASCII, inFoldedUTF8: lineBytes)
        {
          exactLineRange = cursor..<lineEnd
          exactNeedle = exact
        } else if exactLineRange == nil,
          stemLineRange == nil,
          let stem = firstMatchingUTF8TokenNeedle(
            orderedStems, areASCII: plan.conceptsAreASCII, inFoldedUTF8: lineBytes)
        {
          stemLineRange = cursor..<lineEnd
          stemNeedle = stem
        }
      }

      if lineEnd < utf8View.endIndex {
        cursor = utf8View.index(after: lineEnd)
      } else {
        break
      }
    }

    if let lineRange = exactLineRange, let needle = exactNeedle {
      return mapFoldedNeedle(
        needle, inOriginalSlice: original[lineRange], requireTokenPrefix: true)
    }
    if let lineRange = stemLineRange, let needle = stemNeedle {
      return mapFoldedNeedle(
        needle, inOriginalSlice: original[lineRange], requireTokenPrefix: true)
    }

    // Substring fallback (e.g. infix query like "liczek" inside "pliczek").
    if !plan.foldedQuery.isEmpty {
      return mapFoldedNeedle(
        plan.foldedQuery, inOriginalSlice: original[...], requireTokenPrefix: false)
    }
    return nil
  }

  private nonisolated static func appendFoldedUTF8(
    ofSubstring slice: Substring,
    to out: inout [UInt8]
  ) {
    let handledContiguous: Bool =
      slice.utf8.withContiguousStorageIfAvailable { buffer in
        appendFoldedUTF8(from: buffer, to: &out)
        return true
      } ?? false
    if !handledContiguous {
      appendFoldedUTF8(of: String(slice), to: &out)
    }
  }

  private nonisolated static func firstMatchingUTF8TokenNeedle(
    _ needles: [(String, [UInt8])],
    areASCII: Bool,
    inFoldedUTF8 utf8: [UInt8]
  ) -> String? {
    guard !needles.isEmpty, !utf8.isEmpty else { return nil }
    if areASCII {
      let len = utf8.count
      var idx = 0
      while idx < len {
        if isASCIIAlnum(utf8[idx]) {
          let start = idx
          idx += 1
          while idx < len && isASCIIAlnum(utf8[idx]) {
            idx += 1
          }
          let tokenLen = idx - start
          for (text, prefixBytes) in needles
          where hasUTF8Prefix(utf8, start: start, length: tokenLen, prefix: prefixBytes) {
            return text
          }
        } else {
          idx += 1
        }
      }
      return nil
    }
    let foldedLine = String(decoding: utf8, as: UTF8.self)
    var matched: String?
    forEachToken(inFolded: foldedLine) { token in
      for (text, _) in needles where token.hasPrefix(text) {
        matched = text
        return false
      }
      return true
    }
    return matched
  }

  /// Extracts a compact sidebar snippet centered around the best match in `body`.
  nonisolated static func makeSnippet(in body: String, plan: QueryPlan) -> String? {
    guard let matchRange = firstMatchRange(in: body, plan: plan) else { return nil }
    let start =
      body.index(matchRange.lowerBound, offsetBy: -70, limitedBy: body.startIndex)
      ?? body.startIndex
    let end =
      body.index(matchRange.upperBound, offsetBy: 90, limitedBy: body.endIndex)
      ?? body.endIndex
    let collapsed = body[start..<end]
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    let prefix = start > body.startIndex ? "..." : ""
    let suffix = end < body.endIndex ? "..." : ""
    return "\(prefix)\(collapsed)\(suffix)"
  }

  /// Maps a folded needle back to exact `Range<String.Index>` inside `slice` in one pass.
  private nonisolated static func mapFoldedNeedle(
    _ needle: String,
    inOriginalSlice slice: Substring,
    requireTokenPrefix: Bool
  ) -> Range<String.Index>? {
    guard !needle.isEmpty, !slice.isEmpty else { return nil }
    var folded = ""
    folded.reserveCapacity(slice.utf8.count)
    var indexMap: [String.Index] = []
    indexMap.reserveCapacity(slice.utf8.count)

    var idx = slice.startIndex
    while idx < slice.endIndex {
      let next = slice.index(after: idx)
      var charFolded = ""
      for scalar in slice[idx..<next].unicodeScalars {
        appendFoldedScalar(scalar, to: &charFolded)
      }
      for ch in charFolded {
        folded.append(ch)
        indexMap.append(idx)
      }
      idx = next
    }
    guard !folded.isEmpty else { return nil }

    var searchStart = folded.startIndex
    while searchStart < folded.endIndex,
      let found = folded.range(of: needle, range: searchStart..<folded.endIndex)
    {
      if requireTokenPrefix, found.lowerBound > folded.startIndex {
        let prev = folded[folded.index(before: found.lowerBound)]
        if prev.isLetter || prev.isNumber {
          searchStart = folded.index(after: found.lowerBound)
          continue
        }
      }
      let startOffset = folded.distance(from: folded.startIndex, to: found.lowerBound)
      let endOffset = folded.distance(from: folded.startIndex, to: found.upperBound)
      guard startOffset < indexMap.count, endOffset > 0 else { return nil }
      let origStart = indexMap[startOffset]
      let lastCharStart = indexMap[min(endOffset - 1, indexMap.count - 1)]
      let origEnd = slice.index(after: lastCharStart)
      return origStart..<origEnd
    }
    return nil
  }
}
