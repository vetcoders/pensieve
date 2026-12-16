import AppKit
import WebKit

/// WKUserContentController retains its handlers; holding the view weakly here
/// keeps the web view from pinning its own owner.
private final class PreviewTaskMessageRelay: NSObject, WKScriptMessageHandler {
  weak var view: PreviewWebView?

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.frameInfo.isMainFrame else { return }
    view?.handleTaskMessage(message.body)
  }
}

/// Passive scroll-state relay (preview -> continuity store only). Never feeds
/// back into `ScrollSyncCoordinator` or the source editor; exists solely to
/// preserve the reader's preview position across reloads and mode round-trips.
private final class PreviewScrollMessageRelay: NSObject, WKScriptMessageHandler {
  weak var view: PreviewWebView?

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.frameInfo.isMainFrame else { return }
    view?.handleScrollStateMessage(message.body)
  }
}

/// Logical document identity for saved preview scroll state.
/// Deliberately excludes `refreshToken` so mode switches and manual refreshes
/// restore the same document's scroll position, while opening another document
/// resets scroll cleanly to top.
struct PreviewScrollDocumentKey: Equatable, Sendable {
  let documentID: UUID?
  let sourceURL: URL?

  init(documentID: UUID?, sourceURL: URL?) {
    self.documentID = documentID
    self.sourceURL = sourceURL
  }

  init(document: PreviewDocument) {
    self.documentID = document.documentID
    self.sourceURL = document.sourceURL
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    if lhs.documentID != nil || rhs.documentID != nil {
      return lhs.documentID == rhs.documentID
    }
    return lhs.sourceURL == rhs.sourceURL
  }
}

/// Snapshot of the preview's vertical viewport scroll plus per-table horizontal
/// scroll offsets (`.vc-table-scroll` keyed by `data-vc-block`, with index
/// fallback when block indices shift).
struct PreviewScrollState: Equatable, Sendable {
  var scrollX: Double
  var scrollY: Double
  var tableScrollLeftByBlock: [String: Double]
  var tableScrollLeftByIndex: [Double]

  static let zero = PreviewScrollState(
    scrollX: 0,
    scrollY: 0,
    tableScrollLeftByBlock: [:],
    tableScrollLeftByIndex: []
  )

  var hasNonZeroScroll: Bool {
    scrollX > 0
      || scrollY > 0
      || tableScrollLeftByBlock.values.contains(where: { $0 > 0 })
      || tableScrollLeftByIndex.contains(where: { $0 > 0 })
  }
}

/// Reusable live `WKWebView` session owned by `PreviewContinuityStore` so
/// toggling `.split` ↔ `.preview` transfers the already-loaded `WKWebView`
/// directly into the new pane without destroying WebContent, flashing blank,
/// re-parsing markdown, or losing reading position.
@MainActor
final class PreviewWebSession {
  let webView: WKWebView
  fileprivate let taskMessageRelay: PreviewTaskMessageRelay
  fileprivate let scrollMessageRelay: PreviewScrollMessageRelay
  weak var owner: PreviewWebView?
  fileprivate var loadedIdentity: PreviewLoadIdentity?
  var lastDocument: PreviewDocument?
  var lastAppliedRequest: PreviewRenderRequest?
  var lastAcceptedRequest: PreviewRenderRequest?
  var appliedStyleHTML: String?
  var hasInjectedKaTeX = false
  var activeNavigation: WKNavigation?
  var navigationDocument: PreviewDocument?
  var automaticRecoveryCount = 0
  var isRecoveryPaused = false
  var hasDeferredLoadWhileUnselected = false
  var updateInFlight = false
  var updateGeneration: UInt64 = 0
  var needsRecoveryOnAdopt = false
  private(set) var isInvalidated = false

  init() {
    let taskMessages = PreviewTaskMessageRelay()
    let scrollMessages = PreviewScrollMessageRelay()
    self.taskMessageRelay = taskMessages
    self.scrollMessageRelay = scrollMessages
    self.webView = PreviewWebView.makeConfiguredWebView(
      taskMessages: taskMessages,
      scrollMessages: scrollMessages)
  }

  func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    owner = nil
    taskMessageRelay.view = nil
    scrollMessageRelay.view = nil
    webView.navigationDelegate = nil
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: PreviewWebView.taskMessageName)
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: PreviewWebView.scrollStateMessageName)
    webView.stopLoading()
    webView.removeFromSuperview()
  }
}

/// Per-window continuity host owned by `EditorPreviewSplit` (outside SwiftUI
/// `@Observable` tracking so updates during layout never trigger re-renders).
///
/// Holds two complementary layers of continuity:
///   1. A reusable `PreviewWebSession` kept alive across `.split` ↔ `.preview`
///      transitions (zero reload, zero blank flash, pixel-exact scroll).
///   2. A `PreviewScrollState` safety net keyed by `PreviewScrollDocumentKey`
///      that restores vertical + horizontal table scroll after full reloads or
///      round-trips through `.source` / `.focus`, and resets immediately when
///      switching to a different document.
@MainActor
final class PreviewContinuityStore {
  private(set) var scrollDocumentKey: PreviewScrollDocumentKey?
  private(set) var savedScrollState: PreviewScrollState?
  private(set) var liveSession: PreviewWebSession?
  private(set) var keepsLiveSession = false

  isolated deinit {
    liveSession?.invalidate()
  }

  func syncActiveDocument(_ key: PreviewScrollDocumentKey) {
    if scrollDocumentKey != key {
      scrollDocumentKey = key
      savedScrollState = nil
    }
  }

  func resetScrollState() {
    scrollDocumentKey = nil
    savedScrollState = nil
  }

  func recordScrollState(_ state: PreviewScrollState, for key: PreviewScrollDocumentKey) {
    if let activeKey = scrollDocumentKey, activeKey != key {
      return
    }
    scrollDocumentKey = key
    savedScrollState = state
  }

  func savedScrollState(for key: PreviewScrollDocumentKey) -> PreviewScrollState? {
    guard scrollDocumentKey == key, let state = savedScrollState, state.hasNonZeroScroll else {
      return nil
    }
    return state
  }

  func setKeepsLiveSession(_ keep: Bool) {
    keepsLiveSession = keep
    if !keep, let session = liveSession, session.owner == nil {
      invalidateLiveSession()
    }
  }

  func configureForLayout(keepsLiveSession keep: Bool, resetScroll: Bool = false) {
    setKeepsLiveSession(keep)
    if resetScroll {
      resetScrollState()
    }
  }

  func acquireSession(createsWebContent: Bool) -> PreviewWebSession? {
    guard createsWebContent else { return nil }
    if let existing = liveSession, !existing.isInvalidated {
      return existing
    }
    let session = PreviewWebSession()
    liveSession = session
    return session
  }

  func invalidateLiveSession() {
    liveSession?.invalidate()
    liveSession = nil
  }
}

/// AppKit-side preview sink.
///
/// Owns a WKWebView and the viewport / external-link bridge surface. This is
/// the terminal stage of the preview pipeline:
///
///     markdown -> render scheduling -> HTML document -> WKWebView load
///                                                       ^^^^^^^^^^^^^
///                                                       this type
///
/// What this type does today:
///   • Loads a `PreviewDocument` into the underlying WKWebView.
///   • Routes activated `http(s)` / `mailto` links to `NSWorkspace` instead of
///     navigating the WebView itself.
final class PreviewWebView: NSView {
  private var webView: WKWebView?
  private weak var continuityStore: PreviewContinuityStore?
  private var adoptedSession: PreviewWebSession?
  private let recoveryNotice = NSStackView()
  private var loadGeneration: UInt64 = 0
  private var updateInFlight = false
  private var activeNavigation: WKNavigation?
  private var navigationDocument: PreviewDocument?
  private var automaticRecoveryCount = 0
  private var isInvalidated = false
  private(set) var isRecoveryPaused = false
  private var loadedIdentity: PreviewLoadIdentity?
  // Newest document handed to `load(document:)` — the recovery source when the
  // WebContent process dies or an in-place update fails under the same identity.
  private var lastDocument: PreviewDocument?
  private let titlebarGlassController = PreviewTitlebarGlassController()
  /// Stylesheet the loaded page is known to carry, so a same-identity edit can
  /// skip re-shipping an unchanged (and font-payload-heavy) style block.
  private var appliedStyleHTML: String?
  /// Tracks whether the currently loaded page already carries the bundled KaTeX
  /// CSS + JS runtime (~640 KB) so subsequent edits only re-invoke math rendering.
  private var hasInjectedKaTeX = false
  /// Request already rendered into an adopted live session when mounting after
  /// a `.split` ↔ `.preview` toggle.
  private(set) var adoptedAppliedRequest: PreviewRenderRequest?
  /// Most recently accepted request handed off across `.split` ↔ `.preview` so
  /// the Auto Reload gate retains its baseline even when an in-flight render
  /// has not yet settled into the DOM.
  private(set) var adoptedAcceptedRequest: PreviewRenderRequest?
  var adoptedLastDocument: PreviewDocument? { adoptedSession != nil ? lastDocument : nil }
  var appliedRequestProvider: (() -> PreviewRenderRequest?)?
  var acceptedRequestProvider: (() -> PreviewRenderRequest?)?
  /// Last skin `applyThemeChrome` was asked for, so a re-parent can re-assert the
  /// chrome without waiting for a document the render dedupe may never send.
  private var assertedSkin: PensieveTheme?
  private weak var observedTabHostWindow: NSWindow?
  private weak var observedTabGroup: NSWindowTabGroup?
  private var windowTabGroupObservation: NSKeyValueObservation?
  private var tabGroupSelectedWindowObservation: NSKeyValueObservation?
  private var tabGroupWindowsObservation: NSKeyValueObservation?
  private var webViewConstraints: [NSLayoutConstraint] = []
  private var hasDeferredLoadWhileUnselected = false
  private var isWebViewDetachedForBackgroundTab = false
  /// Test seam: overrides `isUnselectedTabWindow` so unit tests can exercise
  /// unselected-tab detaching and deferred loading without calling native
  /// `NSWindow.addTabbedWindow` (which touches WindowServer).
  var unselectedTabWindowOverride: Bool?

  private static let tabVisibilityNotifications: [Notification.Name] = [
    NSWindow.didBecomeKeyNotification,
    NSWindow.didResignKeyNotification,
    NSWindow.didBecomeMainNotification,
    NSWindow.didResignMainNotification,
    NSWindow.didChangeOcclusionStateNotification,
  ]

  // Test seam: observes full-page (re)loads without a live WKWebView process.
  var fullPageLoadObserver: ((PreviewDocument) -> Void)?
  // Test seam: observes the in-place update script without a live WebContent process.
  var inPlaceUpdateObserver: ((String) -> Void)?
  var updateScriptEvaluator: ((String, @escaping (Any?, Error?) -> Void) -> Void)?
  // Test seam: observes saved scroll restoration scripts after full-page loads.
  var scrollRestoreScriptEvaluator: ((String) -> Void)?
  /// A task checkbox was clicked: its `data-vc-task` number, the state the
  /// page showed before the click, and the name it was drawn with. The preview
  /// only reports; the owner of the document buffer decides whether the source
  /// changes.
  var onTaskToggle: ((TaskListToggle.Click) -> Void)?

  static let taskMessageName = "vcTask"
  static let scrollStateMessageName = "vcScrollState"
  /// Root-element attribute naming the buffer a page was rendered from.
  static let documentAttributeName = "data-vc-document"
  /// Delegated at the document, so it keeps working after an in-place update
  /// replaces the rendered body. The checkbox flips at once; the source edit
  /// follows and the next render confirms it.
  static let taskClickScript = """
    document.addEventListener('click', function (event) {
      var box = event.target;
      if (!box || !box.matches || !box.matches('input.task-list-item-checkbox[data-vc-task]')) return;
      var inProgress = box.getAttribute('data-vc-task-state') === 'in-progress';
      var was = inProgress ? 'inProgress' : (box.checked ? 'open' : 'done');
      if (inProgress) {
        box.removeAttribute('data-vc-task-state');
        box.removeAttribute('aria-checked');
      }
      window.webkit.messageHandlers.vcTask.postMessage({
        index: parseInt(box.getAttribute('data-vc-task'), 10), was: was,
        label: box.getAttribute('aria-label') || '',
        document: document.documentElement.getAttribute('\(documentAttributeName)') || ''
      });
    }, false);
    """

