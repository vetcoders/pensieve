import AppKit
import SwiftUI
import WebKit

// MARK: - SwiftUI surface

/// SwiftUI entry point for the preview pane.
///
/// The full pipeline is wired in `PreviewPipeline`:
///
///     PreviewRenderRequest -> PreviewPipeline (schedule)
///                          -> PreviewDocument (compose)
///                          -> PreviewWebView (sink)
///
/// `PreviewView` only translates `AppState` into render requests; the
/// scheduling and document construction live in `PreviewPipeline`. The
/// `ThemeManager` is owned by `PensieveApp` and injected as an
/// `EnvironmentObject` so the toolbar theme picker, the preview pane, and
/// any future side surfaces all see the same selection.
struct PreviewView: View {
  @Environment(AppState.self) private var appState
  @EnvironmentObject private var themeManager: ThemeManager
  @EnvironmentObject private var controller: AppController
  private let scrollSyncCoordinator: ScrollSyncCoordinator?
  private let continuityStore: PreviewContinuityStore?

  init(
    scrollSyncCoordinator: ScrollSyncCoordinator? = nil,
    continuityStore: PreviewContinuityStore? = nil
  ) {
    self.scrollSyncCoordinator = scrollSyncCoordinator
    self.continuityStore = continuityStore
  }

  var body: some View {
    PreviewRepresentable(
      markdown: appState.activeDocumentText,
      fontSize: appState.fontSize,
      theme: themeManager.current,
      skin: themeManager.skin,
      themeManager: themeManager,
      documentURL: appState.activeDocumentURL,
      documentID: appState.documentSession.askThreadID,
      autoReload: appState.previewAutoReload,
      refreshToken: appState.previewRefreshToken,
      scrollSyncCoordinator: scrollSyncCoordinator,
      continuityStore: continuityStore,
      onTaskToggle: { [weak controller] click in
        controller?.togglePreviewTask(click)
      }
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // Backdrop behind the transparent WebView, bounded below the unified
    // titlebar safe area so the split divider never crosses the toolbar and
    // WKWebView never paints an asymmetric right-half titlebar band.
    .background(Color(WindowChromeRecipe.titlebarGlassBackingColor(for: themeManager.skin)))
  }
}

// MARK: - NSViewRepresentable bridge

struct PreviewRepresentable: NSViewRepresentable {
  let markdown: String
  let fontSize: CGFloat
  let theme: ThemeManager.Theme
  let skin: PensieveTheme
  let themeManager: ThemeManager
  let documentURL: URL?
  var documentID: UUID? = nil
  let autoReload: Bool
  let refreshToken: Int
  let scrollSyncCoordinator: ScrollSyncCoordinator?
  var continuityStore: PreviewContinuityStore? = nil
  var onTaskToggle: ((TaskListToggle.Click) -> Void)? = nil

  /// Base URL for relative resource resolution inside the preview WebView.
  /// File-first markdown: relative images/links belong to the note's folder.
  /// Falls back to the preview resource bundle so a fresh app (no document
  /// loaded) is still well-defined without invoking SwiftPM's crash-prone
  /// `Bundle.module` accessor in packaged apps.
  nonisolated static func resolveBaseURL(for documentURL: URL?) -> URL? {
    if let documentURL {
      return documentURL.deletingLastPathComponent()
    }
    return PreviewResourceLocator.fallbackBaseURL()
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(themeManager: themeManager, scrollSyncCoordinator: scrollSyncCoordinator)
  }

  func makeNSView(context: Context) -> PreviewWebView {
    let view = PreviewWebView(frame: .zero, continuityStore: continuityStore)
    view.applyThemeChrome(for: skin)
    view.onTaskToggle = onTaskToggle
    context.coordinator.attach(view: view)
    context.coordinator.submit(request: currentRequest, autoReload: autoReload, initial: true)
    return view
  }

  func updateNSView(_ nsView: PreviewWebView, context: Context) {
    // Chrome is asserted on EVERY pass, outside the render pipeline. Going through
    // `load(document:)` alone is not enough: the pipeline drops a request equal to
    // the last applied one, so unchanged content means no document — and in
    // preview-only mode no `MarkdownEditorSurface` exists to assert the host
    // window's chrome instead. Compare-and-set inside, so an unchanged skin writes
    // nothing. Mirrors `EditorRepresentable.updateNSView`.
    nsView.applyThemeChrome(for: skin)
    nsView.onTaskToggle = onTaskToggle
    context.coordinator.update(scrollSyncCoordinator: scrollSyncCoordinator)
    context.coordinator.submit(request: currentRequest, autoReload: autoReload, initial: false)
  }

  static func dismantleNSView(_ nsView: PreviewWebView, coordinator: Coordinator) {
    coordinator.detach()
    nsView.invalidate()
  }

  private var currentRequest: PreviewRenderRequest {
    PreviewRenderRequest(
      markdown: markdown,
      fontSize: fontSize,
      theme: theme,
      skin: skin,
      documentURL: documentURL,
      refreshToken: refreshToken,
      documentID: documentID
    )
  }

