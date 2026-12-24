import AppKit
import Combine
import PensieveMLXContract
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
  @Environment(AppState.self) private var appState
  @EnvironmentObject private var controller: AppController
  @EnvironmentObject private var themeManager: ThemeManager
  @ObservedObject private var providerOnboardingCoordinator: ProviderOnboardingCoordinator
  @StateObject private var providerSettingsTransition: ProviderOnboardingSettingsTransition
  @StateObject private var askThreads: AskThreadStore
  @ObservedObject private var askPanelController: AskPanelController
  @ObservedObject private var commandSurface: CommandSurfaceContext

  private var askPresentation: AskPresentationState { askPanelController.presentation }
  private var ownsAsk: Bool { commandSurface.controller === controller }
  @Binding private var hostWindow: NSWindow?
  @State private var dictation = DictationTake()
  @State private var showsDictation = false
  @ObservedObject private var providerSettings: ProviderSettings

  @MainActor
  init(
    hostWindow: Binding<NSWindow?> = .constant(nil),
    providerSettings: ProviderSettings = .shared,
    providerOnboardingCoordinator: ProviderOnboardingCoordinator? = nil,
    askThreads: AskThreadStore? = nil,
    askPanelController: AskPanelController? = nil,
    commandSurface: CommandSurfaceContext = .shared
  ) {
    let session = askPanelController ?? .shared
    _askPanelController = ObservedObject(wrappedValue: session)
    _commandSurface = ObservedObject(wrappedValue: commandSurface)
    _askThreads = StateObject(wrappedValue: askThreads ?? session.threads)
    _hostWindow = hostWindow
    _providerSettings = ObservedObject(wrappedValue: providerSettings)
    _providerOnboardingCoordinator = ObservedObject(
      wrappedValue: providerOnboardingCoordinator ?? .shared)
    _providerSettingsTransition = StateObject(
      wrappedValue: ProviderOnboardingSettingsTransition())
  }

  /// `View ▸ Show/Hide Sidebar` writes `appState.sidebarVisible`. The split
  /// view ignores that flag unless the column binding is the same value.
  private var sidebarColumnVisibility: Binding<NavigationSplitViewVisibility> {
    Binding(
      get: { appState.sidebarVisible ? .all : .detailOnly },
      set: { newValue in
        let visible = newValue != .detailOnly
        if appState.sidebarVisible != visible {
          appState.sidebarVisible = visible
        }
      }
    )
  }

  var body: some View {
    NavigationSplitView(columnVisibility: sidebarColumnVisibility) {
      SidebarView()
        .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
    } detail: {
      GeometryReader { proxy in
        let askEligible = true
        let dockPlaceholder =
          askEligible && ownsAsk && askPresentation.mode == .docked
          ? AskSurfaceLayout.displayedDockHeight(
            presentation: askPresentation, content: proxy.size) : 0
        ZStack(alignment: .topLeading) {
          VStack(spacing: 0) {
            if let sourceURL = appState.documentSession.recoverySourceURL {
              RecoveredFileBanner(
                sourceURL: sourceURL,
                saveToOriginal: { controller.saveActiveDocument() },
                saveAs: { saveRecoveredFileAs() }
              )
            }
            if appState.documentHasEditableBuffer {
              Rectangle()
                .fill(Color(themeManager.skin.tokens.border.nsColor).opacity(0.45))
                .frame(height: 1)
            }
            EditorPreviewSplit()
            // Deliberately OUTSIDE the buffer gate below: the errors that most need
            // saying (a workspace that will not open, a file that has moved, a
            // recovery draft that could not be written) can all land in a window
            // with nothing open, where the status bar does not exist.
            if case .banner(let error) = WindowErrorSurface.resolve(for: appState.currentError) {
              WindowErrorBanner(error: error) { appState.dismissVisibleError() }
            }
            // The docked surface draws exactly over this reserved band: both
            // are bottom-anchored against the same 26pt status reserve, with
            // or without banners above. Floating and hidden reserve nothing.
            if dockPlaceholder > 0 {
              Color.clear.frame(height: dockPlaceholder)
            }
            if appState.documentHasEditableBuffer {
              EditorStatusBar(onDictation: toggleDictation)
                .environmentObject(askThreads)
                .environmentObject(askPanelController)
                .opacity(appState.mode == .focus ? 0.45 : 1)
            }
          }
          if askEligible || ownsAsk {
            AskPanelHostView(
              controller: askPanelController,
              presentation: $askPanelController.presentation,
              contentSize: proxy.size,
              hostWindow: hostWindow,
              isActive: ownsAsk && askEligible,
              theme: themeManager.skin
            ) {
              AskSurfaceHost(
                providerSettings: providerSettings,
                askThreads: askThreads,
                threadID: askPanelController.activeThreadID,
                ownerContentSize: proxy.size,
                presentation: $askPanelController.presentation,
                askPanelController: askPanelController
              )
              .environment(appState)
              .environmentObject(controller)
              .environmentObject(themeManager)
              .environmentObject(askThreads)
              .preferredColorScheme(WindowChromeRecipe.skinChrome(for: themeManager.skin).window)
              .ignoresSafeArea(.container, edges: .top)
            }
          }
        }
        .overlay(alignment: .bottomTrailing) {
          if showsDictation {
            DictationTafla(
              take: dictation, theme: themeManager.skin,
              canStart: appState.documentHasEditableBuffer,
              canInsert: dictation.target == appState.documentSession.identity
                && appState.documentHasEditableBuffer,
              start: startDictation,
              insert: insertDictation,
              close: toggleDictation
            )
            .padding(.trailing, 16)
            .padding(.bottom, 40 + dockPlaceholder)
          }
        }
      }
      // Single unified titlebar backing across the entire detail column so
      // Editor | Preview split panes start cleanly below the toolbar with no
      // vertical divider slicing through toolbar icons and no left/right
      // colour or blur split.
      .background(
        Color(WindowChromeRecipe.titlebarGlassBackingColor(for: themeManager.skin))
          .ignoresSafeArea(.container, edges: .top)
      )
    }
    .onDisappear { dictation.cancel() }
    .task(id: ownsAsk && askPanelController.isVisible) {
      if ownsAsk, askPanelController.isVisible {
        _ = askPanelController.ensureThread(context: AskContextSelection.current(in: appState))
      }
    }
    .navigationTitle(
      DocumentWindowSurface.navigationTitle(
        hasEditableBuffer: appState.documentHasEditableBuffer,
        documentTitle: appState.documentTitle)
    )
    // 5.2: the subtitle carries the document's breadcrumb path; the dirty
    // "Edited" state it used to hold now lives in the status bar's marker.
    .navigationSubtitle(
      appState.documentHasEditableBuffer
        ? EditorToolbelt.breadcrumbSubtitle(
          for: appState.documentURL, workspaceRoots: appState.workspaceRoots)
        : ""
    )
    .toolbar { toolbelt }
    // The clipped-items ("»") menu the bridge cannot build on its own. Anchored
    // in the content, not the toolbar: a clipped item leaves the view tree, so a
    // sink living inside the toolbar would stop running exactly when the
    // overflow menu becomes the only way to reach a family.
    .background(ToolbarOverflowSink(families: toolbelt.overflowFamilies))
    // The ONE dispatch surface: every route (toolbar, Agents menu, sidebar)
    // lands as this window's pendingDispatchIntent and presents here, in the
    // window that raised it. `.sheet(item:)` keys presentation on the intent
    // itself, so a fresh request while the sheet is up swaps content instead
    // of queueing a second sheet (W2-G single-presentation discipline).
    .sheet(item: dispatchIntentBinding) { intent in
      DispatchPopover(
        controller: controller,
        intent: intent,
        defaultRoot: controller.defaultDispatchRoot(),
        onRootSelected: { appState.rememberDispatchRoot($0) },
        onClose: { appState.pendingDispatchIntent = nil }
      )
    }
    .sheet(isPresented: onboardingSheetBinding) {
      ProviderOnboardingView(
        isPresented: onboardingSheetBinding,
        hostWindow: hostWindow,
        settingsTransition: providerSettingsTransition,
        onSettingsTransitionFailure: { failure in
          appState.lastError = failure.userMessage
        },
        onSettingsPresentationFailure: { result in
          if let message = result.userMessage {
            appState.lastError = message
          }
        })
    }
    .onAppear {
      evaluateProviderOnboarding()
    }
    .onChange(of: hostWindow?.windowNumber) {
      evaluateProviderOnboarding()
    }
    .onChange(of: appState.aiAutocompleteEnabled) {
      providerOnboardingCoordinator.setAutocompleteEnabled(appState.aiAutocompleteEnabled)
      evaluateProviderOnboarding()
    }
    .onChange(of: providerOnboardingCoordinator.startupRestoreInProgress) {
      _, restoreInProgress in
      if !restoreInProgress {
        evaluateProviderOnboarding()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: NSWindow.didBecomeKeyNotification)
    ) { notification in
      guard let window = notification.object as? NSWindow,
        window === hostWindow
      else {
        return
      }
      evaluateProviderOnboarding()
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: .completionProviderSettingsDidChange)
    ) { notification in
      if let settings = notification.object as? ProviderSettings,
        settings !== providerSettings
      {
        return
      }
      providerOnboardingCoordinator.setProviderConfigured(providerSettings.isConfigured)
      evaluateProviderOnboarding()
    }
  }

  /// Built once per pass and used twice — as the toolbar's content and as the
  /// source of its overflow menu — so the two can never describe different
  /// toolbars.
  private var toolbelt: EditorToolbelt {
    EditorToolbelt(
      appState: appState,
      controller: controller,
      onDispatchToAgent: {
        controller.requestCurrentDocumentDispatch(workflow: "implement", source: .toolbar)
      },
      isDispatchDisabled:
        !appState.documentHasEditableBuffer
        || !SandboxCapabilities.allowsExternalAgentDispatch(),
      dispatchHelp:
        SandboxCapabilities.allowsExternalAgentDispatch()
        ? "Dispatch to Agent"
        : SandboxCapabilities.dispatchUnavailableExplanation)
  }

  private func toggleDictation() {
    showsDictation.toggle()
    if !showsDictation { dictation.cancel() }
  }

  private func startDictation() {
    guard appState.documentHasEditableBuffer, let identity = appState.documentSession.identity
    else { return }
    dictation.start(
      target: identity, activeText: appState.activeDocumentText, openNotes: appState.openFiles)
  }

  private func insertDictation() {
    guard appState.documentHasEditableBuffer,
      dictation.target == appState.documentSession.identity,
      !dictation.transcript.isEmpty
    else { return }
    guard let editor = hostWindow?.firstResponder as? MarkdownTextView,
      editor.isEditable, editor.window === hostWindow
    else {
      dictation.requireEditorFocus()
      return
    }
    if editor.insertTextAtSelection(dictation.transcript) {
      dictation.consumeTranscript()
    }
  }

  private var dispatchIntentBinding: Binding<DispatchIntent?> {
    Binding(
      get: { appState.pendingDispatchIntent },
      set: { appState.pendingDispatchIntent = $0 }
    )
  }

  private var onboardingSheetBinding: Binding<Bool> {
    Binding(
      get: { providerOnboardingCoordinator.isPresented(in: hostWindowID) },
      set: { isPresented in
        if !isPresented,
          providerOnboardingCoordinator.isPresented(in: hostWindowID)
        {
          providerOnboardingCoordinator.dismiss()
        }
      }
    )
  }

  private var hostWindowID: ObjectIdentifier? {
    hostWindow.map(ObjectIdentifier.init)
  }

  private func evaluateProviderOnboarding() {
    providerOnboardingCoordinator.initializeIfNeeded(
      autocompleteEnabled: appState.aiAutocompleteEnabled,
      providerConfigured: providerSettings.isConfigured)
    providerOnboardingCoordinator.evaluate(
      windowID: hostWindowID,
      isKeyWindow: hostWindow?.isKeyWindow == true)
  }

  private func saveRecoveredFileAs() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [
      UTType(filenameExtension: "md"),
      UTType(filenameExtension: "markdown"),
      .plainText,
    ].compactMap { $0 }
    panel.canCreateDirectories = true
    panel.directoryURL = appState.documentSession.recoverySourceURL?.deletingLastPathComponent()
    panel.nameFieldStringValue =
      appState.documentSession.recoverySourceURL?.lastPathComponent ?? "Recovered.md"
    panel.prompt = "Save"
    if panel.runModal() == .OK, let url = panel.url {
      controller.saveActiveDocument(as: url)
    }
  }
}