  /// Passive scroll-state observer that debounces viewport and `.vc-table-scroll`
  /// scroll positions into `PreviewContinuityStore`. Strictly passive: never
  /// drives editor scroll or touches `ScrollSyncCoordinator`.
  static let scrollObserverScript = """
    (function() {
      if (window.__vcScrollObserverInstalled) return;
      window.__vcScrollObserverInstalled = true;
      let timer = null;
      function collectAndPost() {
        timer = null;
        if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.\(scrollStateMessageName)) {
          return;
        }
        const byBlock = {};
        const byIndex = [];
        const article = document.querySelector('article.markdown-body');
        if (article) {
          const containers = article.querySelectorAll('.vc-table-scroll');
          for (let i = 0; i < containers.length; i += 1) {
            const el = containers[i];
            const left = el.scrollLeft || 0;
            byIndex.push(left);
            if (left > 0) {
              const blockKey = el.getAttribute('data-vc-block');
              if (blockKey !== null && blockKey !== '') {
                byBlock[blockKey] = left;
              }
            }
          }
        }
        window.webkit.messageHandlers.\(scrollStateMessageName).postMessage({
          x: window.scrollX || 0,
          y: window.scrollY || 0,
          byBlock: byBlock,
          byIndex: byIndex,
          document: document.documentElement.getAttribute('\(documentAttributeName)') || ''
        });
      }
      function schedule() {
        if (timer !== null) {
          clearTimeout(timer);
        }
        timer = setTimeout(collectAndPost, 80);
      }
      window.addEventListener('scroll', schedule, { passive: true });
      document.addEventListener('scroll', function(event) {
        const target = event.target;
        if (target && target.classList && target.classList.contains('vc-table-scroll')) {
          schedule();
        }
      }, { passive: true, capture: true });
    })();
    """

