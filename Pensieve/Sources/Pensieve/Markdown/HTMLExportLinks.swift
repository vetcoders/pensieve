import Foundation

/// A document-relative base lets the browser resolve every kind of resource
/// URL, including URLs nested in stylesheets and responsive image candidates.
struct HTMLExportLinks {
  let baseURL: URL
  private let documentReference: String

  init?(source: URL?, destination: URL?) {
    guard let source, let destination, source.isFileURL, destination.isFileURL else { return nil }
    // Browser resolution follows URL spelling, including symlinks.
    let output = destination.standardized
    let from = output.deletingLastPathComponent().pathComponents
    let to = source.standardized.deletingLastPathComponent().pathComponents
    let common = zip(from, to).prefix(while: { $0 == $1 }).count
    guard common < from.count || common < to.count else { return nil }

    func relative(from start: [String], to end: [String], isDirectory: Bool) -> String {
      let components = Array(repeating: "..", count: start.count - common) + end.dropFirst(common)
      var path = URLComponents()
      path.path = "./" + components.joined(separator: "/") + (isDirectory ? "/" : "")
      return path.percentEncodedPath
    }

    guard let base = URL(string: relative(from: from, to: to, isDirectory: true)) else {
      return nil
    }
    baseURL = base
    documentReference = relative(from: to, to: output.pathComponents, isDirectory: false)
  }

  /// Under a base element, href="#here" would navigate to the resource
  /// directory. Link back to the exported HTML itself before applying its suffix.
  func reference(_ original: String) -> String {
    if original.isEmpty || original.hasPrefix("#") || original.hasPrefix("?") {
      return documentReference + original
    }
    return original
  }

  /// Only hyperlinks to this document need editing. Leave all resource
  /// attributes, CSS, script bodies, comments and literal examples verbatim.
  func rawHTML(_ html: String) -> String {
    let output = NSMutableString(string: html)
    let input = html as NSString
    for tag in Self.rawTags.matches(in: html, range: NSRange(location: 0, length: input.length))
      .reversed()
    {
      let attributes = tag.range(at: 3)
      guard attributes.location != NSNotFound else { continue }
      let name = input.substring(with: tag.range(at: 2)).lowercased()
      guard name == "a" || name == "area" else { continue }
      let text = input.substring(with: attributes) as NSString
      for attribute in Self.attributes.matches(
        in: text as String, range: NSRange(location: 0, length: text.length)
      ).reversed() {
        let name = text.substring(with: attribute.range(at: 1)).lowercased()
        guard name == "href" || name == "xlink:href",
          let value = (2...4).map({ attribute.range(at: $0) }).first(where: {
            $0.location != NSNotFound
          })
        else { continue }
        let original = text.substring(with: value)
        if reference(original) != original {
          output.insert(
            HTMLEmitter.escapeAttribute(documentReference), at: attributes.location + value.location
          )
        }
      }
    }
    return output as String
  }

  private static let rawTags = try! NSRegularExpression(
    pattern:
      #"(?is)<!--.*?(?:-->|$)|<(script|style|textarea|title)(?=[\s/>])(?:[^>"']|"[^"]*"|'[^']*')*>.*?(?:</\1\s*>|$)|<([a-z][a-z0-9:-]*)((?:[^>"']|"[^"]*"|'[^']*')*)>"#
  )
  private static let attributes = try! NSRegularExpression(
    pattern: #"(?i)\s+([^\s/="'<>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?"#)
}