private struct RecoveredFileBanner: View {
  let sourceURL: URL
  let saveToOriginal: () -> Void
  let saveAs: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: "lifepreserver")
      VStack(alignment: .leading, spacing: 2) {
        Text("Recovered unsaved changes")
          .font(.callout.weight(.semibold))
        Text(sourceURL.path)
          .font(.caption)
          .lineLimit(1)
          .truncationMode(.middle)
        Text("The original file has not been overwritten.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      Button("Save to Original", action: saveToOriginal)
      Button("Save As…", action: saveAs)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(.orange.opacity(0.12))
    .accessibilityIdentifier("pensieve.recoveredFile.banner")
  }
}

struct EditorPreviewSplit: View {
  @Environment(AppState.self) private var appState
  @State private var scrollSyncCoordinator = ScrollSyncCoordinator()
  @State private var previewContinuity = PreviewContinuityStore()

  /// Minimum pane width below which `.split` collapses to a single pane.
  /// Two panes × 260 + ~40 chrome = 560; below that, side-by-side stops
  /// being usable.
  static let narrowSplitThreshold: CGFloat = 580
  static let paneMinWidth: CGFloat = 260

  var body: some View {
    GeometryReader { geo in
      content(forWidth: geo.size.width)
    }
    .frame(
      minWidth: Self.paneMinWidth, maxWidth: .infinity,
      minHeight: 0, maxHeight: .infinity
    )
    .onDisappear {
      previewContinuity.invalidateLiveSession()
    }
  }