  fileprivate static func makeConfiguredWebView(
    taskMessages: PreviewTaskMessageRelay,
    scrollMessages: PreviewScrollMessageRelay
  ) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.userContentController.add(taskMessages, name: Self.taskMessageName)
    configuration.userContentController.add(scrollMessages, name: Self.scrollStateMessageName)
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: Self.taskClickScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: Self.scrollObserverScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.setValue(false, forKey: "drawsBackground")
    webView.underPageBackgroundColor = WindowChromeRecipe.titlebarGlassBackingColor(for: .default)
    webView.setAccessibilityIdentifier("pensieve.preview")
    webView.translatesAutoresizingMaskIntoConstraints = false
    return webView
  }

  /// Decodes a page message. The page is rendered from arbitrary markdown, so
  /// nothing here is trusted beyond "task N, named L, was shown as S".
  func handleTaskMessage(_ body: Any) {
    guard !isInvalidated, let payload = body as? [String: Any],
      let index = payload["index"] as? Int, index >= 0,
      let state = (payload["was"] as? String).flatMap(TaskListToggle.State.init(rawValue:)),
      let label = payload["label"] as? String
    else { return }
    let document = (payload["document"] as? String).flatMap(UUID.init(uuidString:))
    onTaskToggle?(
      TaskListToggle.Click(index: index, shown: state, label: label, document: document))
  }

  /// Decodes a passive scroll-state snapshot from the page and persists it on
  /// `continuityStore` for the currently active document only.
  func handleScrollStateMessage(_ body: Any) {
    guard !isInvalidated, let continuityStore, let payload = body as? [String: Any] else { return }
    let messageDocumentID = (payload["document"] as? String).flatMap(UUID.init(uuidString:))
    if let activeDocID = lastDocument?.documentID,
      let messageDocumentID,
      activeDocID != messageDocumentID
    {
      return
    }
    let scrollX = (payload["x"] as? NSNumber)?.doubleValue ?? 0
    let scrollY = (payload["y"] as? NSNumber)?.doubleValue ?? 0
    var byBlock: [String: Double] = [:]
    if let rawByBlock = payload["byBlock"] as? [String: Any] {
      for (key, value) in rawByBlock {
        if let number = (value as? NSNumber)?.doubleValue, number.isFinite, number > 0 {
          byBlock[key] = number
        }
      }
    }
    var byIndex: [Double] = []
    if let rawByIndex = payload["byIndex"] as? [Any] {
      byIndex.reserveCapacity(rawByIndex.count)
      for value in rawByIndex {
        let number = (value as? NSNumber)?.doubleValue ?? 0
        byIndex.append(number.isFinite ? max(0, number) : 0)
      }
    }
    let key = PreviewScrollDocumentKey(
      documentID: messageDocumentID ?? lastDocument?.documentID,
      sourceURL: lastDocument?.sourceURL)
    let state = PreviewScrollState(
      scrollX: scrollX.isFinite ? max(0, scrollX) : 0,
      scrollY: scrollY.isFinite ? max(0, scrollY) : 0,
      tableScrollLeftByBlock: byBlock,
      tableScrollLeftByIndex: byIndex)
    continuityStore.recordScrollState(state, for: key)
  }

  override convenience init(frame frameRect: NSRect) {
    self.init(frame: frameRect, createsWebContent: true, continuityStore: nil)
  }

  convenience init(frame frameRect: NSRect, continuityStore: PreviewContinuityStore?) {
    self.init(frame: frameRect, createsWebContent: true, continuityStore: continuityStore)
  }

  /// State-machine tests run without starting a WebKit helper process.
  init(
    frame frameRect: NSRect,
    createsWebContent: Bool,
    continuityStore: PreviewContinuityStore? = nil
  ) {
    self.continuityStore = continuityStore
    let session = continuityStore?.acquireSession(createsWebContent: createsWebContent)
    self.adoptedSession = session
    var standaloneTaskMessages: PreviewTaskMessageRelay?
    var standaloneScrollMessages: PreviewScrollMessageRelay?
    if let session {
      webView = session.webView
    } else if createsWebContent {
      let taskMessages = PreviewTaskMessageRelay()
      let scrollMessages = PreviewScrollMessageRelay()
      standaloneTaskMessages = taskMessages
      standaloneScrollMessages = scrollMessages
      webView = Self.makeConfiguredWebView(
        taskMessages: taskMessages,
        scrollMessages: scrollMessages)
    } else {
      webView = nil
    }
    super.init(frame: frameRect)

    if let session {
      if let previousOwner = session.owner, previousOwner !== self {
        previousOwner.relinquishSessionForHandoff()
      }
      loadedIdentity = session.loadedIdentity
      lastDocument = session.lastDocument
      adoptedAppliedRequest = session.lastAppliedRequest
      adoptedAcceptedRequest = session.lastAcceptedRequest
      appliedStyleHTML = session.appliedStyleHTML
      hasInjectedKaTeX = session.hasInjectedKaTeX
      activeNavigation = session.activeNavigation
      navigationDocument = session.navigationDocument
      automaticRecoveryCount = session.automaticRecoveryCount
      isRecoveryPaused = session.isRecoveryPaused
      hasDeferredLoadWhileUnselected = session.hasDeferredLoadWhileUnselected
      updateInFlight = session.updateInFlight
      loadGeneration = session.updateGeneration
      session.owner = self
      session.taskMessageRelay.view = self
      session.scrollMessageRelay.view = self
      session.webView.navigationDelegate = self
    } else {
      standaloneTaskMessages?.view = self
      standaloneScrollMessages?.view = self
      webView?.navigationDelegate = self
    }

    let message = NSTextField(
      wrappingLabelWithString:
        "Preview paused after repeated failures. Your document is safe in the editor.")
    message.alignment = .center
    let reload = NSButton(title: "Reload Preview", target: self, action: #selector(resumePreview))
    reload.setAccessibilityIdentifier("pensieve.preview.resume")
    recoveryNotice.orientation = .vertical
    recoveryNotice.spacing = 12
    recoveryNotice.addArrangedSubview(message)
    recoveryNotice.addArrangedSubview(reload)
    recoveryNotice.isHidden = !isRecoveryPaused
    addSubview(recoveryNotice)
    recoveryNotice.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      recoveryNotice.centerXAnchor.constraint(equalTo: centerXAnchor),
      recoveryNotice.centerYAnchor.constraint(equalTo: centerYAnchor),
      recoveryNotice.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
      recoveryNotice.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.9),
    ])
    attachWebViewIfNeeded()
    webView?.isHidden = isRecoveryPaused
    // The controller's own `scriptEvaluator` is the single injectable seam for
    // glass-script choreography (see PreviewThemeTests); here it always targets
    // the live WKWebView.
    titlebarGlassController.scriptEvaluator = { [weak self] script in
      guard let self, !isInvalidated, !isRecoveryPaused, !isUnselectedTabWindow else { return }
      webView?.evaluateJavaScript(script, completionHandler: nil)
    }
    if let session, session.needsRecoveryOnAdopt {
      session.needsRecoveryOnAdopt = false
      recoverPreview()
    }
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) not used")
  }

  isolated deinit {
    stopObservingTabVisibility()
    titlebarGlassController.invalidate()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard !isInvalidated else { return }
    observeTabVisibilityIfNeeded(window)
    syncWebViewVisibility()
    titlebarGlassController.attach(to: window)
    // A re-parent hands us a window that knows nothing about the skin, and no
    // new document has to follow (the render dedupe may hold everything back
    // while the content is unchanged). Heal it here from the last asserted skin.
    if let assertedSkin {
      applyThemeChrome(for: assertedSkin)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    guard !isInvalidated, let assertedSkin else { return }
    syncUnderPageBackgroundColor(for: assertedSkin)
  }

  private func syncUnderPageBackgroundColor(for skin: PensieveTheme) {
    guard let webView else { return }
    let rawBacking = WindowChromeRecipe.titlebarGlassBackingColor(for: skin)
    var resolved = rawBacking
    let targetAppearance =
      webView.appearance ?? self.appearance ?? window?.effectiveAppearance ?? effectiveAppearance
    targetAppearance.performAsCurrentDrawingAppearance {
      if let srgb = rawBacking.usingColorSpace(.sRGB) {
        resolved = srgb
      }
    }
    if !WindowChromeRecipe.colorsMatch(webView.underPageBackgroundColor, resolved) {
      webView.underPageBackgroundColor = resolved
    }
  }

  override func layout() {
    super.layout()
    guard !isInvalidated else { return }
    syncWebViewVisibility()
    guard !isUnselectedTabWindow else { return }
    titlebarGlassController.layoutDidChange()
  }

  // The chrome offset and the scrolled dissolve have ONE owner on macOS 26:
  // WebKit's auto-adopted `obscuredContentInsets` pocket — the WebKit face of
  // the same OS mechanism that insets the editor's scroll view
  // (`automaticallyAdjustsContentInsets`). The pocket parks the page start at
  // the glass line AND renders the native scroll-edge ghosts through the band
  // (measured on the polarize L3 rig: pocket band p95 2–12/255 vs editor
  // 3–11/255; zeroing the insets instead painted scrolled text CRISP through
  // the title at 192/255). Never zero or re-assert these insets: fighting the
  // adoption is what forced the CSS offset + masked-veil imitation (cuts
  // 7-10 → 7-12b) that could not reach pixel parity. Before macOS 26 there is
  // no pocket API; `PreviewTitlebarGlassController` plumbs the measured glass
  // height as the CSS fallback offset instead.

  // MARK: - Public

  /// Load a composed `PreviewDocument` into the WebView. The first load, manual
  /// refreshes, and document switches use a full HTML load; same-document edits
  /// update the already-loaded article/style in place so scroll position and the
  /// WKWebView process stay stable while typing.
  func load(document: PreviewDocument) {
    guard !isInvalidated else { return }
    continuityStore?.syncActiveDocument(PreviewScrollDocumentKey(document: document))
    lastDocument = document
    applyThemeChrome(for: document.skin)
    let identity = PreviewLoadIdentity(document: document)
    if isUnselectedTabWindow {
      if loadedIdentity != identity {
        resetRecovery()
      }
      hasDeferredLoadWhileUnselected = true
      return
    }
    hasDeferredLoadWhileUnselected = false
    guard loadedIdentity == identity else {
      resetRecovery()
      loadFullPage(document, identity: identity)
      return
    }
    guard !isRecoveryPaused, !updateInFlight, activeNavigation == nil else { return }
    updateLoadedPage(document)
  }

  /// Pins the WebView (and its container) to the theme's appearance and feeds
  /// the chrome the theme's source surface as the titlebar backing colour.
  ///
  /// Single-mode skins ship NO `@media (prefers-color-scheme:)`, so an explicit
  /// `NSAppearance` is the only thing stopping the flavour bundle (`gfm.css`,
  /// which DOES branch on `prefers-color-scheme`) from painting a dark theme's
  /// code blocks light (or vice versa) when the system appearance disagrees
  /// with the chosen theme. Adaptive themes (`default`/`raw`) pass `nil` and
  /// keep following the system.
  ///
  /// Re-asserted (compare-and-set) on every hosting update pass and on every
  /// re-parent — NOT once per rendered document. Riding `load(document:)` alone
  /// was not enough: `PreviewPipeline.apply` drops a request equal to
  /// `lastApplied`, so while the content is unchanged no document reaches the
  /// sink at all, and in preview-only mode there is no `MarkdownEditorSurface` to
  /// heal the host window instead. A toolbar re-bridge or tab-group reshuffle
  /// that clobbered the appearance therefore stayed clobbered for as long as the
  /// reader did not type — the same bug class `c454889` fixed on the editor path.
  ///
  /// Equal values are skipped at every level (this view, the WebView, the
  /// window), so a steady state issues no sets and there is no recomposite storm.
  func applyThemeChrome(for skin: PensieveTheme) {
    assertedSkin = skin

    // The SHEET's appearance, not the window's. They are the same answer for
    // every skin except a paired one, whose window follows the system while its
    // paper stays white on both sides — letting the WebView follow the system
    // there would hand a white page the dark half of `gfm.css`.
    let appearance = WindowChromeRecipe.readingSurfaceAppearance(for: skin)
    if self.appearance?.name != appearance?.name {
      self.appearance = appearance
    }
    if let webView, webView.appearance?.name != appearance?.name {
      webView.appearance = appearance
    }
    syncUnderPageBackgroundColor(for: skin)

    // Preview-only mode mounts NO source editor, so `MarkdownEditorSurface`
    // never runs and nobody else asserts the HOST WINDOW's chrome — pinning
    // this view's appearance alone leaves the titlebar and sidebar on the
    // previous skin. One shared definition of "wanted chrome"; equal values are
    // skipped inside.
    syncWebViewVisibility()
    if let window = self.window, !isUnselectedTabWindow {
      WindowChromeRecipe.assertWindowChrome(on: window, for: skin)
    }
  }

  /// True when this preview is attached to a window inside a multi-window
  /// `NSWindowTabGroup` and that window is NOT the currently selected tab.
  /// Detaching and hiding the `WKWebView` while unselected tears down WebKit's
  /// `RemoteLayerTreeDisplayLinkClient`, prevents Auto Layout `setFrame:` from
  /// sending `DrawingArea_UpdateGeometry` / `unfreezeAllLayerTrees` wakeups on
  /// background tabs, and allows `WebPage::markLayersVolatile` to succeed
  /// without contending with `WindowServer` render fences.
  var isUnselectedTabWindow: Bool {
    if let unselectedTabWindowOverride { return unselectedTabWindowOverride }
    return WindowChromeRecipe.isUnselectedTabWindow(window)
  }

  private func attachWebViewIfNeeded() {
    guard let webView, webView.superview !== self else { return }
    if recoveryNotice.superview === self {
      addSubview(webView, positioned: .below, relativeTo: recoveryNotice)
    } else {
      addSubview(webView)
    }
    let constraints = [
      webView.leadingAnchor.constraint(equalTo: leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: trailingAnchor),
      webView.topAnchor.constraint(equalTo: topAnchor),
      webView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ]
    NSLayoutConstraint.activate(constraints)
    webViewConstraints = constraints
  }

  private func detachWebViewIfNeeded() {
    if updateInFlight {
      loadGeneration &+= 1
      updateInFlight = false
      hasDeferredLoadWhileUnselected = lastDocument != nil
    }
    guard let webView, webView.superview === self else { return }
    NSLayoutConstraint.deactivate(webViewConstraints)
    webViewConstraints.removeAll()
    if activeNavigation != nil {
      webView.stopLoading()
      activeNavigation = nil
      navigationDocument = nil
      loadedIdentity = nil
      hasDeferredLoadWhileUnselected = lastDocument != nil
    }
    webView.removeFromSuperview()
  }

  func syncWebViewVisibility() {
    if isUnselectedTabWindow {
      isWebViewDetachedForBackgroundTab = true
      detachWebViewIfNeeded()
      if let webView, !webView.isHidden {
        webView.isHidden = true
      }
      return
    }
    let wasDetachedForBackgroundTab = isWebViewDetachedForBackgroundTab
    isWebViewDetachedForBackgroundTab = false
    let wasDetached =
      wasDetachedForBackgroundTab || (webView.map { $0.superview !== self } ?? false)
    attachWebViewIfNeeded()
    let shouldHide = isRecoveryPaused
    let wasHidden = webView?.isHidden ?? wasDetachedForBackgroundTab
    if let webView, webView.isHidden != shouldHide {
      webView.isHidden = shouldHide
    }
    if (wasDetached || wasHidden || hasDeferredLoadWhileUnselected) && !shouldHide {
      if let assertedSkin, let window = self.window {
        WindowChromeRecipe.assertWindowChrome(on: window, for: assertedSkin)
      }
      if hasDeferredLoadWhileUnselected || (wasDetached && loadedIdentity == nil),
        let document = lastDocument
      {
        hasDeferredLoadWhileUnselected = false
        load(document: document)
      }
      titlebarGlassController.layoutDidChange()
    }
  }

  private func observeTabVisibilityIfNeeded(_ nextWindow: NSWindow?) {
    guard observedTabHostWindow !== nextWindow else {
      observeTabGroupIfNeeded(nextWindow?.tabGroup)
      return
    }
    stopObservingTabVisibility()
    observedTabHostWindow = nextWindow
    guard let nextWindow else { return }
    windowTabGroupObservation = nextWindow.observe(\.tabGroup) { @Sendable [weak self] _, _ in
      if Thread.isMainThread {
        MainActor.assumeIsolated { self?.windowTabGroupDidChange() }
      } else {
        Task { @MainActor [weak self] in self?.windowTabGroupDidChange() }
      }
    }
    observeTabGroupIfNeeded(nextWindow.tabGroup)
    for name in Self.tabVisibilityNotifications {
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(windowTabVisibilityDidChange(_:)),
        name: name,
        object: nil
      )
    }
  }

  private func observeTabGroupIfNeeded(_ nextTabGroup: NSWindowTabGroup?) {
    guard observedTabGroup !== nextTabGroup else { return }
    tabGroupSelectedWindowObservation?.invalidate()
    tabGroupSelectedWindowObservation = nil
    tabGroupWindowsObservation?.invalidate()
    tabGroupWindowsObservation = nil
    observedTabGroup = nextTabGroup
    guard let nextTabGroup else { return }
    tabGroupSelectedWindowObservation = nextTabGroup.observe(\.selectedWindow) {
      @Sendable [weak self] _, _ in
      if Thread.isMainThread {
        MainActor.assumeIsolated { self?.tabGroupSelectionDidChange() }
      } else {
        Task { @MainActor [weak self] in self?.tabGroupSelectionDidChange() }
      }
    }
    tabGroupWindowsObservation = nextTabGroup.observe(\.windows) {
      @Sendable [weak self] _, _ in
      if Thread.isMainThread {
        MainActor.assumeIsolated { self?.tabGroupSelectionDidChange() }
      } else {
        Task { @MainActor [weak self] in self?.tabGroupSelectionDidChange() }
      }
    }
  }

  private func stopObservingTabVisibility() {
    windowTabGroupObservation?.invalidate()
    windowTabGroupObservation = nil
    tabGroupSelectedWindowObservation?.invalidate()
    tabGroupSelectedWindowObservation = nil
    tabGroupWindowsObservation?.invalidate()
    tabGroupWindowsObservation = nil
    observedTabGroup = nil
    guard observedTabHostWindow != nil else { return }
    for name in Self.tabVisibilityNotifications {
      NotificationCenter.default.removeObserver(self, name: name, object: nil)
    }
    observedTabHostWindow = nil
  }

  private func windowTabGroupDidChange() {
    guard !isInvalidated else { return }
    observeTabGroupIfNeeded(observedTabHostWindow?.tabGroup)
    tabGroupSelectionDidChange()
  }

  private func tabGroupSelectionDidChange() {
    guard !isInvalidated else { return }
    syncWebViewVisibility()
  }

  @objc private func windowTabVisibilityDidChange(_ notification: Notification) {
    guard !isInvalidated, let hostWindow = self.window else { return }
    if let notifyingWindow = notification.object as? NSWindow,
      notifyingWindow !== hostWindow,
      notifyingWindow.tabGroup !== hostWindow.tabGroup
    {
      return
    }
    observeTabGroupIfNeeded(hostWindow.tabGroup)
    syncWebViewVisibility()
  }

  /// WKWebView leaves a blank page behind when its WebContent process dies
  /// (memory pressure, GPU reset). Without this recovery the preview stays
  /// blank until the next edit happens to fail the in-place update path —
  /// a reader who never types would stare at a white panel forever.
  func handleWebContentProcessTermination() {
    recoverPreview()
  }

  /// Shared budget for process death AND failed script updates. Successful
  /// navigations/typing do not reset it: a toxic page may die just after loading.
  private func recoverPreview() {
    guard !isInvalidated, !isRecoveryPaused, let document = lastDocument else { return }
    if isUnselectedTabWindow {
      loadedIdentity = nil
      hasDeferredLoadWhileUnselected = true
      return
    }
    guard automaticRecoveryCount < 2 else {
      DebugTrace.log("preview recovery paused after repeated failures")
      isRecoveryPaused = true
      loadGeneration &+= 1
      updateInFlight = false
      activeNavigation = nil
      navigationDocument = nil
      webView?.stopLoading()
      webView?.isHidden = true
      recoveryNotice.isHidden = false
      return
    }
    automaticRecoveryCount += 1
    DebugTrace.log("preview automatic recovery \(automaticRecoveryCount)/2")
    loadFullPage(document, identity: PreviewLoadIdentity(document: document))
  }

  private func resetRecovery() {
    automaticRecoveryCount = 0
    isRecoveryPaused = false
    recoveryNotice.isHidden = true
    syncWebViewVisibility()
  }

  @objc func resumePreview() {
    guard !isInvalidated, let document = lastDocument else { return }
    resetRecovery()
    loadFullPage(document, identity: PreviewLoadIdentity(document: document))
  }

  /// Test seam: simulates `WKNavigationDelegate.webView(_:didFinish:)` for the
  /// currently active navigation so handoff tests can settle an initial load
  /// synchronously before starting an in-flight in-place update.
  func finishActiveNavigationForTesting() {
    guard let webView, let activeNavigation else { return }
    self.webView(webView, didFinish: activeNavigation)
  }

  /// Transfers ownership of the shared `PreviewWebSession` without stopping or
  /// destroying `WKWebView`, preserving its DOM and scroll state for the next
  /// `PreviewWebView` mounting across `.split` ↔ `.preview`.
  func relinquishSessionForHandoff() {
    guard let session = adoptedSession else { return }
    // Only mark the pipeline's latest request as already displayed when the live
    // page has no unsettled edit in flight, deferred unselected load, or pending
    // post-navigation update. Otherwise the adopting coordinator must reconcile
    // the latest edit instead of deduplicating it away.
    let isPageSettledForHandoff =
      !updateInFlight
      && !hasDeferredLoadWhileUnselected
      && (activeNavigation == nil || navigationDocument == lastDocument)
    session.loadedIdentity = loadedIdentity
    session.lastDocument = lastDocument
    session.lastAcceptedRequest = acceptedRequestProvider?() ?? adoptedAcceptedRequest
    session.lastAppliedRequest =
      isPageSettledForHandoff ? (appliedRequestProvider?() ?? adoptedAppliedRequest) : nil
    session.appliedStyleHTML = appliedStyleHTML
    session.hasInjectedKaTeX = hasInjectedKaTeX
    session.activeNavigation = activeNavigation
    session.navigationDocument = navigationDocument
    session.automaticRecoveryCount = automaticRecoveryCount
    session.isRecoveryPaused = isRecoveryPaused
    session.hasDeferredLoadWhileUnselected = hasDeferredLoadWhileUnselected
    session.updateInFlight = updateInFlight
    session.updateGeneration = loadGeneration
    NSLayoutConstraint.deactivate(webViewConstraints)
    webViewConstraints.removeAll()
    if session.webView.superview === self {
      session.webView.removeFromSuperview()
    }
    if session.owner === self {
      session.webView.navigationDelegate = nil
      session.taskMessageRelay.view = nil
      session.scrollMessageRelay.view = nil
      session.owner = nil
    }
    adoptedSession = nil
    webView = nil
  }

  /// SwiftUI dismantling is final for this sink. Late WebKit callbacks cannot
  /// restart a detached preview or retain its latest document indefinitely.
  /// When a live session is being preserved across `.split` ↔ `.preview`,
  /// ownership is relinquished instead of tearing down WebContent.
  func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    stopObservingTabVisibility()
    if adoptedSession != nil {
      if continuityStore?.keepsLiveSession == true {
        relinquishSessionForHandoff()
      } else {
        NSLayoutConstraint.deactivate(webViewConstraints)
        webViewConstraints.removeAll()
        continuityStore?.invalidateLiveSession()
        adoptedSession = nil
        webView = nil
      }
    } else if let standaloneWebView = webView {
      standaloneWebView.navigationDelegate = nil
      standaloneWebView.configuration.userContentController.removeScriptMessageHandler(
        forName: Self.taskMessageName)
      standaloneWebView.configuration.userContentController.removeScriptMessageHandler(
        forName: Self.scrollStateMessageName)
      standaloneWebView.stopLoading()
      webView = nil
    }
    loadGeneration &+= 1
    updateInFlight = false
    activeNavigation = nil
    navigationDocument = nil
    lastDocument = nil
    adoptedAppliedRequest = nil
    adoptedAcceptedRequest = nil
    appliedRequestProvider = nil
    acceptedRequestProvider = nil
    loadedIdentity = nil
    appliedStyleHTML = nil
    hasInjectedKaTeX = false
    onTaskToggle = nil
    titlebarGlassController.invalidate()
  }

  /// Builds the JS snippet that restores a saved vertical + per-table horizontal
  /// scroll state after a full-page load (`.split` → `.source` → `.preview`,
  /// manual refresh, or WebContent recovery).
  static func scrollRestoreScript(for state: PreviewScrollState) -> String {
    let byBlockJSON = javaScriptJSONLiteral(state.tableScrollLeftByBlock)
    let byIndexJSON = javaScriptJSONLiteral(state.tableScrollLeftByIndex)
    let targetX = state.scrollX.isFinite ? max(0, state.scrollX) : 0
    let targetY = state.scrollY.isFinite ? max(0, state.scrollY) : 0
    return """
      (function() {
        const targetX = \(targetX);
        const targetY = \(targetY);
        const byBlock = \(byBlockJSON);
        const byIndex = \(byIndexJSON);
        const applyScroll = function() {
          const maxY = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
          window.scrollTo(targetX, Math.min(targetY, maxY));
          const article = document.querySelector('article.markdown-body');
          if (!article) return;
          const containers = article.querySelectorAll('.vc-table-scroll');
          containers.forEach(function(el, index) {
            const blockKey = el.getAttribute('data-vc-block');
            let savedLeft = 0;
            if (blockKey !== null && blockKey !== '' && Object.prototype.hasOwnProperty.call(byBlock, blockKey)) {
              savedLeft = Number(byBlock[blockKey]) || 0;
            } else if (index < byIndex.length) {
              savedLeft = Number(byIndex[index]) || 0;
            }
            if (savedLeft > 0) {
              const maxX = Math.max(0, el.scrollWidth - el.clientWidth);
              el.scrollLeft = Math.min(savedLeft, maxX);
            }
          });
        };
        applyScroll();
        requestAnimationFrame(applyScroll);
        return true;
      })();
      """
  }

  func restoreSavedScrollIfNeeded(for document: PreviewDocument) {
    guard !isInvalidated, !isRecoveryPaused, !isUnselectedTabWindow else { return }
    guard
      let savedState = continuityStore?.savedScrollState(
        for: PreviewScrollDocumentKey(document: document))
    else { return }
    let script = Self.scrollRestoreScript(for: savedState)
    if let scrollRestoreScriptEvaluator {
      scrollRestoreScriptEvaluator(script)
    } else {
      webView?.evaluateJavaScript(script, completionHandler: nil)
    }
  }

  // Scroll sync is deliberately ONE-WAY (editor → preview). The preview-side
  // readback that would close the loop was the re-entrancy direction that
  // crashed the original two-way design; ScrollSyncTests pins the one-way
  // contract. Do not add a preview scroll observer without going through the
  // coordinator's latch semantics.
  private func scrollToScrollSyncPosition(_ position: ScrollSyncPosition) {
    guard !isInvalidated, !isRecoveryPaused, !isUnselectedTabWindow, loadedIdentity != nil else {
      return
    }
    let progress = position.progress
    let script = """
      (function() {
        const maxY = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
        const nextY = maxY * \(progress);
        window.scrollTo({ left: window.scrollX || 0, top: nextY, behavior: 'auto' });
        return true;
      })();
      """
    webView?.evaluateJavaScript(script, completionHandler: nil)
  }

  private func loadFullPage(_ document: PreviewDocument, identity: PreviewLoadIdentity) {
    loadGeneration &+= 1
    updateInFlight = false
    navigationDocument = document
    activeNavigation = webView?.loadHTMLString(document.html, baseURL: document.baseURL)
    loadedIdentity = identity
    // The full HTML embeds this stylesheet inline, so the page carries it
    // already — the next same-identity edit has nothing to re-ship.
    appliedStyleHTML = document.styleHTML
    hasInjectedKaTeX =
      document.containsMath
      && ((document.katexCSS?.isEmpty == false) || (document.katexJavaScript?.isEmpty == false))
    titlebarGlassController.fullPageLoadDidStart()
    fullPageLoadObserver?(document)
  }

  private func updateLoadedPage(_ document: PreviewDocument) {
    updateInFlight = true
    let generation = loadGeneration
    let katexInjection = katexUpdateScript(for: document)
    let mathRenderScript: String
    if document.containsMath {
      if katexInjection.isEmpty && hasInjectedKaTeX {
        mathRenderScript =
          "if (typeof window.vcRenderMath === 'function') { window.vcRenderMath(); }"
      } else {
        mathRenderScript = Self.mathBootstrapScript
      }
    } else {
      mathRenderScript = ""
    }
    let script = """
      (function() {
        const previousX = window.scrollX || 0;
        const previousY = window.scrollY || 0;
        const article = document.querySelector('article.markdown-body');
        if (!article) {
          return false;
        }

        const previousTableScrollByBlock = Object.create(null);
        const previousTableScrollByIndex = [];
        article.querySelectorAll('.vc-table-scroll').forEach(function(el) {
          const left = el.scrollLeft || 0;
          previousTableScrollByIndex.push(left);
          const blockKey = el.getAttribute('data-vc-block');
          if (blockKey !== null && blockKey !== '') {
            previousTableScrollByBlock[blockKey] = left;
          }
        });

      \(styleUpdateScript(for: document))
        article.innerHTML = \(PreviewWebView.javaScriptStringLiteral(document.bodyHTML));

        const mermaidRuntime = \(PreviewWebView.javaScriptStringLiteral(document.mermaidJavaScript ?? ""));
        if (mermaidRuntime && !window.mermaid) {
          const script = document.createElement('script');
          script.text = mermaidRuntime;
          document.head.appendChild(script);
        }

      \(katexInjection)

        \(mathRenderScript)
        \(document.mermaidJavaScript == nil ? "" : Self.mermaidBootstrapScript)

        requestAnimationFrame(function() {
          const maxY = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
          window.scrollTo(previousX, Math.min(previousY, maxY));
          article.querySelectorAll('.vc-table-scroll').forEach(function(el, index) {
            const blockKey = el.getAttribute('data-vc-block');
            let savedLeft = 0;
            if (blockKey !== null && blockKey !== '' && Object.prototype.hasOwnProperty.call(previousTableScrollByBlock, blockKey)) {
              savedLeft = previousTableScrollByBlock[blockKey];
            } else if (index < previousTableScrollByIndex.length) {
              savedLeft = previousTableScrollByIndex[index];
            }
            if (savedLeft > 0) {
              const maxX = Math.max(0, el.scrollWidth - el.clientWidth);
              el.scrollLeft = Math.min(savedLeft, maxX);
            }
          });
        });
        return true;
      })();
      """
    inPlaceUpdateObserver?(script)
    // Route completion through the live `PreviewWebSession` when present so an
    // in-flight update whose view hands off across `.split` ↔ `.preview` still
    // delivers its completion (and replays any queued edit) to the adopting view.
    let session = adoptedSession
    let routeCompletion: (Any?, Error?) -> Void = {
      [weak self, weak session, document] result, error in
      if let session {
        if let owner = session.owner {
          owner.handleUpdateScriptResult(
            result, error: error, for: document, generation: generation)
        } else if !session.isInvalidated, session.updateGeneration == generation {
          session.updateInFlight = false
          if error != nil || (result as? Bool) != true {
            session.needsRecoveryOnAdopt = true
          }
        }
      } else {
        self?.handleUpdateScriptResult(result, error: error, for: document, generation: generation)
      }
    }
    if let updateScriptEvaluator {
      updateScriptEvaluator(script, routeCompletion)
    } else {
      let webKitCompletion: @MainActor @Sendable (Any?, (any Error)?) -> Void = {
        [weak self, weak session, document] result, error in
        if let session {
          if let owner = session.owner {
            owner.handleUpdateScriptResult(
              result, error: error, for: document, generation: generation)
          } else if !session.isInvalidated, session.updateGeneration == generation {
            session.updateInFlight = false
            if error != nil || (result as? Bool) != true {
              session.needsRecoveryOnAdopt = true
            }
          }
        } else {
          self?.handleUpdateScriptResult(
            result, error: error, for: document, generation: generation)
        }
      }
      webView?.evaluateJavaScript(script, completionHandler: webKitCompletion)
    }
  }

  /// Injects the ~640 KB KaTeX stylesheet + JS runtime at most once per loaded
  /// page. Subsequent edits of a document containing math skip re-serializing
  /// the payload across the WebKit bridge and only invoke `window.vcRenderMath`.
  private func katexUpdateScript(for document: PreviewDocument) -> String {
    guard document.containsMath, !hasInjectedKaTeX else { return "" }
    let cssPayload = document.katexCSS ?? ""
    let jsPayload = document.katexJavaScript ?? ""
    guard !cssPayload.isEmpty || !jsPayload.isEmpty else { return "" }
    hasInjectedKaTeX = true
    return """
        const katexCSS = \(PreviewWebView.javaScriptStringLiteral(cssPayload));
        if (katexCSS) {
          let katexStyle = document.getElementById('vc-katex-style');
          if (!katexStyle) {
            katexStyle = document.createElement('style');
            katexStyle.id = 'vc-katex-style';
            document.head.appendChild(katexStyle);
          }
          if (katexStyle.textContent !== katexCSS) {
            katexStyle.textContent = katexCSS;
          }
        }

        const katexRuntime = \(PreviewWebView.javaScriptStringLiteral(jsPayload));
        if (katexRuntime && !window.katex) {
          const script = document.createElement('script');
          script.text = katexRuntime;
          document.head.appendChild(script);
        }
      """
  }

  /// The `<style>` half of the in-place update — omitted entirely when the loaded
  /// page already carries this exact stylesheet.
  ///
  /// The composed stylesheet embeds the skin's `@font-face` payload, so for a
  /// bundled-font theme it is a 0.2–0.8 MB string. Shipping it on every debounced
  /// keystroke meant escaping that blob into a JS literal and marshalling it
  /// across the WebKit bridge only for the page to compare it and throw it away.
  /// The payload still goes out whenever it genuinely changed (skin switch, font
  /// size), and a full page load re-embeds it in the HTML — both update the
  /// bookkeeping, so the page and this side never disagree about what is loaded.
  private func styleUpdateScript(for document: PreviewDocument) -> String {
    guard appliedStyleHTML != document.styleHTML else { return "" }
    appliedStyleHTML = document.styleHTML
    return """
        let style = document.getElementById('vc-preview-style');
        if (!style) {
          style = document.createElement('style');
          style.id = 'vc-preview-style';
          document.head.appendChild(style);
        }
        const nextStyle = \(PreviewWebView.javaScriptStringLiteral(document.styleHTML));
        if (style.textContent !== nextStyle) {
          style.textContent = nextStyle;
        }
      """
  }

  /// Completion for the in-place update script. A `false`/error result means
  /// the loaded page can no longer host the article (crashed process, stripped
  /// DOM), so fall back to a full load — but only while the failed document's
  /// identity is still the one on screen: the completion arrives async, and an
  /// unconditional reload here would overwrite a newer page with stale content.
  /// `lastDocument` (not the failed snapshot) is reloaded so same-identity
  /// edits that raced past the failure are not rolled back.
  func handleUpdateScriptResult(
    _ result: Any?, error: Error?, for document: PreviewDocument, generation: UInt64? = nil
  ) {
    guard !isInvalidated, !isRecoveryPaused else { return }
    if let generation, generation != loadGeneration { return }
    guard loadedIdentity == PreviewLoadIdentity(document: document), let current = lastDocument
    else { return }
    updateInFlight = false
    if error != nil || (result as? Bool) != true {
      recoverPreview()
    } else if current != document {
      if isUnselectedTabWindow {
        hasDeferredLoadWhileUnselected = true
        return
      }
      // While WebKit was busy, load(document:) kept only the newest successor.
      updateLoadedPage(current)
    }
  }

  /// Assembled `@font-face` payload per skin. The bundle cannot change at
  /// runtime, so a skin's payload is a process constant — and it is a big one
  /// (0.2–0.8 MB of base64 for a bundled-font theme). Rebuilding it inside
  /// `appearanceCSS` meant every debounced keystroke rescanned the `Fonts`
  /// directory, re-read the faces and re-joined the whole blob before anything
  /// compared it. Assembled at most once per skin instead.
  private static var fontFaceCSSBySkin: [PensieveTheme: String] = [:]

  /// Test seam: how many times a skin payload has actually been assembled, so
  /// the cache can be pinned without a wall-clock measurement.
  private(set) static var fontFaceCSSAssemblyCount = 0

  private static func cachedFontFaceCSS(for skin: PensieveTheme, referencedIn skinBlock: String)
    -> String
  {
    if let cached = fontFaceCSSBySkin[skin] { return cached }
    let assembled = BundledFonts.fontFaceCSS(referencedIn: skinBlock)
    fontFaceCSSBySkin[skin] = assembled
    fontFaceCSSAssemblyCount += 1
    return assembled
  }

  static func appearanceCSS(
    fontSize: CGFloat,
    skin: PensieveTheme = .default,
    wrapLines: Bool = WrapPreference.wrapLinesDefault
  ) -> String {
    let skinBlock = skinCSS(for: skin)
    // Deliver the bundled families to WebContent via @font-face data URIs —
    // process-scope CTFontManager registration does not cross into the WebView's
    // out-of-process content. Scoped to the families this skin references, so
    // `default`/`raw` carry no font payload.
    let fontFaces = cachedFontFaceCSS(for: skin, referencedIn: skinBlock)
    return """
      \(fontFaces)
      :root {
        color-scheme: light dark;
        --vc-font-size: \(Int(fontSize))px;
        --vc-preview-text: #1f2328;
        --vc-preview-muted: #57606a;
        --vc-preview-border: #d0d7de;
        --vc-preview-code-bg: #f6f8fa;
        --vc-preview-code-shadow: 0 1px 2px rgba(31, 35, 40, 0.06), 0 8px 24px rgba(31, 35, 40, 0.05);
        --vc-preview-link: #0969da;
        --vc-preview-row-alt: #f6f8fa;
        --vc-preview-mark-bg: #fff8c5;
        --vc-preview-mark-text: #24292f;
        /* Semantic status tokens (P0/HOLD/OPEN markers). Kept in the base block so
           `default` and `raw` carry them too; single-mode skins re-tune them. */
        --vc-preview-danger: #cf222e;
        --vc-preview-warning: #9a6700;
        --vc-preview-positive: #1a7f37;
        --vc-preview-diagram-bg: #ffffff;
        --vc-preview-diagram-error-bg: #fff1f1;
        --vc-preview-diagram-error-text: #8c1d18;
        --vc-preview-math-bg: #f6f8fa;
        --vc-preview-page-background: transparent;
        --vc-preview-pre-white-space: \(wrapLines ? "pre-wrap" : "pre");
        --vc-preview-code-white-space: \(wrapLines ? "normal" : "nowrap");
        \(PreviewTitlebarGlassController.titlebarGlassHeightCSSVariable): 0px;
      }

      @media (prefers-color-scheme: dark) {
        :root {
          --vc-preview-text: #f0f0f0;
          --vc-preview-muted: #a1a1aa;
          --vc-preview-border: #3f3f46;
          --vc-preview-code-bg: #2a2a2d;
          --vc-preview-code-shadow: 0 1px 2px rgba(0, 0, 0, 0.28), 0 8px 24px rgba(0, 0, 0, 0.18);
          --vc-preview-link: #8ab4f8;
          --vc-preview-row-alt: #242428;
          --vc-preview-mark-bg: #4a3f16;
          --vc-preview-mark-text: #fff3b0;
          --vc-preview-danger: #ff7b72;
          --vc-preview-warning: #d29922;
          --vc-preview-positive: #3fb950;
          --vc-preview-diagram-bg: #18181b;
          --vc-preview-diagram-error-bg: #3f1d1d;
          --vc-preview-diagram-error-text: #fecaca;
          --vc-preview-math-bg: #27272a;
        }
      }

      html,
      body {
        background: transparent !important;
        color: var(--vc-preview-text) !important;
      }

      html {
        overflow-x: hidden;
      }

      body {
        font-size: var(--vc-font-size);
        margin: 0 !important;
        padding: calc(var(\(PreviewTitlebarGlassController.titlebarGlassHeightCSSVariable)) + \(Int(WindowChromeRecipe.previewContentTopInset))px) clamp(12px, 3vw, 28px) clamp(12px, 3vw, 28px) !important;
        box-sizing: border-box;
        min-height: 100vh;
        overflow-wrap: anywhere;
        word-wrap: break-word;
      }

      body::before {
        content: "";
        position: fixed;
        top: var(\(PreviewTitlebarGlassController.titlebarGlassHeightCSSVariable));
        right: 0;
        bottom: 0;
        left: 0;
        background: var(--vc-preview-page-background);
        pointer-events: none;
      }

      /* No page-side chrome band here — deliberately. The dissolve under the
         titlebar glass is owned by the OS on macOS 26 (WebKit's auto-adopted
         obscuredContentInsets pocket renders the same scroll-edge ghosts as the
         editor pane; measured, polarize L3). Two imitations died against
         measured platform walls and must not come back: (1) backdrop-filter is
         dead in exactly this strip — Core Animation refuses nested backdrop
         capture under the native titlebar glass (cut 7-12; the same rule blurs
         fine in a plain window, and @supports lies because the limit is
         positional); (2) a masked backing veil (cuts 7-12/7-12b) sits ON TOP of
         the pocket's own ghosts and can only mute them — it transmitted 0/255
         on the operator window (polarize L2). */

      .markdown-body {
        max-width: 980px;
        margin: 0 auto;
        color: var(--vc-preview-text) !important;
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Arial, sans-serif;
        line-height: 1.65;
        position: relative;
        overflow-wrap: anywhere;
        word-wrap: break-word;
      }

      .markdown-body > :first-child {
        margin-top: 0 !important;
      }

      .markdown-body h1,
      .markdown-body h2,
      .markdown-body h3,
      .markdown-body h4,
      .markdown-body h5,
      .markdown-body h6 {
        overflow-wrap: anywhere;
        word-wrap: break-word;
        hyphens: auto;
        line-height: 1.25;
        margin-top: 1.4em;
        margin-bottom: 0.55em;
      }

      .markdown-body h1,
      .markdown-body h2,
      .markdown-body h3,
      .markdown-body h4 {
        font-weight: 700;
      }

      .markdown-body h1 {
        font-size: 2em;
      }

      .markdown-body h2 {
        font-size: 1.5em;
      }

      .markdown-body h3 {
        font-size: 1.25em;
      }

      .markdown-body h4 {
        font-size: 1em;
      }

      .markdown-body h5 {
        font-size: 0.875em;
      }

      .markdown-body h6 {
        font-size: 0.85em;
      }

      .markdown-body h1,
      .markdown-body h2,
      .markdown-body h3,
      .markdown-body h4,
      .markdown-body h5 {
        color: var(--vc-preview-text) !important;
      }

      .markdown-body h2,
      .markdown-body hr,
      .markdown-body table tr,
      .markdown-body table th,
      .markdown-body table td {
        border-color: var(--vc-preview-border) !important;
      }

      .markdown-body h6,
      .markdown-body blockquote {
        color: var(--vc-preview-muted) !important;
      }

      .markdown-body blockquote {
        border-left-color: var(--vc-preview-border) !important;
      }

      .markdown-body a {
        color: var(--vc-preview-link) !important;
        border: none;
        margin: 0;
        overflow-wrap: anywhere;
        word-break: break-word;
      }

      .markdown-body a:hover,
      .markdown-body a:active {
        background: transparent;
        background-image: none;
        box-shadow: none;
        text-shadow: none;
        border: none;
        border-radius: 0;
        padding: 0;
        margin: 0;
        color: var(--vc-preview-link);
        text-decoration: underline;
      }

      .markdown-body a.wikilink:hover {
        background: rgba(75, 107, 251, 0.16);
        border-radius: 4px;
        padding: 0 0.18em;
      }

      .markdown-body kbd {
        display: inline-block;
        padding: 0.12em 0.42em;
        font-family: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Monaco, "Cascadia Code", monospace;
        font-size: 0.85em;
        line-height: 1.2;
        color: var(--vc-preview-text);
        background: var(--vc-preview-code-bg);
        border: 1px solid var(--vc-preview-border);
        border-bottom-width: 2px;
        border-radius: 4px;
        box-shadow: inset 0 -1px 0 var(--vc-preview-border);
        text-transform: none;
        letter-spacing: normal;
        vertical-align: baseline;
      }

      .markdown-body code,
      .markdown-body tt {
        background: var(--vc-preview-code-bg) !important;
        color: var(--vc-preview-text) !important;
        border: 0 !important;
        font-family: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Monaco, "Cascadia Code", monospace;
        white-space: pre-wrap !important;
        overflow-wrap: anywhere;
        word-break: break-word;
      }

      .markdown-body pre {
        background: var(--vc-preview-code-bg) !important;
        color: var(--vc-preview-text) !important;
        max-width: 100%;
        overflow-x: auto;
        border: 0 !important;
        border-radius: 8px;
        box-shadow: var(--vc-preview-code-shadow);
        padding: 12px 14px;
        margin: 1rem 0;
        font-family: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Monaco, "Cascadia Code", monospace;
        font-size: 0.92em;
        line-height: 1.5;
      }

      .markdown-body pre code,
      .markdown-body pre tt {
        background: transparent !important;
        margin: 0;
        padding: 0;
        white-space: pre !important;
        overflow-wrap: normal;
        word-break: normal;
        font-family: inherit;
      }

      /* Task lists: GFM-style — no bullet, checkbox inline with its label. */
      .markdown-body .task-list-item {
        list-style: none;
      }

      .markdown-body .task-list-item-checkbox {
        margin: 0 0.45em 0 -1.35em;
        vertical-align: middle;
        cursor: pointer;
      }

      .markdown-body .task-list-item > p {
        display: inline;
        margin: 0;
      }

      /* Third task state — `[~]` "in progress" (mockups 1a–1e, 2a). GFM has no
         such checkbox, so HTMLEmitter tags the input with `data-vc-task-state`
         and CSS draws it: an accent frame with a diamond inside. `[ ]` and `[x]`
         never match this selector and keep the native control untouched. The
         accent is `--vc-preview-link` — the one token every skin already
         re-tunes — so the diamond follows the skin without per-skin CSS, and the
         attribute selector outranks the skin overlays' bare class rules. */
      .markdown-body .task-list-item-checkbox[data-vc-task-state="in-progress"] {
        appearance: none;
        -webkit-appearance: none;
        box-sizing: border-box;
        width: 13px;
        height: 13px;
        border: 1.5px solid var(--vc-preview-link);
        border-radius: 3px;
        background: transparent;
        /* inline-block, not a flex/grid box: those take their baseline from the
           first in-flow item and would drop the frame ~2px below the native
           `[ ]`/`[x]` controls sitting in the same list. The diamond is
           positioned instead of laid out, so the box keeps an empty
           inline-block's baseline — the same one a bare checkbox has. */
        display: inline-block;
        position: relative;
      }

      .markdown-body .task-list-item-checkbox[data-vc-task-state="in-progress"]::after {
        content: "";
        position: absolute;
        top: 50%;
        left: 50%;
        width: 6px;
        height: 6px;
        margin: -3px 0 0 -3px;
        background: var(--vc-preview-link);
        transform: rotate(45deg);
      }

      .markdown-body img {
        max-width: 100%;
        height: auto;
      }

      .markdown-body .vc-table-scroll,
      .markdown-body div[data-vc-block]:has(table) {
        display: block;
        max-width: 100%;
        overflow-x: auto;
        -webkit-overflow-scrolling: touch;
      }

      .markdown-body .vc-table-scroll::-webkit-scrollbar {
        height: 8px;
      }

      .markdown-body .vc-table-scroll::-webkit-scrollbar-track {
        background: color-mix(in srgb, var(--vc-preview-border) 35%, transparent);
        border-radius: 4px;
      }

      .markdown-body .vc-table-scroll::-webkit-scrollbar-thumb {
        background: color-mix(in srgb, var(--vc-preview-muted) 55%, var(--vc-preview-border));
        border-radius: 4px;
      }

      .markdown-body .vc-table-scroll::-webkit-scrollbar-thumb:hover {
        background: var(--vc-preview-muted);
      }

      .markdown-body table {
        display: table;
        width: 100%;
        table-layout: auto;
        border-collapse: collapse;
      }

      .markdown-body .vc-table-scroll table {
        width: 100%;
      }

      .markdown-body blockquote table {
        color: var(--vc-preview-text);
        font-style: normal;
      }

      .markdown-body table tr {
        background: transparent !important;
      }

      .markdown-body table tbody tr:nth-child(2n) {
        background: var(--vc-preview-row-alt) !important;
      }

      .markdown-body table th {
        text-align: left;
      }

      .markdown-body thead th {
        border-bottom: 2px solid var(--vc-preview-border) !important;
        line-height: 1.35;
      }

      .markdown-body thead th code {
        text-transform: none;
        letter-spacing: normal;
        font-size: 0.95em;
        padding: 0.08em 0.35em;
        border-radius: 3px;
      }

      .markdown-body table th,
      .markdown-body table td {
        padding: 0.3em 0.6em;
        overflow-wrap: normal;
        word-break: normal;
      }

      .markdown-body table td:empty::after,
      .markdown-body table th:empty::after {
        content: "\\00a0";
      }

      .markdown-body table .vc-long-token {
        overflow-wrap: anywhere;
      }

      .markdown-body table .vc-short-label {
        white-space: nowrap;
      }

      .markdown-body mark {
        background: var(--vc-preview-mark-bg) !important;
        color: var(--vc-preview-mark-text) !important;
      }

      .markdown-body .vc-math {
        background: var(--vc-preview-math-bg);
        border-radius: 4px;
        color: var(--vc-preview-text);
        font-family: "KaTeX_Main", "STIX Two Math", "Times New Roman", serif;
        overflow-wrap: anywhere;
      }

      .markdown-body .vc-math-inline {
        display: inline-block;
        padding: 0 0.22em;
        vertical-align: baseline;
      }

      .markdown-body .vc-math-display {
        border: 1px solid var(--vc-preview-border);
        display: block;
        margin: 1rem 0;
        overflow-x: auto;
        padding: 0.85rem 1rem;
        text-align: center;
        white-space: pre-wrap;
      }

      .markdown-body .vc-math.vc-math-error {
        color: var(--vc-preview-diagram-error-text);
      }

      /* Mermaid preview support added by pensieve-mermaid-preview-20260525. */
      .markdown-body .mermaid {
        background: var(--vc-preview-diagram-bg);
        border: 1px solid var(--vc-preview-border);
        border-radius: 6px;
        box-sizing: border-box;
        color: var(--vc-preview-text);
        margin: 1rem 0;
        max-width: 100%;
        overflow-x: auto;
        padding: 1rem;
        text-align: center;
      }

      .markdown-body .mermaid svg {
        background: transparent !important;
        height: auto;
        max-width: 100%;
      }

      .markdown-body .mermaid .label,
      .markdown-body .mermaid .nodeLabel,
      .markdown-body .mermaid .edgeLabel,
      .markdown-body .mermaid text {
        color: var(--vc-preview-text) !important;
        fill: var(--vc-preview-text) !important;
      }

      .markdown-body .mermaid .edgePath .path,
      .markdown-body .mermaid .flowchart-link,
      .markdown-body .mermaid .relationshipLine {
        stroke: var(--vc-preview-muted) !important;
      }

      .markdown-body .mermaid.vc-mermaid-error {
        background: var(--vc-preview-diagram-error-bg);
        color: var(--vc-preview-diagram-error-text) !important;
        font-family: "Monaco", monospace, "Courier", "Inconsolata", "Bitstream Vera Sans Mono";
        text-align: left;
        white-space: pre-wrap;
      }

      /* Reading-surface skin overlay — re-tunes the base appearance tokens and
         body typography. Comes last so it wins over the base block above without
         re-implementing any flavor (markdown.css / gfm.css) rules. */
      \(skinBlock)

      \(WrapPreference.previewStylesheet(wrapLines: wrapLines))
      """
  }

  /// CSS overlay for a reading-surface skin. Each skin overrides design tokens
  /// (`--vc-preview-*`) and `.markdown-body` typography only; structural rules
  /// stay owned by the base appearance block and the flavor bundle. `.default`
  /// emits nothing so the established GitHub surface is byte-for-byte unchanged.
  ///
  /// The five fixed-palette skins are SINGLE-MODE: they set every token
  /// unconditionally (no `@media (prefers-color-scheme:)`) and come LAST in the
  /// stylesheet, so they win over the base block's dark `@media` regardless of
  /// system appearance. The WebView's pinned `NSAppearance` (see `PensieveTheme
  /// .appearanceName`) keeps the flavour bundle (`gfm.css`) from flipping the
  /// base the other way.
  static func skinCSS(for skin: PensieveTheme) -> String {
    switch skin {
    case .default:
      return "/* vc-skin:default — base appearance, no overlay */"

    case .raw:
      // Raw: true plaintext — mono, flat headings, one text colour, underlined links.
      return """
        /* vc-skin:raw */
        .markdown-body {
          max-width: none;
          margin: 0;
          font-family: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Monaco, monospace;
          line-height: 1.5;
          font-size: 0.92em;
        }
        .markdown-body h1,
        .markdown-body h2,
        .markdown-body h3,
        .markdown-body h4,
        .markdown-body h5,
        .markdown-body h6 {
          font-size: 1em;
          font-weight: 700;
          color: inherit !important;
          border-bottom: 0;
          padding-bottom: 0;
          margin: 1.2em 0 0.4em;
        }
        .markdown-body a {
          color: inherit !important;
          text-decoration: underline;
        }
        .markdown-body li::marker {
          color: inherit;
        }
        .markdown-body blockquote {
          color: inherit !important;
          border-left-width: 2px;
        }
        .markdown-body pre,
        .markdown-body code,
        .markdown-body tt {
          border: 0 !important;
          border-radius: 0 !important;
          box-shadow: none !important;
          background: transparent !important;
          padding: 0 !important;
        }
        """

    case .parchment:
      return """
        /* vc-skin:parchment — light-only, warm paper, serif measure */
        :root {
          --vc-preview-text: #2a251d;
          --vc-preview-muted: #7a7062;
          --vc-preview-border: #e2d8c2;
          --vc-preview-code-bg: #efe8d6;
          --vc-preview-link: #9a5b28;
          --vc-preview-row-alt: #f2ece0;
          --vc-preview-mark-bg: #e8dcae;
          --vc-preview-mark-text: #2a251d;
          --vc-preview-math-bg: #f3ecda;
          --vc-preview-diagram-bg: #fbf8ef;
          --vc-preview-danger: #8a3a2a;
          --vc-preview-warning: #8a6a20;
          --vc-preview-positive: #4a5a3c;
          --vc-preview-parchment-bg: #f7f2e4;
          --vc-preview-thead-text: #5c5246;
          --vc-preview-page-background: var(--vc-preview-parchment-bg);
        }
        .markdown-body {
          max-width: 680px;
          font-family: "Newsreader", "New York", Georgia, "Iowan Old Style", serif;
          font-size: 1.02em;
          line-height: 1.78;
          letter-spacing: 0.1px;
        }
        .markdown-body h1, .markdown-body h2, .markdown-body h3,
        .markdown-body h4, .markdown-body h5, .markdown-body h6 {
          font-family: "Newsreader", "New York", Georgia, serif;
          font-weight: 600;
          letter-spacing: -0.005em;
        }
        .markdown-body h2 {
          border-bottom: 1px solid var(--vc-preview-border) !important;
          padding-bottom: 0.3em;
        }
        /* Tabele książkowe: tylko linie poziome, bez ramki i bez zebry w środku. */
        .markdown-body table {
          border: 0 !important;
          border-top: 1px solid var(--vc-preview-border) !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
          border-collapse: collapse;
        }
        .markdown-body table tbody tr,
        .markdown-body table tbody tr:nth-child(2n) {
          background: transparent !important;
        }
        .markdown-body thead th {
          background: transparent !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
          font: 500 0.72em/1.35 "Newsreader", Georgia, serif;
          letter-spacing: 0.09em;
          text-transform: uppercase;
          color: var(--vc-preview-thead-text) !important;
        }
        .markdown-body table td, .markdown-body table th {
          border-left: 0 !important;
          border-right: 0 !important;
        }
        .markdown-body pre, .markdown-body code, .markdown-body tt {
          font-family: "Sometype Mono", ui-monospace, SFMono-Regular, "SF Mono", Menlo, monospace;
        }
        .markdown-body :not(pre) > code, .markdown-body tt {
          color: #8a4a3a !important;
        }
        """

    case .graphite:
      return """
        /* vc-skin:graphite — dark-only, cool desaturated, report instrument */
        :root {
          --vc-preview-text: #d2d2d2;
          --vc-preview-muted: #848484;
          --vc-preview-border: #2a2a2a;
          --vc-preview-code-bg: #1f1f1f;
          --vc-preview-link: #86b8c4;
          --vc-preview-row-alt: #191919;
          --vc-preview-mark-bg: #343434;
          --vc-preview-mark-text: #e4e4e4;
          --vc-preview-math-bg: #1f1f1f;
          --vc-preview-diagram-bg: #161616;
          --vc-preview-danger: #c88a8a;
          --vc-preview-warning: #c49a72;
          --vc-preview-positive: #86b8c4;
          --vc-preview-graphite-bg: #1d1d1d;
          --vc-preview-graphite-thead: #1c1c1c;
          --vc-preview-page-background: var(--vc-preview-graphite-bg);
        }
        .markdown-body {
          max-width: 860px;
          font-family: "Instrument Sans", -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
          line-height: 1.68;
        }
        .markdown-body h1, .markdown-body h2, .markdown-body h3,
        .markdown-body h4, .markdown-body h5, .markdown-body h6 {
          font-family: "Instrument Sans", -apple-system, sans-serif;
          font-weight: 700;
          letter-spacing: -0.02em;
        }
        /* Tabela raportowa: mono w komórkach, żeby liczby stały w kolumnie. */
        .markdown-body table {
          border: 1px solid var(--vc-preview-border) !important;
          border-radius: 4px;
          border-collapse: separate;
          border-spacing: 0;
          font-family: "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace;
          font-size: 0.9em;
          font-variant-numeric: tabular-nums;
        }
        .markdown-body table th,
        .markdown-body table td {
          border-top: 0 !important;
          border-left: 0 !important;
          border-right: 1px solid var(--vc-preview-border) !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
        }
        .markdown-body table th:last-child,
        .markdown-body table td:last-child {
          border-right: 0 !important;
        }
        .markdown-body table tbody tr:last-child td {
          border-bottom: 0 !important;
        }
        .markdown-body table thead tr:first-child th:first-child {
          border-top-left-radius: 3px;
        }
        .markdown-body table thead tr:first-child th:last-child {
          border-top-right-radius: 3px;
        }
        .markdown-body table tbody tr:last-child td:first-child {
          border-bottom-left-radius: 3px;
        }
        .markdown-body table tbody tr:last-child td:last-child {
          border-bottom-right-radius: 3px;
        }
        .markdown-body thead th {
          background: var(--vc-preview-graphite-thead) !important;
          border-bottom: 2px solid color-mix(in srgb, var(--vc-preview-muted) 35%, var(--vc-preview-border)) !important;
          font: 500 0.72em/1.35 "JetBrains Mono", monospace;
          letter-spacing: 0.1em;
          text-transform: uppercase;
          color: var(--vc-preview-muted) !important;
        }
        .markdown-body pre, .markdown-body code, .markdown-body tt {
          font-family: "JetBrains Mono", ui-monospace, SFMono-Regular, "SF Mono", Menlo, monospace;
        }
        .markdown-body :not(pre) > code, .markdown-body tt {
          color: var(--vc-preview-warning) !important;
        }
        """

    case .ink:
      return """
        /* vc-skin:ink — dark-only, signature surface: mercury silver + one violet */
        :root {
          --vc-preview-text: #c6ccd6;
          --vc-preview-muted: #8590a0;
          --vc-preview-border: #232a36;
          --vc-preview-code-bg: #1a2130;
          --vc-preview-link: #8a7fc8;
          --vc-preview-row-alt: #151b26;
          --vc-preview-mark-bg: #2b2540;
          --vc-preview-mark-text: #e4e8ef;
          --vc-preview-math-bg: #1a2130;
          --vc-preview-diagram-bg: #121722;
          --vc-preview-danger: #c88a8a;
          --vc-preview-warning: #c8b07a;
          --vc-preview-positive: #8fa89a;
          --vc-preview-ink-bg: #0f131a;
          --vc-preview-ink-silver: #b8c4d4;
          --vc-preview-ink-strong: #e4e8ef;
          --vc-preview-page-background: var(--vc-preview-ink-bg);
        }
        .markdown-body {
          max-width: 780px;
          font-family: "Literata", "New York", Georgia, serif;
          font-size: 1.01em;
          line-height: 1.72;
        }
        .markdown-body h1, .markdown-body h2, .markdown-body h3,
        .markdown-body h4, .markdown-body h5, .markdown-body h6 {
          font-family: "Archivo", -apple-system, BlinkMacSystemFont, sans-serif;
          font-weight: 700;
          letter-spacing: -0.02em;
          color: var(--vc-preview-ink-strong) !important;
        }
        /* Sygnatura motywu: gasnąca srebrna linia pod h2 zamiast pełnej reguły. */
        .markdown-body h2 {
          border-bottom: 0 !important;
          padding-bottom: 0.35em;
          position: relative;
        }
        .markdown-body h2::after {
          content: "";
          position: absolute;
          left: 0; right: 0; bottom: 0;
          height: 1px;
          background: linear-gradient(to right, var(--vc-preview-link), rgba(138, 127, 200, 0));
        }
        .markdown-body table {
          border: 1px solid var(--vc-preview-border) !important;
          border-radius: 7px;
          border-collapse: separate;
          border-spacing: 0;
        }
        .markdown-body table th,
        .markdown-body table td {
          border-top: 0 !important;
          border-left: 0 !important;
          border-right: 1px solid var(--vc-preview-border) !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
        }
        .markdown-body table th:last-child,
        .markdown-body table td:last-child {
          border-right: 0 !important;
        }
        .markdown-body table tbody tr:last-child td {
          border-bottom: 0 !important;
        }
        .markdown-body table thead tr:first-child th:first-child {
          border-top-left-radius: 6px;
        }
        .markdown-body table thead tr:first-child th:last-child {
          border-top-right-radius: 6px;
        }
        .markdown-body table tbody tr:last-child td:first-child {
          border-bottom-left-radius: 6px;
        }
        .markdown-body table tbody tr:last-child td:last-child {
          border-bottom-right-radius: 6px;
        }
        .markdown-body thead th {
          background: var(--vc-preview-code-bg) !important;
          border-bottom: 2px solid var(--vc-preview-border) !important;
          font: 600 0.72em/1.35 "Archivo", sans-serif;
          letter-spacing: 0.08em;
          text-transform: uppercase;
          color: var(--vc-preview-muted) !important;
        }
        .markdown-body table td {
          font-variant-numeric: tabular-nums;
        }
        .markdown-body pre, .markdown-body code, .markdown-body tt {
          font-family: "JetBrains Mono", ui-monospace, SFMono-Regular, "SF Mono", Menlo, monospace;
        }
        .markdown-body :not(pre) > code, .markdown-body tt {
          color: #c9a8d8 !important;
        }
        """

    case .porcelain:
      return """
        /* vc-skin:porcelain — light-only, clinical neutral, semantic colour only */
        :root {
          --vc-preview-text: #14181c;
          --vc-preview-muted: #667079;
          --vc-preview-border: #e4e8ec;
          --vc-preview-code-bg: #f3f5f7;
          --vc-preview-link: #0f6f6c;
          --vc-preview-row-alt: #f8fafb;
          --vc-preview-mark-bg: #d9ecea;
          --vc-preview-mark-text: #14181c;
          --vc-preview-math-bg: #f3f5f7;
          --vc-preview-diagram-bg: #fafbfc;
          --vc-preview-danger: #b4322c;
          --vc-preview-warning: #7a4a12;
          --vc-preview-positive: #0f6f6c;
          --vc-preview-porcelain-bg: #ffffff;
          --vc-preview-page-background: var(--vc-preview-porcelain-bg);
        }
        .markdown-body {
          max-width: 820px;
          font-family: "IBM Plex Sans", -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
          line-height: 1.7;
        }
        .markdown-body h1, .markdown-body h2, .markdown-body h3,
        .markdown-body h4, .markdown-body h5, .markdown-body h6 {
          font-family: "IBM Plex Sans", -apple-system, sans-serif;
          font-weight: 600;
          letter-spacing: -0.01em;
        }
        /* Karta pacjenta: gruba reguła otwierająca tabelę, dalej włosowe linie. */
        .markdown-body table {
          border: 0 !important;
          border-top: 2px solid var(--vc-preview-text) !important;
          border-collapse: collapse;
          font-variant-numeric: tabular-nums;
        }
        .markdown-body thead th {
          background: transparent !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
          font: 600 0.7em/1.35 "IBM Plex Mono", ui-monospace, monospace;
          letter-spacing: 0.1em;
          text-transform: uppercase;
          color: var(--vc-preview-muted) !important;
        }
        .markdown-body table tbody tr,
        .markdown-body table tbody tr:nth-child(2n) {
          background: transparent !important;
          border-bottom: 1px solid #eef1f4 !important;
        }
        .markdown-body table td, .markdown-body table th {
          border-left: 0 !important;
          border-right: 0 !important;
        }
        .markdown-body pre, .markdown-body code, .markdown-body tt {
          font-family: "IBM Plex Mono", ui-monospace, SFMono-Regular, "SF Mono", Menlo, monospace;
        }
        .markdown-body :not(pre) > code, .markdown-body tt {
          color: var(--vc-preview-warning) !important;
        }
        """

    case .typewriter:
      return """
        /* vc-skin:typewriter — one mono family everywhere, achromatic, centred heads */
        :root {
          --vc-preview-text: #1c1c1c;
          --vc-preview-muted: #6e6e6e;
          --vc-preview-border: #e6e6e6;
          --vc-preview-code-bg: #f1f1f1;
          --vc-preview-link: #1c1c1c;
          --vc-preview-row-alt: #f7f7f7;
          --vc-preview-mark-bg: #e6e6e6;
          --vc-preview-mark-text: #1c1c1c;
          --vc-preview-math-bg: #f3f3f3;
          --vc-preview-diagram-bg: #f7f7f7;
          --vc-preview-danger: #1c1c1c;
          --vc-preview-warning: #6e6e6e;
          --vc-preview-positive: #1c1c1c;
          --vc-preview-typewriter-bg: #ffffff;
          --vc-preview-page-background: var(--vc-preview-typewriter-bg);
        }
        /* Jedna rodzina na wszystko — to jest cały motyw. */
        .markdown-body,
        .markdown-body h1, .markdown-body h2, .markdown-body h3,
        .markdown-body h4, .markdown-body h5, .markdown-body h6,
        .markdown-body pre, .markdown-body code, .markdown-body tt,
        .markdown-body table {
          font-family: "Spline Sans Mono", ui-monospace, SFMono-Regular, "SF Mono", Menlo, monospace;
        }
        .markdown-body {
          max-width: 700px;
          font-size: 0.96em;
          line-height: 1.72;
        }
        /* Hierarchia z wagi i światła, nie z rozmiaru: wyśrodkowane, ledwo większe. */
        .markdown-body h1, .markdown-body h2, .markdown-body h3,
        .markdown-body h4, .markdown-body h5, .markdown-body h6 {
          text-align: center;
          font-weight: 700;
          letter-spacing: 0;
          border-bottom: 0 !important;
          margin-top: 2.1em;
          margin-bottom: 1.05em;
        }
        .markdown-body h1 { font-size: 1.22em; }
        .markdown-body h2 { font-size: 1.12em; }
        .markdown-body h3 { font-size: 1.04em; }
        .markdown-body h4, .markdown-body h5, .markdown-body h6 { font-size: 1em; }
        /* Linki bez barwy — sam podkreślnik. */
        .markdown-body a {
          color: var(--vc-preview-text) !important;
          text-decoration: none;
          border-bottom: 1px solid #a8a8a8;
        }
        .markdown-body a:hover,
        .markdown-body a:active {
          text-decoration: none;
          border-bottom: 1px solid var(--vc-preview-text);
        }
        .markdown-body :not(pre) > code, .markdown-body tt {
          background: var(--vc-preview-code-bg) !important;
          color: var(--vc-preview-text) !important;
          padding: 1px 4px;
        }
        .markdown-body pre {
          background: #f3f3f3 !important;
          box-shadow: none;
          border-radius: 0;
        }
        /* Checkbox jako rysowany kwadrat. Stan „w trakcie” (`[~]`) rysuje blok
           bazowy z tokenu akcentu — tu wychodzi #1c1c1c, jak w makiecie 2a. */
        .markdown-body .task-list-item-checkbox {
          appearance: none;
          -webkit-appearance: none;
          width: 13px;
          height: 13px;
          border: 1.5px solid #a8a8a8;
          border-radius: 3px;
          background: transparent;
          vertical-align: -2px;
        }
        .markdown-body .task-list-item-checkbox:checked {
          background: var(--vc-preview-text);
          border-color: var(--vc-preview-text);
        }
        .markdown-body .task-list-item-checkbox:checked::after {
          content: "";
          display: block;
          width: 100%;
          height: 100%;
          background: #ffffff;
          clip-path: polygon(18% 52%, 40% 74%, 84% 26%, 92% 36%, 40% 88%, 10% 60%);
        }
        .markdown-body table {
          border: 0 !important;
          border-top: 1px solid var(--vc-preview-border) !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
          border-collapse: collapse;
          font-size: 0.94em;
        }
        .markdown-body thead th {
          background: transparent !important;
          border-bottom: 1px solid var(--vc-preview-border) !important;
          font-weight: 700;
          font-size: 0.8em;
          line-height: 1.35;
          color: var(--vc-preview-muted) !important;
        }
        .markdown-body table td, .markdown-body table th {
          border-left: 0 !important;
          border-right: 0 !important;
        }
        .markdown-body blockquote {
          border-left: 2px solid var(--vc-preview-text) !important;
          background: var(--vc-preview-row-alt);
          padding: 0.6em 0.9em;
          font-style: italic;
          color: #4a4a4a !important;
        }
        """
    }
  }

  static let mathBootstrapScript: String = """
    (function() {
      window.vcRenderMath = function() {
        const nodes = Array.from(document.querySelectorAll('[data-vc-math]'));
        if (!nodes.length) return;

        if (!window.katex || typeof window.katex.render !== 'function') {
          nodes.forEach(function(node) {
            node.setAttribute('title', 'KaTeX runtime unavailable');
          });
          return;
        }

        nodes.forEach(function(node) {
          const tex = node.getAttribute('data-vc-tex') || '';
          const displayMode = node.getAttribute('data-vc-math') === 'display';
          try {
            window.katex.render(tex, node, {
              displayMode: displayMode,
              throwOnError: false,
              strict: false
            });
          } catch (error) {
            node.classList.add('vc-math-error');
            node.setAttribute('title', error && error.message ? error.message : String(error));
          }
        });
      };
      window.vcRenderMath();
    })();
    """

  /// Renders the `.mermaid` blocks, dressed in the SKIN's colours.
  ///
  /// The palette used to come from `matchMedia('(prefers-color-scheme: dark)')`,
  /// which made the script a SECOND reader of the light/dark setting behind the
  /// stylesheet's back — and the two readers disagree exactly where it shows.
  /// A standalone HTML export carries its skin's CSS but nothing that pins the
  /// appearance, so Typewriter opened on a dark Mac drew a dark diagram box on
  /// its white sheet, and Graphite on a light Mac drew the mirror image. The
  /// in-app WebView hid it: `readingSurfaceAppearanceName` pins the appearance
  /// there, so both readers happened to agree.
  ///
  /// So the script stops asking the machine and reads the page instead — the
  /// `--vc-preview-*` tokens the skin block already defines, resolved by the
  /// engine that owns the cascade. One source of truth, and it keeps working for
  /// the adaptive skins for free: `default`/`raw` name no colour of their own,
  /// their tokens carry the `@media` branch, and so the diagram still follows
  /// the viewer — because the SHEET does.
  ///
  /// The mapping is the one the surrounding CSS already applies to `.mermaid`,
  /// so the SVG and its container cannot disagree: the container's background is
  /// the diagram surface, labels are forced to `--vc-preview-text` and edges to
  /// `--vc-preview-muted`, and node outlines join the edges on that same line
  /// colour rather than inventing a third value. The fallbacks are the base
  /// block's light values — unreachable while the stylesheet is present, and a
  /// degrade to the established GitHub surface rather than to Mermaid's own
  /// default if it ever is not.
  static let mermaidBootstrapScript: String = """
    (function() {
      const diagrams = Array.from(document.querySelectorAll('.mermaid'));
      if (!diagrams.length) return;

      function markFailed(el, message) {
        el.classList.add('vc-mermaid-error');
        el.setAttribute('role', 'img');
        el.setAttribute('aria-label', 'Invalid Mermaid diagram');
        el.setAttribute('data-vc-mermaid-error', String(message || 'Invalid Mermaid diagram'));
      }

      if (!window.mermaid) {
        diagrams.forEach(function(el) {
          markFailed(el, 'Mermaid runtime unavailable');
        });
        return;
      }

      const skinTokens = window.getComputedStyle(document.documentElement);
      function skinToken(name, fallback) {
        const value = skinTokens.getPropertyValue(name).trim();
        return value || fallback;
      }
      const themeVariables = {
        background: skinToken('--vc-preview-diagram-bg', '#ffffff'),
        primaryColor: skinToken('--vc-preview-code-bg', '#f6f8fa'),
        primaryTextColor: skinToken('--vc-preview-text', '#1f2328'),
        primaryBorderColor: skinToken('--vc-preview-muted', '#57606a'),
        lineColor: skinToken('--vc-preview-muted', '#57606a'),
        secondaryColor: skinToken('--vc-preview-row-alt', '#f6f8fa'),
        tertiaryColor: skinToken('--vc-preview-border', '#d0d7de')
      };

      try {
        window.mermaid.parseError = function(error) {
          console.warn('Mermaid parse error', error);
        };
        window.mermaid.initialize({
          startOnLoad: false,
          securityLevel: 'strict',
          suppressErrorRendering: true,
          theme: 'base',
          themeVariables: themeVariables
        });

        Promise.all(diagrams.map(function(el) {
          const source = el.textContent || '';
          return Promise.resolve(window.mermaid.parse(source, { suppressErrors: true }))
            .then(function(result) {
              if (result === false) {
                markFailed(el, 'Invalid Mermaid diagram');
                return null;
              }
              return el;
            })
            .catch(function(error) {
              markFailed(el, error && error.message ? error.message : error);
              return null;
            });
        })).then(function(results) {
          const validDiagrams = results.filter(Boolean);
          if (!validDiagrams.length) return;
          return window.mermaid.run({ nodes: validDiagrams, suppressErrors: true });
        }).catch(function(error) {
          diagrams.forEach(function(el) {
            if (!el.querySelector('svg')) {
              markFailed(el, error && error.message ? error.message : error);
            }
          });
        });
      } catch (error) {
        diagrams.forEach(function(el) {
          markFailed(el, error && error.message ? error.message : error);
        });
      }
    })();
    """

  private static func javaScriptStringLiteral(_ value: String) -> String {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: value,
        options: [.fragmentsAllowed]),
      let literal = String(data: data, encoding: .utf8)
    else {
      return "\"\""
    }
    return literal
  }

  private static func javaScriptJSONLiteral(_ value: Any) -> String {
    guard
      let data = try? JSONSerialization.data(withJSONObject: value, options: []),
      let literal = String(data: data, encoding: .utf8)
    else {
      return "{}"
    }
    return literal
  }

}

