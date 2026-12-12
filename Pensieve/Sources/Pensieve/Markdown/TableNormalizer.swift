import Foundation
import Markdown

enum TableNormalizer {
  private static let ansiPattern = "\u{001B}\\[[0-?]*[ -/]*[@-~]"
  private static let ansiRegex = try! NSRegularExpression(pattern: ansiPattern)

  private static let boxScalarValues: Set<UInt32> = [
    0x250C, 0x2510, 0x2514, 0x2518, 0x251C, 0x2524, 0x252C, 0x2534, 0x253C,
    0x2500, 0x2550, 0x2554, 0x2557, 0x255A, 0x255D, 0x2560, 0x2563, 0x2566,
    0x2569, 0x256C, 0x250F, 0x2513, 0x2517, 0x251B, 0x251D, 0x2525, 0x2533,
    0x253B, 0x256D, 0x256E, 0x2570, 0x256F, 0x2502, 0x2503, 0x2551,
  ]

  private static let borderScalarValues: Set<UInt32> = boxScalarValues.union([
    0x007C, 0x002B, 0x002D, 0x003D, 0x003A,
  ])

  private static let unicodeReplacements: [(String, String)] = [
    ("\u{2325}", "Option"),
    ("\u{2318}", "Cmd"),
    ("\u{21E7}", "Shift"),
    ("\u{2303}", "Ctrl"),
    ("\u{232B}", "Backspace"),
    ("\u{238B}", "Esc"),
    ("\u{21E5}", "Tab"),
    ("\u{21A9}", "Enter"),
    ("\u{2192}", "->"),
    ("\u{2190}", "<-"),
    ("\u{2191}", "^"),
    ("\u{2193}", "v"),
    ("\u{2713}", "[x]"),
    ("\u{2717}", "[ ]"),
    ("\u{2022}", "*"),
    ("\u{2026}", "..."),
    ("\u{2014}", "--"),
    ("\u{2013}", "-"),
    ("\u{201C}", "\""),
    ("\u{201D}", "\""),
    ("\u{2018}", "'"),
    ("\u{2019}", "'"),
  ]

  enum Source {
    case command
    case paste
  }

  /// Parse the surrounding document as well: a selected or pasted fragment
  /// does not include the fences or the header that may protect that fragment.
  static func normalize(
    _ text: String, asciiSafe: Bool = false, source: Source = .command,
    prefix: Substring = "", suffix: Substring = ""
  ) -> String {
    var protected = ProtectedTableLines()
    let context = prefix + text + suffix
    protected.visit(Document(parsing: String(context)))
    let firstLine = prefix.reduce(1) { isMarkdownLineEnding($1) ? $0 + 1 : $0 }
    var output = ""
    var buffer: [(body: String, ending: String)] = []

    func flushBuffer() {
      guard let last = buffer.last else { return }
      if let markdown = tableToMarkdown(buffer.map(\.body), source: source) {
        let ending = buffer.first?.ending ?? "\n"
        let converted = asciiSafe ? makeASCIISafe(markdown) : markdown
        output += converted.replacingOccurrences(of: "\n", with: ending) + last.ending
      } else {
        for line in buffer { output += line.body + line.ending }
      }
      buffer.removeAll(keepingCapacity: true)
    }

    var remaining = text[...]
    var line = firstLine
    while !remaining.isEmpty {
      let end = remaining.firstIndex(where: isMarkdownLineEnding) ?? remaining.endIndex
      let body = String(remaining[..<end])
      let ending = end == remaining.endIndex ? "" : String(remaining[end])
      remaining =
        end == remaining.endIndex
        ? remaining[end...] : remaining.suffix(from: remaining.index(after: end))
      let partialFirstLine = line == firstLine && prefix.last.map(isMarkdownLineEnding) == false
      let partialLastLine =
        remaining.isEmpty && ending.isEmpty && suffix.first.map(isMarkdownLineEnding) == false
      if partialFirstLine || partialLastLine {
        flushBuffer()
        output += body + ending
      } else if protected.code.contains(line) || protected.tables.contains(line) {
        flushBuffer()
        let convert = asciiSafe && protected.tables.contains(line) && looksLikeTableRow(body)
        output += (convert ? makeASCIISafe(body) : body) + ending
      } else if looksLikeTableRow(body) {
        buffer.append((body, ending))
      } else {
        flushBuffer()
        output += body + ending
      }
      line += 1
    }
    flushBuffer()
    return output
  }

  private struct ProtectedTableLines: MarkupWalker {
    var tables = IndexSet()
    var code = IndexSet()

    mutating func visitTable(_ table: Table) {
      if let range = table.range {
        tables.insert(integersIn: range.lowerBound.line...range.upperBound.line)
      }
    }

    mutating func visitCodeBlock(_ block: CodeBlock) {
      if let range = block.range {
        code.insert(integersIn: range.lowerBound.line...range.upperBound.line)
      }
    }
  }