  @ViewBuilder
  private func content(forWidth width: CGFloat) -> some View {
    // The launcher-vs-editor split lives in `DocumentWindowSurface` so the
    // new-tab lifecycle can pin it without building a view tree — a staged open
    // is bufferless too, and must not look like the idle empty state.
    let surface = DocumentWindowSurface.resolve(
      isLoading: appState.documentIsLoading,
      hasEditableBuffer: appState.documentHasEditableBuffer)
    let keepsLivePreview =
      surface == .editor
      && (appState.mode == .preview
        || (appState.mode == .split && width >= Self.narrowSplitThreshold))
    let _ = previewContinuity.configureForLayout(
      keepsLiveSession: keepsLivePreview,
      resetScroll: surface != .editor)

    switch surface {
    case .opening:
      DocumentOpeningView(title: appState.documentTitle)
    case .launcher:
      DocumentEmptyStateView()
    case .editor:
      switch appState.mode {
      case .source:
        EditorView()
      case .focus:
        FocusedEditorView()
      case .preview:
        PreviewView(continuityStore: previewContinuity)
      case .split:
        if width < Self.narrowSplitThreshold {
          // Window is too narrow for a real two-pane view; honor the
          // editor as source-of-truth. User can switch to .preview to
          // see rendered output.
          EditorView()
        } else {
          // Both panes claim an equal ideal share of the window: NSSplitView
          // seeds the divider from the subviews' ideal widths, and without an
          // explicit ideal the editor's and preview's intrinsic sizes fight —
          // whichever wins collapses the other pane to its minimum.
          HSplitView {
            EditorView(scrollSyncCoordinator: scrollSyncCoordinator)
              .frame(minWidth: Self.paneMinWidth, idealWidth: width / 2, maxWidth: .infinity)
            PreviewView(
              scrollSyncCoordinator: scrollSyncCoordinator,
              continuityStore: previewContinuity
            )
            .frame(minWidth: Self.paneMinWidth, idealWidth: width / 2, maxWidth: .infinity)
          }
        }
      }
    }
  }
}