/// Pre-macOS-26 fallback ONLY: plumbs the measured titlebar height into the
/// CSS offset variable so the page start clears the chrome on systems without
/// the `obscuredContentInsets` pocket. On macOS 26+ the controller stays
/// silent — the OS pocket owns both the offset and the scrolled dissolve, and
/// the CSS variable keeps its 0px default (polarize L3). One offset owner per
/// OS generation, boundary explicit here.
@MainActor
final class PreviewTitlebarGlassController: NSObject {
  static let titlebarGlassHeightCSSVariable = "--vc-preview-titlebar-glass-height"

  /// Test seam: choreography tests force-engage the pre-26 path on any OS.
  var engagementOverride: Bool?
  private var isEngaged: Bool {
    if let engagementOverride { return engagementOverride }
    if #available(macOS 26.0, *) { return false }
    return true
  }

  static let windowChromeNotifications: [Notification.Name] = [
    NSWindow.didResizeNotification,
    NSWindow.didEndLiveResizeNotification,
    NSWindow.willEnterFullScreenNotification,
    NSWindow.didEnterFullScreenNotification,
    NSWindow.willExitFullScreenNotification,
    NSWindow.didExitFullScreenNotification,
    NSWindow.didChangeScreenNotification,
    NSWindow.didChangeBackingPropertiesNotification,
  ]

