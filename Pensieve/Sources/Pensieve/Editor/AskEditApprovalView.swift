import AppKit
import SwiftUI

struct AskEditDiffLine: Identifiable, Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case context
    case removed
    case added
  }

  let id: Int
  let kind: Kind
  let text: String

  var marker: String {
    switch kind {
    case .context: return " "
    case .removed: return "-"
    case .added: return "+"
    }
  }
}

struct AskEditReplacementPreview: Equatable, Sendable {
  var revision: String?
  var oldText: String
  var newText: String
  var lines: [AskEditDiffLine]
  var removedLineCount: Int
  var addedLineCount: Int
  var truncatedLineCount: Int
}

enum AskEditApprovalPayload: Equatable, Sendable {
  case replacement(AskEditReplacementPreview)
  case rawSummary(String)

  var canApprove: Bool {
    guard case .replacement(let preview) = self else { return false }
    return preview.revision != nil && preview.truncatedLineCount == 0
  }
}

/// Parses `document_replace` approval arguments (`old_text`, `new_text`,
/// `revision`) into a line-oriented human diff, with a graceful fallback to
/// pretty-printed JSON or raw text if the payload has an unexpected shape.
enum AskEditApprovalDiff {
  static func parse(summary: String) -> AskEditApprovalPayload {
    let data = Data(summary.utf8)
    if let replacement = try? JSONDecoder().decode(DocumentToolHost.Replacement.self, from: data),
      !replacement.revision.isEmpty
    {
      let computed = diffLines(oldText: replacement.oldText, newText: replacement.newText)
      return .replacement(
        AskEditReplacementPreview(
          revision: replacement.revision,
          oldText: replacement.oldText,
          newText: replacement.newText,
          lines: computed.lines,
          removedLineCount: computed.removed,
          addedLineCount: computed.added,
          truncatedLineCount: computed.truncated))
    }

    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let prettyData = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
      let pretty = String(data: prettyData, encoding: .utf8)
    {
      return .rawSummary(pretty)
    }
    return .rawSummary(summary)
  }

  static func diffLines(
    oldText: String, newText: String, maxLines: Int = .max
  ) -> (lines: [AskEditDiffLine], removed: Int, added: Int, truncated: Int) {
    let oldLines = splitLines(oldText)
    let newLines = splitLines(newText)

    let diff = newLines.difference(from: oldLines) { $0.utf8.elementsEqual($1.utf8) }
    var removedOffsets: Set<Int> = []
    var insertedOffsets: Set<Int> = []
    for change in diff {
      switch change {
      case .remove(let offset, _, _):
        removedOffsets.insert(offset)
      case .insert(let offset, _, _):
        insertedOffsets.insert(offset)
      }
    }

    var all: [(AskEditDiffLine.Kind, String)] = []
    all.reserveCapacity(oldLines.count + newLines.count)
    var oldIndex = 0
    var newIndex = 0
    var removedCount = 0
    var addedCount = 0

    while oldIndex < oldLines.count || newIndex < newLines.count {
      var emittedChange = false
      while oldIndex < oldLines.count, removedOffsets.contains(oldIndex) {
        all.append((.removed, oldLines[oldIndex]))
        removedCount += 1
        oldIndex += 1
        emittedChange = true
      }
      while newIndex < newLines.count, insertedOffsets.contains(newIndex) {
        all.append((.added, newLines[newIndex]))
        addedCount += 1
        newIndex += 1
        emittedChange = true
      }
      if !emittedChange, oldIndex < oldLines.count, newIndex < newLines.count {
        all.append((.context, newLines[newIndex]))
        oldIndex += 1
        newIndex += 1
      } else if !emittedChange {
        if oldIndex < oldLines.count {
          all.append((.removed, oldLines[oldIndex]))
          removedCount += 1
          oldIndex += 1
        } else if newIndex < newLines.count {
          all.append((.added, newLines[newIndex]))
          addedCount += 1
          newIndex += 1
        }
      }
    }

    let limit = max(1, maxLines)
    let truncated = max(0, all.count - limit)
    let bounded = all.prefix(limit).enumerated().map { index, entry in
      AskEditDiffLine(id: index, kind: entry.0, text: entry.1)
    }
    return (bounded, removedCount, addedCount, truncated)
  }

  /// Target height for the dedicated approval slot outside the 112pt composer
  /// cap. Always enough for header, scrollable diff body, and pinned buttons.
  static func recommendedHeight(for payload: AskEditApprovalPayload) -> CGFloat {
    let lineCount: Int
    switch payload {
    case .replacement(let preview):
      lineCount = max(2, preview.lines.count + (preview.truncatedLineCount > 0 ? 1 : 0))
    case .rawSummary(let raw):
      lineCount = max(2, splitLines(raw).count)
    }
    let chromeOverhead: CGFloat = 112
    let lineHeight: CGFloat = 17
    let desired = chromeOverhead + CGFloat(lineCount) * lineHeight
    return min(max(desired, AskSurfaceLayout.approvalMinHeight), AskSurfaceLayout.approvalMaxHeight)
  }

  private static func splitLines(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    return text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
      .map { String($0) }
  }
}

/// Dedicated, unclipped approval surface for `document_replace` tool calls.
/// Lives in its own layout slot above the composer so `Decline` and `Allow once`
/// remain visible at every supported window and floating panel height.
struct AskEditApprovalView: View {
  let request: AskToolApprovalRequest
  let tokens: ThemeTokens
  let onDecline: () -> Void
  let onApprove: () -> Void