private struct FocusedEditorView: View {
  var body: some View {
    EditorView()
      .overlay {
        FocusModeDimmingOverlay()
          .allowsHitTesting(false)
      }
      .accessibilityIdentifier("pensieve.focus.editor")
  }
}

private struct FocusModeDimmingOverlay: View {
  var body: some View {
    VStack(spacing: 0) {
      LinearGradient(
        colors: [Color.black.opacity(0.10), Color.black.opacity(0)],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 88)

      Spacer(minLength: 0)

      LinearGradient(
        colors: [Color.black.opacity(0), Color.black.opacity(0.08)],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 96)
    }
    .accessibilityIdentifier("pensieve.focus.dimming")
  }
}

/// Detail-pane placeholder shown when no document session is active. Reached
/// from a fresh launch with no restored selection, after File > Close, or
/// after the workspace is cleared. The window stays alive; this view is the
/// thing the operator sees instead of stale editor/preview state.
struct DocumentEmptyStateView: View {
  @EnvironmentObject private var controller: AppController
  @EnvironmentObject private var themeManager: ThemeManager

  var body: some View {
    // This placeholder occupies the document pane, so it dresses from the active
    // skin's surface — the same token the editor pane and the titlebar glass
    // backing already use. `windowBackgroundColor` painted a system-grey pane
    // that ignored the theme (parchment: cream titlebar, grey body) and stayed
    // put on a skin switch.
    let palette = EmptyStatePalette(theme: themeManager.skin)
    GeometryReader { proxy in
      ScrollView(.vertical) {
        VStack(spacing: 26) {
          EmptyStateWordmark(size: 40, palette: palette)

          EmptyStateShortcuts(palette: palette)

          EmptyStateRecents(store: controller.recentDocuments)

          Text(BuildIdentity.current.conciseLabel)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .accessibilityIdentifier("pensieve.emptyState.buildIdentity")

          RecoveredDraftsSection(palette: palette)
        }
        // The hierarchical levels the shared chrome asks for (`.secondary` labels,
        // the `.tertiary` build line) resolve against these, so every glyph on the
        // pane comes from the skin instead of the system label colours — which, on a
        // skin whose surface disagrees with its pinned appearance, land unreadable.
        .foregroundStyle(
          Color(palette.primaryText),
          Color(palette.secondaryText),
          Color(palette.tertiaryText)
        )
        .padding(.horizontal, 32)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
      }
      .scrollIndicators(.automatic)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(palette.background).ignoresSafeArea(.container, edges: .top))
    // The launcher is the only place a crash draft can be reached, so it reads
    // the recovery directory every time it comes back on screen — including
    // after a Close, which is exactly when a draft may have just been retired.
    .onAppear { controller.refreshRecoveredDrafts() }
    .accessibilityIdentifier("pensieve.emptyState")
  }
}