  var scriptEvaluator: ((String) -> Void)?
  var titlebarGlassHeightProvider: ((NSWindow?) -> CGFloat)?
  private weak var observedWindow: NSWindow?
  private var contentLayoutObservation: NSKeyValueObservation?
  private var pendingUpdate: DispatchWorkItem?
  private var pendingUpdateNeedsForce = false
  private var lastAppliedHeight: CGFloat?

  isolated deinit {
    invalidate()
  }

  static func titlebarGlassHeightScript(height: CGFloat) -> String {
    // `height` is an already-measured glass height; measurement happens once,
    // in `WindowChromeRecipe.titlebarGlassHeight` — the only owner of that
    // number. Here we only clamp to a whole non-negative CSS pixel.
    let pixelHeight = Int(ceil(max(0, height)))
    return """
      document.documentElement.style.setProperty('\(titlebarGlassHeightCSSVariable)', '\(pixelHeight)px');
      """
  }

  func invalidate() {
    pendingUpdate?.cancel()
    pendingUpdate = nil
    pendingUpdateNeedsForce = false
    contentLayoutObservation?.invalidate()
    contentLayoutObservation = nil
    if let observedWindow {
      for name in Self.windowChromeNotifications {
        NotificationCenter.default.removeObserver(self, name: name, object: observedWindow)
      }
    }
    observedWindow = nil
  }