  // MARK: - Coordinator

  /// Thin NSViewRepresentable lifecycle adapter. The actual scheduling,
  /// rendering, and document composition live in `PreviewPipeline`. When
  /// auto-reload is off, the coordinator gates new requests so live editor
  /// text mutations no longer reach the pipeline; theme switches, font-size
  /// changes, document switches, and explicit refresh-token bumps always
  /// pass through.
  @MainActor
  final class Coordinator {
    let pipeline: PreviewPipeline
    private weak var previewView: PreviewWebView?
    private var scrollSyncCoordinator: ScrollSyncCoordinator?
    private var lastAccepted: PreviewRenderRequest?

    init(
      themeManager: ThemeManager,
      scrollSyncCoordinator: ScrollSyncCoordinator? = nil
    ) {
      self.pipeline = PreviewPipeline(themeManager: themeManager)
      self.scrollSyncCoordinator = scrollSyncCoordinator
    }

    func attach(view: PreviewWebView) {
      previewView = view
      if let seededRequest = view.adoptedAppliedRequest,
        let seededDocument = view.adoptedLastDocument
      {
        pipeline.seedAppliedState(request: seededRequest, document: seededDocument)
        lastAccepted = view.adoptedAcceptedRequest ?? seededRequest
      } else if let acceptedRequest = view.adoptedAcceptedRequest {
        lastAccepted = acceptedRequest
      }
      view.appliedRequestProvider = { [weak self] in self?.pipeline.lastApplied }
      view.acceptedRequestProvider = { [weak self] in self?.lastAccepted }
      pipeline.attach(sink: view)
      scrollSyncCoordinator?.attachPreviewTarget(view)
    }

    func detach() {
      if let previewView {
        scrollSyncCoordinator?.detachPreviewTarget(previewView)
      }
      previewView = nil
      pipeline.detach()
    }

    func update(scrollSyncCoordinator nextCoordinator: ScrollSyncCoordinator?) {
      guard !sameCoordinator(as: nextCoordinator) else { return }
      if let previewView {
        scrollSyncCoordinator?.detachPreviewTarget(previewView)
      }
      scrollSyncCoordinator = nextCoordinator
      if let previewView {
        scrollSyncCoordinator?.attachPreviewTarget(previewView)
      }
    }

    func submit(request: PreviewRenderRequest, autoReload: Bool, initial: Bool) {
      if !autoReload, let last = lastAccepted, shouldGateUpdate(from: last, to: request) {
        return
      }
      lastAccepted = request
      pipeline.submit(request, initial: initial && Self.rendersFirstPassSynchronously(request))
    }

    /// Whether a first mount may render SYNCHRONOUSLY.
    ///
    /// `initial: true` exists so the reader never stares at an empty pane while
    /// the 400 ms debounce elapses, and for an ordinary note that is the right
    /// trade: the parse is a few milliseconds. Past `LargeDocument.sizeBudget` it
    /// inverts — a full cmark parse plus HTML emission of a multi-megabyte
    /// document runs on the main thread in the very turn that just applied the
    /// text and mounted the pane, so the "instant" render is paid for by freezing
    /// the window it was supposed to fill. A large document goes through the
    /// debounce instead: the pane appears at once and fills a moment later, which
    /// is the whole point of staging the open.
    ///
    /// Applied HERE rather than at the mount site so every route into the
    /// pipeline is gated by it, and so the decision is reachable from a pin
    /// without synthesising an `NSViewRepresentable.Context`.
    static func rendersFirstPassSynchronously(_ request: PreviewRenderRequest) -> Bool {
      // `utf8.count` rather than `count`: O(1) for a native Swift string, where
      // counting Characters would walk the whole document just to decide whether
      // walking the whole document is too expensive.
      !LargeDocument.isLarge(request.markdown.utf8.count)
    }

    /// True when the only difference between `previous` and `next` is the
    /// markdown payload or font size — the parts that live-stream as the
    /// operator types or scrubs the slider. Theme, skin, documentURL,
    /// documentID and refreshToken are operator-triggered control changes;
    /// those always pass through even when auto-reload is off. documentID is
    /// what lets a switch between two untitled documents through: both have a
    /// nil URL, and without it the pane kept showing the previous one.
    private func shouldGateUpdate(
      from previous: PreviewRenderRequest, to next: PreviewRenderRequest
    ) -> Bool {
      previous.theme == next.theme
        && previous.skin == next.skin
        && previous.documentURL == next.documentURL
        && previous.documentID == next.documentID
        && previous.refreshToken == next.refreshToken
    }

    private func sameCoordinator(as other: ScrollSyncCoordinator?) -> Bool {
      guard let scrollSyncCoordinator else {
        return other == nil
      }
      guard let other else {
        return false
      }
      return scrollSyncCoordinator === other
    }
  }
}