/// The ONE way a crash-recovery draft reaches a window. Nothing adopts a draft
/// automatically any more (W2-D): unsaved work from a crash waits here, in the
/// empty launcher, until the user opens, saves, or discards it.
///
/// Deliberately quiet — it is a footnote under the empty state, and it renders
/// nothing at all when there is no unhandled draft, which is the normal case.
struct RecoveredDraftsPagination: Equatable {
  static let pageSize = 5

  let itemCount: Int
  let pageIndex: Int

  init(itemCount: Int, requestedPageIndex: Int) {
    self.itemCount = max(0, itemCount)
    let lastPageIndex = max(0, Self.pageCount(for: itemCount) - 1)
    self.pageIndex = min(max(0, requestedPageIndex), lastPageIndex)
  }

  var pageCount: Int {
    Self.pageCount(for: itemCount)
  }

  var itemRange: Range<Int> {
    let lowerBound = pageIndex * Self.pageSize
    let upperBound = min(lowerBound + Self.pageSize, itemCount)
    return lowerBound..<upperBound
  }

  var itemRangeLabel: String {
    guard !itemRange.isEmpty else { return "0 of 0" }
    return "\(itemRange.lowerBound + 1)–\(itemRange.upperBound) of \(itemCount)"
  }

  private static func pageCount(for itemCount: Int) -> Int {
    guard itemCount > 0 else { return 0 }
    return (itemCount + pageSize - 1) / pageSize
  }
}

struct RecoveredDraftsSection: View {
  @EnvironmentObject private var controller: AppController
  @State private var requestedPageIndex = 0
  /// The launcher pane's own skin tokens. The section sits INSIDE the themed
  /// empty state, so a system colour here would reinstate exactly the grey card
  /// on a cream/ink pane the empty-state palette exists to prevent.
  let palette: EmptyStatePalette

  var body: some View {
    // Nothing to recover renders NOTHING — not even a header. An always-visible
    // "0 drafts" row would turn the ordinary launcher into a permanent crash
    // reminder.
    if !controller.recoveredDrafts.isEmpty {
      let pagination = RecoveredDraftsPagination(
        itemCount: controller.recoveredDrafts.count,
        requestedPageIndex: requestedPageIndex)
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Recovered Drafts")
            .font(.headline)
            .foregroundStyle(Color(palette.secondaryText))
          Spacer()
          Text(pagination.itemRangeLabel)
            .font(.caption)
            .foregroundStyle(Color(palette.tertiaryText))
            .accessibilityIdentifier("pensieve.recoveredDrafts.range")
        }

        ForEach(Array(controller.recoveredDrafts[pagination.itemRange])) { draft in
          RecoveredDraftRow(draft: draft, palette: palette)
        }

        if pagination.pageCount > 1 {
          HStack(spacing: 8) {
            Button("Previous") {
              requestedPageIndex = max(0, pagination.pageIndex - 1)
            }
            .disabled(pagination.pageIndex == 0)
            .accessibilityIdentifier("pensieve.recoveredDrafts.previousPage")

            Spacer()

            Text("Page \(pagination.pageIndex + 1) of \(pagination.pageCount)")
              .font(.caption)
              .foregroundStyle(Color(palette.secondaryText))
              .accessibilityIdentifier("pensieve.recoveredDrafts.page")

            Spacer()

            Button("Next") {
              requestedPageIndex = min(
                pagination.pageCount - 1, pagination.pageIndex + 1)
            }
            .disabled(pagination.pageIndex == pagination.pageCount - 1)
            .accessibilityIdentifier("pensieve.recoveredDrafts.nextPage")
          }
          .controlSize(.small)
        }
      }
      .padding(16)
      .frame(maxWidth: 460)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(Color(palette.keyCapFill))
      )
      .accessibilityIdentifier("pensieve.recoveredDrafts")
      .onChange(of: controller.recoveredDrafts.count) { _, count in
        requestedPageIndex =
          RecoveredDraftsPagination(
            itemCount: count, requestedPageIndex: requestedPageIndex
          ).pageIndex
      }
    }
  }
}