  @discardableResult
  func attach(to nextWindow: NSWindow?) -> CGFloat {
    guard isEngaged else { return 0 }
    observeWindowIfNeeded(nextWindow)
    return apply(force: true)
  }

  func layoutDidChange() {
    scheduleUpdate()
  }

  func fullPageLoadDidStart() {
    lastAppliedHeight = nil
    scheduleUpdate(force: true)
  }

  @discardableResult
  func navigationDidFinish() -> CGFloat {
    apply(force: true)
  }

  @discardableResult
  func apply(force: Bool = false) -> CGFloat {
    guard isEngaged else { return 0 }
    let height =
      titlebarGlassHeightProvider?(observedWindow)
      ?? WindowChromeRecipe.titlebarGlassHeight(for: observedWindow)
    guard force || lastAppliedHeight != height else {
      return height
    }

    lastAppliedHeight = height
    scriptEvaluator?(Self.titlebarGlassHeightScript(height: height))
    return height
  }

  private func observeWindowIfNeeded(_ nextWindow: NSWindow?) {
    guard observedWindow !== nextWindow else { return }

    if let observedWindow {
      for name in Self.windowChromeNotifications {
        NotificationCenter.default.removeObserver(self, name: name, object: observedWindow)
      }
    }
    observedWindow = nextWindow

    guard let nextWindow else { return }

    for name in Self.windowChromeNotifications {
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(windowChromeGeometryDidChange(_:)),
        name: name,
        object: nextWindow)
    }

