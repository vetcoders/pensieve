import Foundation
import Synchronization

/// Workspace membership gates every path. Opening a file selects a live
/// DocumentToolHost, which remains the authority for revisions and undo.
final class WorkspaceToolHost: AskToolHosting, Sendable {
  private static let defaultSearchLimit = 5
  private static let searchLimitRange = 1...20
  private static let defaultListLimit = 100
  private static let listLimitRange = 1...500
  private static let maximumReadCharacters = 8000

  private let search: @Sendable (String, Int) async throws -> String
  private let containsPath: @Sendable (String) -> Bool
  private let readFile: @Sendable (String) throws -> String
  private let listFiles: (@Sendable () -> [String])?
  let allowedFileCount: Int
  private let active = Mutex(true)
  private let selectedDocument = Mutex<(path: String, host: DocumentToolHost)?>(nil)
  private let openDocument:
    (@Sendable (String, @escaping @Sendable () -> Bool) async throws -> DocumentToolHost)?

  init(
    search: @escaping @Sendable (String, Int) async throws -> String,
    containsPath: @escaping @Sendable (String) -> Bool,
    readFile: @escaping @Sendable (String) throws -> String,
    initialDocument: (path: String, host: DocumentToolHost)? = nil,
    openDocument: (
      @Sendable (String, @escaping @Sendable () -> Bool) async throws -> DocumentToolHost
    )? =
      nil,
    listFiles: (@Sendable () -> [String])? = nil,
    initialAllowedFileCount: Int? = nil
  ) {
    self.search = search
    self.containsPath = containsPath
    self.readFile = readFile
    self.openDocument = openDocument
    self.listFiles = listFiles
    self.allowedFileCount = initialAllowedFileCount ?? (initialDocument == nil ? 0 : 1)
    selectedDocument.withLock { $0 = initialDocument }
  }

  var activeDocumentPath: String? {
    selectedDocument.withLock { $0?.path }
  }

  var allowedFilePaths: [String] {
    if let listFiles {
      return listFiles()
    }
    if let path = selectedDocument.withLock({ $0?.path }) {
      return [path]
    }
    return []
  }

  @MainActor
  func activeDocumentMetadata() -> AskDocumentMetadata? {
    selectedDocument.withLock { $0?.host }?.currentMetadata()
  }

  @MainActor
  func editTarget() -> AskEditTarget? {
    guard isActive(), let selected = selectedDocument.withLock({ $0 }),
      let target = selected.host.editTarget()
    else { return nil }
    return selected.path.hasPrefix("draft:")
      ? target : AskEditTarget(host: selected.host, document: selected.path)
  }

  func isActive() -> Bool { active.withLock { $0 } }

  func invalidate() {
    active.withLock { $0 = false }
    let selected = selectedDocument.withLock { current in
      let previous = current
      current = nil
      return previous
    }
    selected?.host.invalidate()
  }

  @concurrent
  func execute(name: String, argumentsJson arguments: String) async throws -> String {
    try Task.checkCancellation()
    guard isActive() else { throw failure("This workspace session is no longer active.") }
    let data = Data(arguments.utf8)
    let decoder = JSONDecoder()
    switch name {
    case "document_open":
      let request = try decoder.decode(Open.self, from: data)
      guard containsPath(request.path), let openDocument else {
        throw failure("The document cannot be opened from this workspace.")
      }
      let host = try await openDocument(request.path, { [weak self] in self?.isActive() == true })
      try await MainActor.run {
        guard isActive() else {
          host.invalidate()
          throw failure("This workspace session is no longer active.")
        }
        selectedDocument.withLock { current in
          current?.host.invalidate()
          current = (request.path, host)
        }
      }
      // Cancellation may race the assignment; never leave a usable orphan.
      guard isActive() else {
        host.invalidate()
        throw failure("This workspace session is no longer active.")
      }
      return try json(["opened": true, "path": request.path, "document_tools_available": true])
    case "document_read", "document_search", "document_replace":
      guard let host = selectedDocument.withLock({ $0?.host }) else {
        throw failure("Open a workspace document with document_open first.")
      }
      return try await host.execute(name: name, argumentsJson: arguments)
    case "workspace_list":
      let request = try decoder.decode(List.self, from: data)
      let offset = request.offset ?? 0
      let limit = request.limit ?? Self.defaultListLimit
      guard offset >= 0, Self.listLimitRange.contains(limit) else {
        throw failure("List offset or limit is out of bounds.")
      }
      var paths = allowedFilePaths
      if let rawPrefix = request.prefix?.trimmingCharacters(in: .whitespacesAndNewlines),
        !rawPrefix.isEmpty
      {
        let needle = rawPrefix.lowercased()
        paths = paths.filter { $0.lowercased().contains(needle) }
      }
      let total = paths.count
      guard offset <= total else {
        throw failure("List offset or limit is out of bounds.")
      }
      let page = Array(paths.dropFirst(offset).prefix(limit))
      let end = offset + page.count
      return try json([
        "files": page,
        "offset": offset,
        "count": page.count,
        "total_files": total,
        "next_offset": end < total ? end as Any : NSNull(),
        "active_document": activeDocumentPath as Any? ?? NSNull(),
      ])
    case "workspace_search":
      let request = try decoder.decode(Search.self, from: data)
      let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !query.isEmpty else {
        throw failure("Missing required non-empty string field 'query'")
      }
      let limit = request.limit ?? Self.defaultSearchLimit
      guard Self.searchLimitRange.contains(limit) else {
        throw failure("Limit must be from 1 to 20.")
      }
      return try await search(query, limit)
    case "workspace_read":
      let request = try decoder.decode(Read.self, from: data)
      guard !request.path.isEmpty else {
        throw failure("Missing required non-empty string field 'path'")
      }
      let offset = request.offset ?? 0
      let limit = request.limit ?? Self.maximumReadCharacters
      guard offset >= 0, (1...Self.maximumReadCharacters).contains(limit) else {
        throw failure("Read offset or limit is out of bounds.")
      }
      guard containsPath(request.path) else {
        throw failure("Path is outside this workspace.")
      }
      if let selected = selectedDocument.withLock({ $0 }), selected.path == request.path {
        let live = try await selected.host.execute(
          name: "document_read",
          argumentsJson: try json(["offset": offset, "limit": limit]))
        var payload =
          try JSONSerialization.jsonObject(with: Data(live.utf8)) as? [String: Any] ?? [:]
        payload["path"] = request.path
        return try json(payload)
      }
      let file = try readFile(request.path)
      let total = file.count
      guard offset <= total else { throw failure("Read offset or limit is out of bounds.") }
      let text = String(file.dropFirst(offset).prefix(limit))
      let end = offset + text.count
      return try json([
        "path": request.path,
        "text": text,
        "offset": offset,
        "total_characters": total,
        "next_offset": end < total ? end as Any : NSNull(),
      ])
    default:
      throw failure("Unknown workspace tool.")
    }
  }

  private func failure(_ message: String) -> AskAgentError { .failure(msg: message) }

  private func json(_ value: [String: Any]) throws -> String {
    String(
      decoding: try JSONSerialization.data(
        withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
      as: UTF8.self)
  }

  private struct Search: Decodable {
    let query: String
    let limit: Int?
  }

  private struct List: Decodable {
    let offset: Int?
    let limit: Int?
    let prefix: String?
  }
  private struct Open: Decodable { let path: String }
  private struct Read: Decodable {
    let path: String
    let offset: Int?
    let limit: Int?
  }
}