private struct RecoveredDraftRow: View {
  @EnvironmentObject private var controller: AppController
  let draft: RecoveryDraft
  let palette: EmptyStatePalette

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(draft.displayTitle)
          .font(.callout)
          .foregroundStyle(Color(palette.primaryText))
          .lineLimit(1)
        Text(draft.previewSnippet)
          .font(.caption)
          .foregroundStyle(Color(palette.secondaryText))
          .lineLimit(1)
        Text(draft.updatedAt.formatted(date: .abbreviated, time: .shortened))
          .font(.caption2)
          .foregroundStyle(Color(palette.tertiaryText))
        if let sourceURL = draft.sourceURL {
          Text(sourceURL.path)
            .font(.caption2)
            .foregroundStyle(Color(palette.tertiaryText))
            .lineLimit(1)
            .truncationMode(.middle)
          Text("Emergency copy — the original file has not been overwritten.")
            .font(.caption2)
            .foregroundStyle(Color(palette.tertiaryText))
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      HStack(spacing: 6) {
        Button("Open") { controller.openRecoveredDraft(draft) }
        Button("Save As…") { controller.saveRecoveredDraftAs(draft) }
        Button("Discard") { controller.discardRecoveredDraft(draft) }
      }
      .controlSize(.small)
    }
    .accessibilityIdentifier("pensieve.recoveredDrafts.row")
  }
}

/// One dock/float surface for the active UUID conversation. Context, turns,
/// drafts and attachments belong to that thread, independently of the selected
/// document. The shared transcript model resets only when another thread opens.
private struct AskSurfaceHost: View {
  @Environment(AppState.self) private var appState
  @EnvironmentObject private var controller: AppController
  @EnvironmentObject private var themeManager: ThemeManager
  @ObservedObject var providerSettings: ProviderSettings
  @ObservedObject var askThreads: AskThreadStore
  let threadID: UUID
  let ownerContentSize: CGSize
  @Binding var presentation: AskPresentationState
  @ObservedObject var askPanelController: AskPanelController

  @ObservedObject private var grokAccount = GrokAccount.shared
  @ObservedObject private var codexAccount = CodexAccount.shared
  @StateObject private var conversation = AskConversationModel()

  private var thread: AskThread? { askThreads.existingThread(for: threadID) }
  private var usesAccountProvider: Bool {
    grokAccount.snapshot.askUsesGrok || codexAccount.snapshot.askUsesCodex
  }
  private var provider: AskProvider {
    if !usesAccountProvider,
      !AskReadiness.isReady(.apiKey(providerSettings.apiKey), context: readinessContext),
      let model = ProcessInfo.processInfo.environment["PENSIEVE_ASK_MLX_MODEL"],
      !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PensieveMLXClient.bundledServiceAvailable
    {
      return .onDevice
    }
    return grokAccount.snapshot.askUsesGrok
      ? grokAccount.snapshot.askProvider(apiKey: providerSettings.apiKey)
      : codexAccount.snapshot.askProvider(apiKey: providerSettings.apiKey)
  }
  private var apiConfiguration: AskProviderConfiguration {
    providerSettings.askProviderConfiguration
  }
  private var readinessContext: AskEndpointContext? {
    usesAccountProvider ? nil : AskEndpointContext(configuration: apiConfiguration)
  }

  private var approvalHeight: CGFloat {
    guard let request = thread?.pendingApproval else { return 0 }
    let payload = AskEditApprovalDiff.parse(summary: request.summary)
    return AskEditApprovalDiff.recommendedHeight(for: payload)
  }