    // The resize/fullscreen notifications above never fire for the one chrome
    // change every document window goes through: SwiftUI attaches the toolbar
    // AFTER the preview joins the window, which shrinks `contentLayoutRect`
    // without resizing the full-bleed web view (so no layout pass either).
    // Without this observation the controller keeps the glass height it
    // measured mid-construction — the stale value that both parked the page
    // start a band below the editor's and painted the 7-9 underlay stripe.
    contentLayoutObservation?.invalidate()
    contentLayoutObservation = nextWindow.observe(\.contentLayoutRect) {
      @Sendable [weak self] _, _ in
      if Thread.isMainThread {
        MainActor.assumeIsolated { self?.scheduleUpdate() }
      } else {
        Task { @MainActor [weak self] in self?.scheduleUpdate() }
      }
    }
  }

  private func scheduleUpdate(force: Bool = false) {
    pendingUpdateNeedsForce = pendingUpdateNeedsForce || force
    pendingUpdate?.cancel()

    let workItem = DispatchWorkItem { [weak self] in
      guard let self else { return }
      let force = pendingUpdateNeedsForce
      pendingUpdateNeedsForce = false
      pendingUpdate = nil
      apply(force: force)
    }
    pendingUpdate = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: workItem)
  }

  @objc private func windowChromeGeometryDidChange(_ notification: Notification) {
    scheduleUpdate(force: true)
  }
}