  static func containsTableSmell(_ text: String) -> Bool {
    text.split(whereSeparator: isMarkdownLineEnding).contains { looksLikeTableRow(String($0)) }
  }

  private static func stripANSI(_ string: String) -> String {
    let range = NSRange(location: 0, length: (string as NSString).length)
    return ansiRegex.stringByReplacingMatches(
      in: string,
      options: [],
      range: range,
      withTemplate: ""
    )
  }

  // cmark source ranges count these three endings. Unicode separators are
  // ordinary content, including when a fence token immediately follows one.
  private static func isMarkdownLineEnding(_ character: Character) -> Bool {
    character == "\n" || character == "\r" || character == "\r\n"
  }

  private static func makeASCIISafe(_ text: String) -> String {
    unicodeReplacements.reduce(text) { partial, replacement in
      partial.replacingOccurrences(of: replacement.0, with: replacement.1)
    }
  }

  private static func normalizePipes(_ line: String) -> String {
    line
      .replacingOccurrences(of: "\u{2502}", with: "|")
      .replacingOccurrences(of: "\u{2503}", with: "|")
      .replacingOccurrences(of: "\u{2551}", with: "|")
      .replacingOccurrences(of: "\u{00A6}", with: "|")
  }

  private static func looksLikeBorderLine(_ line: String) -> Bool {
    let stripped = normalizePipes(stripANSI(line)).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !stripped.isEmpty else { return false }

    if stripped.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
      return false
    }

    return stripped.unicodeScalars.allSatisfy { scalar in
      CharacterSet.whitespacesAndNewlines.contains(scalar)
        || borderScalarValues.contains(scalar.value)
    }
  }

  private static func looksLikeTableRow(_ line: String) -> Bool {
    let stripped = stripANSI(line)
    if stripped.unicodeScalars.contains(where: { boxScalarValues.contains($0.value) }) {
      return true
    }

    let pipeNormalized = normalizePipes(stripped)
    let trimmed = pipeNormalized.trimmingCharacters(in: .whitespacesAndNewlines)

    if isASCIIBorder(trimmed) {
      return true
    }

    let pipeCount = trimmed.reduce(0) { count, character in
      count + (character == "|" ? 1 : 0)
    }
    return pipeCount >= 3 && (trimmed.hasPrefix("|") || trimmed.hasSuffix("|"))
  }

  private static func isASCIIBorder(_ line: String) -> Bool {
    guard line.hasPrefix("+"), line.hasSuffix("+"), line.count >= 3 else { return false }
    let inner = line.dropFirst().dropLast()
    return !inner.isEmpty
      && inner.allSatisfy { character in
        character == "-" || character == "=" || character == "+"
      }
  }

  private static func parseRowCells(_ line: String) -> [String]? {
    let normalized = normalizePipes(stripANSI(line))
    guard normalized.contains("|") else { return nil }

    var parts =
      normalized
      .split(separator: "|", omittingEmptySubsequences: false)
      .map(String.init)

    if parts.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      parts.removeFirst()
    }
    if parts.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      parts.removeLast()
    }

    let cells = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    return cells.isEmpty ? nil : cells
  }

  private static func tableToMarkdown(_ tableLines: [String], source: Source) -> String? {
    // A clipboard fragment with bare pipe rows can be a Markdown syntax
    // example, including a deliberately invalid table. Require a terminal
    // frame for automatic conversion. The explicit command can infer one.
    if source == .paste
      && !tableLines.contains(where: { line in
        let trimmed = stripANSI(line).trimmingCharacters(in: .whitespaces)
        return isASCIIBorder(trimmed)
          || trimmed.unicodeScalars.first.map { boxScalarValues.contains($0.value) } == true
      })
    {
      return nil
    }
    var data: [[String]] = []
    for line in tableLines {
      let stripped = stripANSI(line).trimmingCharacters(in: .whitespaces)
      if isASCIIBorder(stripped)
        || (looksLikeBorderLine(line) && !normalizePipes(stripped).contains("|"))
      {
        continue
      }
      // A literal pipe in a box-drawn cell is content. Replacing the frame
      // with Markdown pipes would also turn that content into a new column.
      if stripped.contains("|") && stripped != normalizePipes(stripped) { return nil }
      guard !stripped.contains("\\|"), let cells = parseRowCells(line) else { return nil }
      data.append(cells)
    }

    guard let commonWidth = data.first?.count, data.count >= 2,
      data.allSatisfy({ $0.count == commonWidth })
    else { return nil }

    var markdown: [String] = []
    markdown.append("| " + data[0].joined(separator: " | ") + " |")
    markdown.append("|" + Array(repeating: "---", count: commonWidth).joined(separator: "|") + "|")
    markdown.append(
      contentsOf: data.dropFirst().map { row in
        "| " + row.joined(separator: " | ") + " |"
      }
    )
    return markdown.joined(separator: "\n")
  }

}