  var body: some View {
    AskSurface(
      presentation: $presentation,
      dockOwnerSize: ownerContentSize,
      approvalHeight: approvalHeight
    ) { compact in
      newThreadMenu(compact: compact)
      historyMenu
      AskProviderHeader(
        grokAccount: grokAccount, codexAccount: codexAccount,
        apiKey: providerSettings.apiKey, apiKeyProvider: providerSettings.providerShape,
        readinessContext: readinessContext,
        activeProvider: provider,
        model: apiConfiguration.model,
        endpoint: apiConfiguration.endpoint,
        isStreaming: thread?.isBusy ?? false,
        compact: compact)
    } transcript: {
      if let thread {
        AskThreadObservation(thread: thread) { observed in
          VStack(spacing: 4) {
            contextChips(observed.context)
            composer(observed).transcript
          }
        }
      }
    } approval: {
      if let thread {
        AskThreadObservation(thread: thread) { observed in
          if let request = observed.pendingApproval {
            AskEditApprovalView(
              request: request,
              tokens: themeManager.skin.tokens,
              onDecline: { observed.resolveApproval(request, approved: false) },
              onApprove: { observed.resolveApproval(request, approved: true) })
          }
        }
      }
    } composer: {
      if let thread {
        AskThreadObservation(thread: thread) { observed in
          composer(observed).composer
        }
      }
    }
    .task {
      await grokAccount.refreshIfStale()
      await codexAccount.refreshIfStale()
      await grokAccount.adoptGrokForAskIfSignedIn()
      await codexAccount.adoptCodexForAskIfSignedIn()
    }
    .onChange(of: threadID) { _, _ in
      conversation.replaceThread()
      if let thread { conversation.observe(turns: thread.turns) }
    }
    .onChange(of: thread?.pendingApproval != nil) { _, hasApproval in
      if hasApproval && !presentation.isExpanded {
        presentation.isExpanded = true
      }
    }
  }

  private func composer(_ thread: AskThread) -> AskComposerView {
    AskComposerView(
      thread: thread, conversation: conversation, provider: provider,
      readinessContext: readinessContext,
      providerError: grokAccount.lastError ?? codexAccount.lastError,
      historyError: askThreads.historyError,
      onSaveAsNote: saveAsNote,
      onSubmit: { [weak controller] prompt in
        guard let controller, askPanelController.activeThreadID == thread.id else { return false }
        guard
          let documents = AskContextSelection.documents(for: thread.context, controller: controller)
        else {
          return thread.rejectSubmission(
            "The workspace for this thread is closed. Open it again or start a new thread.")
        }
        let seed = AskContextSelection.initialDocument(for: thread.context, controller: controller)
        return await thread.prepareAndSend(
          text: prompt, documents: documents, database: .shared,
          provider: provider, configuration: usesAccountProvider ? nil : apiConfiguration,
          initialDocument: seed,
          openDocument: { [weak controller] ref, isActive in
            guard let controller else { throw AskAgentError.failure(msg: "The window was closed.") }
            return try await AskContextSelection.openDocument(
              ref, context: thread.context, controller: controller, isActive: isActive)
          })
      })
  }

  @discardableResult
  private func saveAsNote(messages: [AskSelectedMessage], title: String?) -> Bool {
    let markdown = AskMessageCopy.noteMarkdown(title: title, messages: messages)
    let panel = NSSavePanel()
    panel.allowedContentTypes = [
      UTType(filenameExtension: "md"),
      UTType(filenameExtension: "markdown"),
      .plainText,
    ].compactMap { $0 }
    panel.canCreateDirectories = true
    panel.directoryURL =
      appState.documentURL?.deletingLastPathComponent()
      ?? appState.workspaceRoots.first?.url
    panel.nameFieldStringValue = AskMessageCopy.suggestedNoteFilename(title: title)
    panel.prompt = "Save Note"
    guard panel.runModal() == .OK, let url = panel.url else { return false }
    if destinationBelongsToDirtySession(url) {
      appState.lastError =
        "Could not save Ask note: \(url.lastPathComponent) has unsaved edits in an open document."
      return false
    }
    do {
      try markdown.write(to: url, atomically: true, encoding: .utf8)
      controller.openFile(url: url)
      return true
    } catch {
      appState.lastError = "Could not save Ask note: \(error.localizedDescription)"
      return false
    }
  }

  /// Note export writes bytes directly. A dirty session that already owns the
  /// destination would keep its buffer and, with autosave, overwrite the note
  /// after this function reported success. Compare with the same identity
  /// stores `saveAs` uses: the current session URL and every open document.
  private func destinationBelongsToDirtySession(_ url: URL) -> Bool {
    let destination = BookmarkStore.identityPath(url)
    if appState.documentSession.isDirty,
      let current = appState.documentURL,
      BookmarkStore.identityPath(current) == destination
    {
      return true
    }
    return DocumentWindowRegistry.shared.openDocuments.contains { descriptor in
      guard descriptor.isDirty, let fileURL = descriptor.fileURL else { return false }
      return BookmarkStore.identityPath(fileURL) == destination
    }
  }

