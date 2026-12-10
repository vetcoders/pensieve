import Foundation

/// Keeps Markdown's relative resource URLs relative when the HTML save panel
/// chooses a different directory. No target is opened, read, or copied.
struct HTMLExportLinks {
  private let prefix: String

  init?(source: URL?, destination: URL?) {
    guard let source, let destination, source.isFileURL, destination.isFileURL else { return nil }
    // Relative references follow browser URL resolution, including the spelling of symlink paths.
    let from = destination.deletingLastPathComponent().standardized.pathComponents
    let to = source.deletingLastPathComponent().standardized.pathComponents
    let common = zip(from, to).prefix(while: { $0 == $1 }).count
    guard common < from.count || common < to.count else { return nil }

    let components = Array(repeating: "..", count: from.count - common) + to.dropFirst(common)
    var path = URLComponents()
    path.path = components.joined(separator: "/") + "/"
    prefix = "./" + path.percentEncodedPath
  }

  func reference(_ original: String) -> String {
    guard !original.hasPrefix("/"), !original.hasPrefix("\\"),
      let url = URLComponents(string: original), url.scheme == nil, url.host == nil,
      !url.percentEncodedPath.isEmpty
    else { return original }
    return prefix + original
  }
  /// Process the author's HTML without reserializing it. Match complete tags
  /// first so text and quoted values containing markup are left alone.
  func rawHTML(_ html: String) -> String {
    let output = NSMutableString(string: html)
    let input = html as NSString
    for tag in Self.rawTags.matches(in: html, range: NSRange(location: 0, length: input.length))
      .reversed()
    {
      guard
        let attributes = [tag.range(at: 2), tag.range(at: 3)].first(where: {
          $0.location != NSNotFound
        })
      else { continue }
      let text = input.substring(with: attributes)
      for attribute in Self.attributes.matches(
        in: text, range: NSRange(location: 0, length: attributes.length)
      ).reversed() {
        let name = (text as NSString).substring(with: attribute.range(at: 1)).lowercased()
        guard name == "src" || name == "href" || name == "srcset" else { continue }
        guard
          let value = (2...4).map({ attribute.range(at: $0) }).first(where: {
            $0.location != NSNotFound
          })
        else { continue }
        let original = (text as NSString).substring(with: value)
        let range = NSRange(location: attributes.location + value.location, length: value.length)
        if name == "srcset" {
          output.replaceCharacters(in: range, with: sourceSet(original))
        } else if reference(original) != original {
          output.insert(HTMLEmitter.escapeAttribute(prefix), at: range.location)
        }
      }
    }
    return output as String
  }

  /// Follow the srcset token boundaries: commas inside a URL (including a data
  /// URL) are part of it; trailing commas and commas after descriptors end it.
  private func sourceSet(_ value: String) -> String {
    let whitespace: Set<Character> = [" ", "\t", "\r", "\n", "\u{c}", "\r\n"]
    var result = ""
    var cursor = value.startIndex
    while cursor < value.endIndex {
      let separators = value[cursor...].prefix { $0 == "," || whitespace.contains($0) }
      result += separators
      cursor = separators.endIndex
      let token = value[cursor...].prefix { !whitespace.contains($0) }
      guard !token.isEmpty else { break }
      if reference(String(token)) != token { result += HTMLEmitter.escapeAttribute(prefix) }
      result += token
      cursor = token.endIndex
      if token.last == "," { continue }

      let descriptorStart = cursor
      var inParentheses = false
      while cursor < value.endIndex {
        let character = value[cursor]
        value.formIndex(after: &cursor)
        if character == "," && !inParentheses { break }
        if character == "(" { inParentheses = true }
        if character == ")" { inParentheses = false }
      }
      result += value[descriptorStart..<cursor]
    }
    return result
  }

  private static let rawTags = try! NSRegularExpression(
    pattern:
      #"(?is)<!--.*?(?:-->|$)|<(script|style|textarea|title)(?=[\s/>])((?:[^>"']|"[^"]*"|'[^']*')*)>.*?(?:</\1\s*>|$)|<[a-z][a-z0-9:-]*((?:[^>"']|"[^"]*"|'[^']*')*)>"#
  )
  private static let attributes = try! NSRegularExpression(
    pattern: #"(?i)\s+([^\s/="'<>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?"#)

}