  /// `nil` hides `Allow once`: a call without a bound document or a readable edit can only be
  /// declined.
  var approveAction: (() -> Void)? {
    guard request.document != nil,
      AskEditApprovalDiff.parse(summary: request.summary).canApprove
    else { return nil }
    return onApprove
  }

  var body: some View {
    let payload = AskEditApprovalDiff.parse(summary: request.summary)
    VStack(alignment: .leading, spacing: 8) {
      AskEditApprovalHeader(payload: payload, tokens: tokens)
      AskEditDiffBody(payload: payload, document: request.document, tokens: tokens)
      AskEditApprovalActions(onDecline: onDecline, onApprove: approveAction)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: tokens.source.nsColor))
    }
    .overlay {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(Color(nsColor: tokens.warning.nsColor).opacity(0.5), lineWidth: 1)
    }
    .padding(.horizontal, 12)
    .padding(.top, 4)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("pensieve.ask.approval")
  }
}

private struct AskEditApprovalHeader: View {
  let payload: AskEditApprovalPayload
  let tokens: ThemeTokens

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "pencil.and.outline")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Color(nsColor: tokens.warning.nsColor))
      Text("Allow this document edit?")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Color(nsColor: tokens.text.nsColor))
        .lineLimit(1)
      Spacer(minLength: 4)
      if case .replacement(let preview) = payload {
        HStack(spacing: 6) {
          if preview.removedLineCount > 0 {
            Text("-\(preview.removedLineCount)")
              .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
              .foregroundStyle(Color.red)
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Color.red.opacity(0.12), in: Capsule())
          }
          if preview.addedLineCount > 0 {
            Text("+\(preview.addedLineCount)")
              .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
              .foregroundStyle(Color.green)
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Color.green.opacity(0.12), in: Capsule())
          }
          if let revision = preview.revision {
            Text("rev \(revision.prefix(8))")
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(Color(nsColor: tokens.muted.nsColor))
              .lineLimit(1)
          }
        }
      }
    }
  }
}

private struct AskEditDiffBody: View {
  let payload: AskEditApprovalPayload
  let document: String?
  let tokens: ThemeTokens

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 1) {
        Text(document.map { "Document: \($0)" } ?? "No document is bound to this edit.")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color(nsColor: tokens.text.nsColor))
          .padding(8)
        switch payload {
        case .replacement(let preview):
          if preview.lines.isEmpty {
            Text("(No textual difference)")
              .font(monoFont)
              .foregroundStyle(Color(nsColor: tokens.muted.nsColor))
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
          } else {
            ForEach(preview.lines) { line in
              AskEditDiffRow(line: line, tokens: tokens, monoFont: monoFont)
            }
          }
          if preview.truncatedLineCount > 0 {
            Text("… \(preview.truncatedLineCount) more line(s) not shown")
              .font(.system(size: 10.5))
              .foregroundStyle(Color(nsColor: tokens.muted.nsColor))
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
          }
        case .rawSummary(let raw):
          Text("This edit could not be previewed.")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color(nsColor: tokens.text.nsColor))
            .padding(.horizontal, 8)
          Text(raw)
            .font(monoFont)
            .foregroundStyle(Color(nsColor: tokens.text.nsColor))
            .padding(8)
        }
      }
      .padding(.vertical, 4)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background {
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(Color(nsColor: tokens.codeBackground.nsColor))
    }
    .overlay {
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .strokeBorder(Color(nsColor: tokens.border.nsColor).opacity(0.55), lineWidth: 1)
    }
  }

  private var monoFont: Font {
    Font(ThemeTokens.font(tokens.monoFamily, 11.5, weight: .regular))
  }
}

private struct AskEditDiffRow: View {
  let line: AskEditDiffLine
  let tokens: ThemeTokens
  let monoFont: Font

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(line.marker)
        .font(monoFont.weight(.semibold))
        .foregroundStyle(markerColor)
        .frame(width: 10, alignment: .center)
      Text(line.text.isEmpty ? " " : line.text.replacingOccurrences(of: "\r", with: "␍"))
        .font(monoFont)
        .foregroundStyle(textColor)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 1.5)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(rowBackground)
  }

  private var markerColor: Color {
    switch line.kind {
    case .removed: return .red
    case .added: return .green
    case .context: return Color(nsColor: tokens.muted.nsColor)
    }
  }

  private var textColor: Color {
    switch line.kind {
    case .removed, .added: return Color(nsColor: tokens.text.nsColor)
    case .context: return Color(nsColor: tokens.muted.nsColor)
    }
  }

  private var rowBackground: Color {
    switch line.kind {
    case .removed: return Color.red.opacity(0.14)
    case .added: return Color.green.opacity(0.14)
    case .context: return Color.clear
    }
  }
}

private struct AskEditApprovalActions: View {
  let onDecline: () -> Void
  let onApprove: (() -> Void)?

  var body: some View {
    HStack(spacing: 8) {
      Spacer(minLength: 0)
      Button("Decline", role: .cancel, action: onDecline)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityIdentifier("pensieve.ask.approval.decline")
      if let onApprove {
        Button("Allow once", action: onApprove)
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .accessibilityIdentifier("pensieve.ask.approval.allow")
      }
    }
  }
}
