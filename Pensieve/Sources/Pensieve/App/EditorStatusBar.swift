import SwiftUI

/// Bottom status bar for the editor scene — the Swift counterpart of the
/// `unicode-puzzles-portal` TextForge status bar.
///
/// Structure mirrors the reference (`label` + `value` items, grouped with
/// spacers): edit context on the left, document measurements in the middle,
/// render context on the right. All measurements come from `DocumentMetrics` /
/// `CaretPosition` so the counting semantics are testable and shareable with a
/// future Swift TextForge.
struct EditorStatusBar: View {
  @Environment(AppState.self) private var appState
  @EnvironmentObject private var themeManager: ThemeManager

  var onDictation: (() -> Void)?

  /// The chip and its two axes, named once so the AX contract has a single
  /// source. `scripts/ui-smoke.sh` looks the chip up by `appearanceIdentifier`
  /// on the live app and asserts both pickers are in the menu it opens — the
  /// only place that reachability can be proven, since `NSHostingView`
  /// publishes no accessibility tree in a headless test process (see
  /// `WindowErrorChromeRig`).
  static let appearanceIdentifier = "pensieve.statusbar.appearance"
  static let flavorPickerIdentifier = "pensieve.statusbar.flavorPicker"
  static let skinPickerIdentifier = "pensieve.statusbar.skinPicker"
  static let askToggleIdentifier = "pensieve.statusbar.askToggle"

  var body: some View {
    HStack(spacing: 14) {
      StatusBarMetricItem(label: "Mode", value: appState.mode.label)

      StatusBarCaretSection()

      Spacer(minLength: 8)

      StatusBarDocumentMetricsSection()

      Spacer(minLength: 8)

      if appState.documentIsDirty {
        HStack(spacing: 4) {
          Circle()
            .fill(Color(themeManager.skin.tokens.warning.nsColor))
            .frame(width: 5, height: 5)
          Text("Edited")
            .foregroundStyle(Color(themeManager.skin.tokens.warning.nsColor))
        }
        .accessibilityIdentifier("pensieve.statusbar.dirty")
      }

      appearanceChip

      if let onDictation {
        Button(action: onDictation) {
          Image(systemName: "mic").frame(width: 14)
        }
        .buttonStyle(.borderless)
        .help("Dictation")
        .accessibilityLabel("Dictation")
        .accessibilityIdentifier("pensieve.statusbar.dictation")
      }

      askToggleChip
    }
    .font(.system(size: 10.5))
    .lineLimit(1)
    .padding(.leading, 18)
    .padding(.trailing, 20)
    .frame(height: 26)
    .frame(maxWidth: .infinity)
    .background(.bar)
    .overlay(alignment: .top) {
      Divider()
    }
    .accessibilityIdentifier("pensieve.statusbar")
  }

