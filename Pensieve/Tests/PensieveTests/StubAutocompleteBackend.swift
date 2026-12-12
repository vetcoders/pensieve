import Foundation

@testable import Pensieve

struct StubAutocompleteBackend: AutocompleteCompleting {
  typealias CompletionHandler = @Sendable (String, UInt32) async throws -> String
  private let completionHandler: CompletionHandler

  init(
    completionHandler: @escaping CompletionHandler = { prefix, maxTokens in
      guard maxTokens > 0 else { return "" }
      guard !prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
      return " continuation"
    }
  ) {
    self.completionHandler = completionHandler
  }

  func complete(context: AutocompleteContext, maxTokens: UInt32) async throws -> String {
    try await completionHandler(context.beforeCursor, maxTokens)
  }
}
