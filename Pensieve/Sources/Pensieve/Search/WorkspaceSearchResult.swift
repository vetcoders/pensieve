import Foundation

struct WorkspaceSearchResult: Identifiable, Hashable {
  enum MatchKind: Int, Hashable {
    case title
    case path
    case body
  }

  var document: DocumentRef
  var displayPath: String
  var snippet: String?
  var matchKind: MatchKind
  var score: Int
  var updatedAt: Date
  var semanticSnippet: String? = nil

  var id: URL { document.id }
  var title: String { document.title }
  var isAdHoc: Bool { document.isAdHoc }
}

struct WorkspaceBacklinkResult: Identifiable, Hashable {
  var sourceDocument: DocumentRef
  var displayPath: String
  var snippet: String?
  var matchedTarget: String
  var updatedAt: Date

  var id: URL { sourceDocument.id }
  var title: String { sourceDocument.title }
  var isAdHoc: Bool { sourceDocument.isAdHoc }
}