  /// The reading-surface chip: `Theme / Flavor` in a hairline capsule that opens
  /// both appearance pickers. The PRIMARY home for either axis — the one in
  /// reach of the document being read — but since 14.08.2026 no longer the only
  /// one. The titlebar's appearance menu was removed when the toolbar ran out of
  /// width, and `Settings ▸ Appearance` now mirrors these two pickers for the
  /// windows this chip does not exist in (a launcher has no status bar) and for
  /// the narrow widths that can clip it. Both surfaces bind straight into the
  /// shared `ThemeManager`, so a change on either re-dresses every panel live
  /// and the two cannot drift apart.
  private var appearanceChip: some View {
    Menu {
      Picker("Flavor", selection: $themeManager.current) {
        ForEach(ThemeManager.Theme.allCases) { theme in
          Text(theme.displayName).tag(theme)
        }
      }
      .pickerStyle(.menu)
      .help("Markdown flavor — plain Markdown or GitHub Flavored")
      .accessibilityIdentifier(Self.flavorPickerIdentifier)

      // Reading-surface skin, orthogonal to the flavor: it re-dresses BOTH the
      // rendered preview and the source editor — surface, typography and syntax
      // tokens — without changing the markdown dialect.
      Picker("Theme", selection: $themeManager.skin) {
        ForEach(PensieveTheme.allCases) { skin in
          Label(skin.displayName, systemImage: skin.systemImage).tag(skin)
        }
      }
      .pickerStyle(.menu)
      .help("Preview theme — the reading surface for the rendered markdown")
      .accessibilityIdentifier(Self.skinPickerIdentifier)
    } label: {
      // Both axes, always, in this order: `EditorStatusBarAppearanceTests`
      // spells this format out rather than calling back into it, so a chip that
      // quietly drops an axis fails a test instead of shipping.
      Text("\(themeManager.skin.displayName) / \(themeManager.current.displayName)")
        .foregroundStyle(.primary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .overlay(
          RoundedRectangle(cornerRadius: 5, style: .continuous)
            .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
        )
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .help("Preview appearance — markdown flavor and reading theme")
    .accessibilityLabel("Preview Appearance")
    // The static label names the ACTION; without a value beside it the control
    // announces only that, and the current pair — which the sighted user reads
    // straight off the chip — reaches nobody else. Since this chip is the only
    // appearance entry point, that left the active skin and flavor discoverable
    // solely by opening both pickers and inspecting their checkmarks. Not
    // pinned in `EditorStatusBarAppearanceTests` on purpose: `NSHostingView`
    // publishes no accessibility tree in a test process (measured, see that
    // file's header), so a pin keyed on this would skip itself into a
    // permanent green. `scripts/ui-smoke.sh` is where it is observable.
    .accessibilityValue(
      "\(themeManager.skin.displayName) / \(themeManager.current.displayName)"
    )
    .accessibilityIdentifier(Self.appearanceIdentifier)
  }

  /// The Ask panel switch, living where the TextForge reference puts global
  /// chrome: the status bar. Same `@AppStorage` key the composer header and
  /// ContentView read, so the three surfaces cannot drift. When the panel is
  /// hidden and its thread is mid-stream, the chip carries the activity dot —
  /// an in-flight Ask is never invisible.
  private var askToggleChip: some View {
    AskToggleChip()
  }
}

/// A single `label · value` cell, matching the TextForge item shape: a muted
/// label and a tabular-figure value so digits don't jitter as they change.
private struct StatusBarMetricItem: View {
  let label: String
  let value: String

  var body: some View {
    HStack(spacing: 4) {
      Text(label)
        .foregroundStyle(.secondary)
      Text(value)
        .foregroundStyle(.primary)
        .monospacedDigit()
    }
    .fixedSize()
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(label): \(value)")
  }
}

/// Isolated caret/selection subview so arrow-key navigation invalidates ONLY
/// `Ln` / `Sel` and never forces `DocumentMetrics.measure` to re-scan the whole
/// document.
private struct StatusBarCaretSection: View {
  @Environment(AppState.self) private var appState

  var body: some View {
    let text = appState.activeDocumentText
    let caret = CaretPosition.resolve(utf16Offset: appState.caretUTF16Offset, in: text)
    let selectionCharacters = CaretPosition.scalarCount(
      utf16Offset: appState.caretUTF16Offset,
      utf16Length: appState.selectionUTF16Length,
      in: text)

    HStack(spacing: 14) {
      StatusBarMetricItem(label: "Ln", value: "\(caret.line):\(caret.column)")
      if selectionCharacters > 0 {
        StatusBarMetricItem(label: "Sel", value: "\(selectionCharacters)")
      }
    }
  }
}

/// Isolated document-metrics subview observing only `activeDocumentText` with a
/// backing `DocumentMetricsCache` so unchanged text (mode switches, theme flips,
/// caret movement) hits O(1) without rescanning a large buffer.
private struct StatusBarDocumentMetricsSection: View {
  @Environment(AppState.self) private var appState
  @State private var metricsCache = DocumentMetricsCache()

  var body: some View {
    let metrics = metricsCache.metrics(for: appState.activeDocumentText)
    HStack(spacing: 14) {
      StatusBarMetricItem(label: "Words", value: "\(metrics.words)")
      StatusBarMetricItem(label: "Chars", value: "\(metrics.characters)")
      StatusBarMetricItem(label: "Lines", value: "\(metrics.lines)")
      StatusBarMetricItem(label: "Bytes", value: "\(metrics.bytes)")
    }
  }
}

/// The live half of the status-bar Ask toggle. Observing the thread directly
/// (not the store) keeps streaming updates flowing into the chip; the store is
/// only asked for a NON-minting lookup so a document never opened for Ask does
/// not birth an empty thread just by being displayed.
private struct AskToggleChip: View {
  @EnvironmentObject private var askThreads: AskThreadStore
  @EnvironmentObject private var askPanelController: AskPanelController
  private var askVisible: Bool { askPanelController.isVisible }

  var body: some View {
    if let thread = askThreads.existingThread(for: askPanelController.activeThreadID) {
      button(isStreaming: thread.isStreaming, hasTurns: !thread.turns.isEmpty)
    } else {
      button(isStreaming: false, hasTurns: false)
    }
  }

  private func button(isStreaming: Bool, hasTurns: Bool) -> some View {
    Button {
      askPanelController.setVisible(!askVisible)
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "bubble.left.and.bubble.right")
          .font(.system(size: 10.5))
        if isStreaming {
          Circle()
            .fill(Color.accentColor)
            .frame(width: 5, height: 5)
            .accessibilityIdentifier("pensieve.statusbar.askStreaming")
        }
      }
      .foregroundStyle(askVisible || hasTurns ? .primary : .secondary)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .overlay(
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .stroke(
            askVisible ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.3),
            lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(askVisible ? "Hide the Ask panel" : "Show the Ask panel")
    .accessibilityLabel(askVisible ? "Hide Ask panel" : "Show Ask panel")
    .accessibilityIdentifier(EditorStatusBar.askToggleIdentifier)
  }
}
