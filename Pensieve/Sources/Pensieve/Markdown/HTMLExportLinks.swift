import Foundation

/// Keeps Markdown's relative resource URLs relative when the HTML save panel
/// chooses a different directory. No target is opened, read, or copied.
struct HTMLExportLinks {
  private let prefix: String

  init?(source: URL?, destination: URL?) {
    guard let source, let destination, source.isFileURL, destination.isFileURL else { return nil }
    let from = destination.deletingLastPathComponent().standardizedFileURL.pathComponents
    let to = source.deletingLastPathComponent().standardizedFileURL.pathComponents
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
      let attributes = tag.range(at: 1)
      guard attributes.location != NSNotFound else { continue }
      let text = input.substring(with: attributes)
      for attribute in Self.attributes.matches(
        in: text, range: NSRange(location: 0, length: attributes.length)
      ).reversed() {
        let name = (text as NSString).substring(with: attribute.range(at: 1)).lowercased()
        guard name == "src" || name == "href" else { continue }
        guard
          let value = (2...4).map({ attribute.range(at: $0) }).first(where: {
            $0.location != NSNotFound
          })
        else { continue }
        let original = (text as NSString).substring(with: value)
        guard reference(original) != original else { continue }
        output.insert(HTMLEmitter.escapeAttribute(prefix), at: attributes.location + value.location)
      }
    }
    return output as String
  }

  private static let rawTags = try! NSRegularExpression(
    pattern:
      #"(?is)<!--.*?(?:-->|$)|<(?:script|style|textarea|title)\b(?:[^>"']|"[^"]*"|'[^']*')*>.*?(?:</(?:script|style|textarea|title)\s*>|$)|<[a-z][a-z0-9:-]*((?:[^>"']|"[^"]*"|'[^']*')*)>"#
  )
  private static let attributes = try! NSRegularExpression(
    pattern: #"(?i)\s+([^\s/="'<>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?"#)

}