private struct PreviewLoadIdentity: Equatable {
  let baseURL: URL?
  let sourceURL: URL?
  let refreshToken: Int
  /// Part of the identity so another buffer always gets a full page load: an
  /// in-place update swaps the body but leaves the root element, and with it
  /// the `data-vc-document` the page answers clicks with.
  let documentID: UUID?

  init(document: PreviewDocument) {
    baseURL = document.baseURL
    sourceURL = document.sourceURL
    refreshToken = document.refreshToken
    documentID = document.documentID
  }
}

// MARK: - PreviewSink conformance

extension PreviewWebView: PreviewSink {}

extension PreviewWebView: ScrollSyncPreviewTarget {
  func applyScrollSyncPosition(_ position: ScrollSyncPosition) {
    scrollToScrollSyncPosition(position)
  }
}

// MARK: - WKNavigationDelegate
// Opens activated http(s)/mailto links in the default browser, allows everything
// else (initial HTML load, JS-driven scrollIntoView, …), and reapplies native
// chrome measurements after full-page navigations replace the document root.

extension PreviewWebView: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
  ) {
    if navigationAction.navigationType == .linkActivated,
      let url = navigationAction.request.url
    {
      if let scheme = url.scheme?.lowercased(),
        ["http", "https", "mailto"].contains(scheme)
      {
        NSWorkspace.shared.open(url)
        decisionHandler(.cancel)
        return
      }
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !isInvalidated, !isRecoveryPaused, activeNavigation === navigation else { return }
    activeNavigation = nil
    let loadedDocument = navigationDocument
    navigationDocument = nil
    if isUnselectedTabWindow {
      if let document = lastDocument, document != loadedDocument {
        hasDeferredLoadWhileUnselected = true
      }
      return
    }
    titlebarGlassController.navigationDidFinish()
    if let loadedDocument {
      restoreSavedScrollIfNeeded(for: loadedDocument)
    }
    if let document = lastDocument, document != loadedDocument, !updateInFlight {
      updateLoadedPage(document)
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    handleNavigationFailure(navigation)
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationFailure(navigation)
  }

  private func handleNavigationFailure(_ navigation: WKNavigation?) {
    guard !isInvalidated, !isRecoveryPaused, activeNavigation === navigation else { return }
    activeNavigation = nil
    recoverPreview()
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    handleWebContentProcessTermination()
  }
}
