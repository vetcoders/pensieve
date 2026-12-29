import CryptoKit
import Foundation
import Synchronization

struct AskDocumentSnapshot: Sendable {
  let id: UUID
  let title: String
  let text: String
  /// What the user has highlighted in the editor right now, in UTF-16 units of
  /// `text`. Sampled with the snapshot, so it always describes this revision.
  var selectionUTF16: NSRange? = nil

  /// The highlighted text with its position in the same Character units every
  /// document tool speaks, or nil when nothing is selected. Without it a
  /// question about "the selected fragment" had nothing to resolve against.
  var selection: (offset: Int, text: String)? {
    guard let selectionUTF16, selectionUTF16.length > 0,
      let range = Range(selectionUTF16, in: text)
    else { return nil }
    return (text.distance(from: text.startIndex, to: range.lowerBound), String(text[range]))
  }

  var revision: String {
    SHA256.hash(data: Data((id.uuidString + text).utf8))
      .map { String(format: "%02x", $0) }.joined()
  }
}

/// Lightweight metadata for the currently bound document, readable without copying
/// the full editor buffer (`AskDocumentSnapshot.text`).
struct AskDocumentMetadata: Equatable, Sendable {
  let title: String
  let hasActiveSelection: Bool
  let selectionUTF16Length: Int
}

/// The editor buffer is the sole authority. Tools never infer a target from
/// desktop focus or a file path, and edits never write directly to disk.
final class DocumentToolHost: AskToolHosting, Sendable {
  private let documentID: UUID
  private let snapshot: @MainActor @Sendable () -> AskDocumentSnapshot?
  private let replace: @MainActor @Sendable (String, String) -> Bool
  private let metadata: (@MainActor @Sendable () -> AskDocumentMetadata?)?
  private let active = Mutex(true)

  init(
    documentID: UUID,
    snapshot: @escaping @MainActor @Sendable () -> AskDocumentSnapshot?,
    replace: @escaping @MainActor @Sendable (String, String) -> Bool,
    metadata: (@MainActor @Sendable () -> AskDocumentMetadata?)? = nil
  ) {
    self.documentID = documentID
    self.snapshot = snapshot
    self.replace = replace
    self.metadata = metadata
  }

  func isActive() -> Bool { active.withLock { $0 } }

  func invalidate() { active.withLock { $0 = false } }

  @MainActor
  func currentMetadata() -> AskDocumentMetadata? {
    guard active.withLock({ $0 }) else { return nil }
    return metadata?()
  }

  @MainActor
  func editTarget() -> AskEditTarget? {
    guard isActive(), let document = snapshot(), document.id == documentID else { return nil }
    return AskEditTarget(host: self, document: document.title)
  }

  @concurrent
  func execute(name: String, argumentsJson arguments: String) async throws -> String {
    try Task.checkCancellation()
    let document = try await MainActor.run {
      guard active.withLock({ $0 }), let document = snapshot(), document.id == documentID else {
        throw failure("This document session is no longer active.")
      }
      return document
    }
    let data = Data(arguments.utf8)
    let decoder = JSONDecoder()
    switch name {
    case "document_read":
      let request = try decoder.decode(Read.self, from: data)
      let count = document.text.count
      guard request.offset >= 0, request.fromEnd == true || request.offset <= count,
        (1...8000).contains(request.limit)
      else {
        throw failure("Read offset or limit is out of bounds.")
      }
      let start = request.fromEnd == true ? max(0, count - request.offset) : request.offset
      let text = String(document.text.dropFirst(start).prefix(request.limit))
      let end = start + text.count
      // The selection rides on every read: the model learns what the user has
      // highlighted from the same call that shows it the document.
      let selection: Any =
        document.selection.map {
          [
            "offset": $0.offset, "characters": $0.text.count,
            "text": String($0.text.prefix(Self.selectionPreviewLimit)),
            "truncated": $0.text.count > Self.selectionPreviewLimit,
          ] as [String: Any]
        } ?? NSNull()
      return try json([
        "title": document.title, "revision": document.revision, "text": text,
        "offset": start, "total_characters": count,
        "next_offset": end < count ? end as Any : NSNull(),
        "user_selection": selection,
      ])
    case "document_search":
      let request = try decoder.decode(Search.self, from: data)
      guard !request.query.isEmpty else { throw failure("Search text must not be empty.") }
      let offset = request.offset ?? 0
      let limit = request.limit ?? 30
      guard offset >= 0, offset <= document.text.count, (1...30).contains(limit) else {
        throw failure("Search offset or limit is out of bounds.")
      }
      var cursor = document.text.index(document.text.startIndex, offsetBy: offset)
      var matches: [[String: Any]] = []
      while cursor < document.text.endIndex, matches.count < limit,
        let range = document.text.range(of: request.query, range: cursor..<document.text.endIndex)
      {
        matches.append([
          "offset": document.text.distance(from: document.text.startIndex, to: range.lowerBound),
          "text": String(document.text[range.lowerBound...].prefix(160)),
        ])
        cursor = range.upperBound
      }
      return try json([
        "revision": document.revision, "matches": matches,
        "limit_reached": matches.count == limit,
        "next_offset": matches.count == limit && cursor < document.text.endIndex
          ? document.text.distance(from: document.text.startIndex, to: cursor) as Any : NSNull(),
      ])
    case "document_replace":
      let request = try decoder.decode(Replacement.self, from: data)
      guard request.revision == document.revision else {
        throw failure("The document changed. Read its current revision before editing.")
      }
      let range: Range<String.Index>
      if request.oldText.isEmpty {
        guard document.text.isEmpty else {
          throw failure("Empty old_text is allowed only for an empty document.")
        }
        range = document.text.startIndex..<document.text.endIndex
      } else {
        guard let match = document.text.range(of: request.oldText) else {
          throw failure("The exact text to replace was not found. Read again.")
        }
        let next = document.text.index(after: match.lowerBound)
        guard document.text.range(of: request.oldText, range: next..<document.text.endIndex) == nil
        else {
          throw failure("The text is not unique. Include more surrounding text.")
        }
        range = match
      }
      var updated = document.text
      updated.replaceSubrange(range, with: request.newText)
      let replacement = updated
      let current = try await MainActor.run {
        try Task.checkCancellation()
        guard active.withLock({ $0 }), let live = snapshot(), live.id == documentID,
          live.text == document.text, replace(document.text, replacement), let current = snapshot(),
          current.id == documentID, current.text == replacement
        else { throw failure("The editor did not accept this edit. Read again.") }
        return current
      }
      return try json(["edited": true, "revision": current.revision, "direct_file_write": false])
    default:
      throw failure("Unknown document tool.")
    }
  }

  /// Same ceiling as one `document_read` page; a longer selection is reported
  /// with its offset and length so the rest can be read normally.
  private static let selectionPreviewLimit = 8000

  private func failure(_ message: String) -> AskAgentError { .failure(msg: message) }

  private func json(_ value: [String: Any]) throws -> String {
    String(
      decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
      as: UTF8.self)
  }

  private struct Read: Decodable {
    let offset: Int
    let limit: Int
    let fromEnd: Bool?
    enum CodingKeys: String, CodingKey {
      case offset, limit
      case fromEnd = "from_end"
    }
  }
  private struct Search: Decodable {
    let query: String
    let offset: Int?
    let limit: Int?
  }
  struct Replacement: Decodable {
    let revision: String
    let oldText: String
    let newText: String
    enum CodingKeys: String, CodingKey {
      case revision
      case oldText = "old_text"
      case newText = "new_text"
    }
  }
}