  private func newThreadMenu(compact: Bool) -> some View {
    Menu {
      Button("With everything open") {
        askPanelController.newThread(context: AskContextSelection.current(in: appState))
      }
      Button("Without context") { askPanelController.newThread(context: .empty) }
      if appState.documentHasEditableBuffer {
        Button("With current file") {
          askPanelController.newThread(context: AskContextSelection.document(in: appState))
        }
      }
      if !appState.openFiles.isEmpty {
        Button("With open files") {
          askPanelController.newThread(context: AskContext(roots: [], files: appState.openFiles))
        }
      }
      if !appState.workspaceRoots.isEmpty {
        Button("With workspace") {
          askPanelController.newThread(
            context: AskContext(roots: Set(appState.workspaceRoots.map(\.url)), files: []))
        }
      }
    } label: {
      if compact { Image(systemName: "plus.bubble") } else { Text("New thread") }
    } primaryAction: {
      askPanelController.newThread(context: AskContextSelection.current(in: appState))
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .accessibilityLabel("New thread")
    .accessibilityIdentifier("pensieve.ask.newThread")
    .help("Start a new conversation with the current selection. Context stays with that thread.")
  }

  private var historyMenu: some View {
    let records = Array(askThreads.historyRecords.prefix(50))
    let now = Date()
    return Menu {
      if records.isEmpty {
        Text("No previous threads")
      } else {
        ForEach(records) { record in
          Button {
            askPanelController.activateThread(record.id)
          } label: {
            if record.id == threadID {
              Label(
                AskHistoryPresentation.menuLabel(for: record, relativeTo: now),
                systemImage: "checkmark")
            } else {
              Text(AskHistoryPresentation.menuLabel(for: record, relativeTo: now))
            }
          }
        }
        Divider()
        if records.contains(where: { $0.id == threadID }) {
          Button("Delete current thread", systemImage: "trash", role: .destructive) {
            askPanelController.deleteThread(
              threadID, fallbackContext: AskContextSelection.current(in: appState))
          }
        }
        Menu("Delete thread…", systemImage: "trash") {
          ForEach(records) { record in
            Button(role: .destructive) {
              askPanelController.deleteThread(
                record.id, fallbackContext: AskContextSelection.current(in: appState))
            } label: {
              Text(AskHistoryPresentation.menuLabel(for: record, relativeTo: now))
            }
          }
        }
      }
    } label: {
      Image(systemName: "clock.arrow.circlepath")
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .help("Browse or delete previous Ask threads")
    .accessibilityLabel("Previous threads")
    .accessibilityIdentifier("pensieve.ask.history")
  }

  private func contextChips(_ context: AskContext) -> some View {
    let outsideFile = AskContextMembership.activeFileOutsideContext(
      context: context,
      hasEditableBuffer: appState.documentHasEditableBuffer,
      activeDocument: appState.documentSession.document,
      activeDraftID: appState.documentSession.askThreadID,
      activeTitle: appState.documentTitle)
    let warningColor = Color(nsColor: themeManager.skin.tokens.warning.nsColor)

    return ScrollView(.horizontal) {
      HStack(spacing: 6) {
        if context.roots.isEmpty && context.files.isEmpty && context.draftID == nil {
          contextChip(
            "Chat", symbol: "bubble.left", detail: "No files are in this thread's context")
        }
        if context.draftID != nil {
          contextChip("Untitled", symbol: "doc.text", detail: "The original unsaved buffer")
        }
        ForEach(context.roots.sorted(by: { $0.path < $1.path }), id: \.self) { root in
          contextChip(root.lastPathComponent, symbol: "folder", detail: root.path)
        }
        ForEach(context.files) { file in
          contextChip(file.url.lastPathComponent, symbol: "doc.text", detail: file.url.path)
        }
        if let outsideFile {
          HStack(spacing: 6) {
            Label("\(outsideFile) not in context", systemImage: "exclamationmark.circle")
              .foregroundStyle(warningColor)
            Button("New thread with current file") {
              askPanelController.newThread(context: AskContextSelection.document(in: appState))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(nsColor: themeManager.skin.tokens.legibleAccent))
            .accessibilityIdentifier("pensieve.ask.newThreadCurrentFile")
          }
          .font(.system(size: 10.5, weight: .medium))
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(warningColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
          .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
              .strokeBorder(warningColor.opacity(0.4), lineWidth: 1)
          }
          .help(
            "The open editor file (\(outsideFile)) is outside this thread's immutable context."
          )
          .accessibilityIdentifier("pensieve.ask.contextDrift")
        }
      }
      .padding(.horizontal, 12)
    }
    .scrollIndicators(.hidden)
    .frame(height: 26)
    .accessibilityIdentifier("pensieve.ask.context")
  }

  private func contextChip(_ title: String, symbol: String, detail: String) -> some View {
    Label(title, systemImage: symbol)
      .font(.system(size: 10.5))
      .padding(.horizontal, 6).padding(.vertical, 3)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
      .help(detail)
      .accessibilityLabel(detail)
  }
}
