import AppKit
import SwiftUI

@MainActor
enum WindowChromeRecipe {
  static let documentTabbingIdentifier = "Pensieve.DocumentWindow"
  static let defaultContentSize = NSSize(width: 1180, height: 760)
  static let minimumContentSize = NSSize(width: 720, height: 480)
  /// Initial content width both window paths present at. `defaultContentSize`
  /// is the narrower geometry the recipe pins for resize/minimum purposes; the
  /// unified toolbar needs more room than that or its trailing groups (preview
  /// runtime + assistants) collapse into the overflow chevron and disappear
  /// from the accessibility tree. Factory windows and the scene-owned launcher
  /// must agree here, otherwise the cold frame a user (or `make ui-smoke`)
  /// meets depends on which path happened to build it.
  static let toolbarFittingContentWidth: CGFloat = 1300
  static let toolbarStyle: NSWindow.ToolbarStyle = .unified
  static let documentContentTopInset: CGFloat = 10
  static var previewContentTopInset: CGFloat { max(0, documentContentTopInset - 2) }
  static let documentStyleMask: NSWindow.StyleMask = [
    .titled,
    .closable,
    .miniaturizable,
    .resizable,
    .fullSizeContentView,
  ]

  static var defaultContentRect: NSRect {
    NSRect(
      x: 0,
      y: 0,
      width: defaultContentSize.width,
      height: defaultContentSize.height
    )
  }

  /// Content rect the factory hands `NSWindow(contentRect:)`, sized and
  /// centred so the FINAL window frame — the content rect grown by whatever
  /// titlebar/border `styleMask` contributes — still fits inside
  /// `visibleFrame`. The clamp is applied to the frame, not the bare content:
  /// capping only the content height lets the titlebar spill above the work
  /// area on a low screen. `documentStyleMask` uses `.fullSizeContentView`,
  /// where the titlebar overlays the content and the frame equals the content
  /// rect (chrome delta 0), so today this returns the same geometry as a plain
  /// content clamp; routing through `NSWindow.frameRect(forContentRect:)`
  /// keeps it correct-by-construction if the mask ever drops
  /// `.fullSizeContentView`. The `styleMask` parameter exists so the chrome
  /// accounting is unit-testable with a mask that actually adds a titlebar.
  @MainActor
  static func factoryInitialContentRect(
    in visibleFrame: NSRect,
    styleMask: NSWindow.StyleMask
  ) -> NSRect {
    let desiredContent = NSRect(
      x: 0,
      y: 0,
      width: toolbarFittingContentWidth,
      height: defaultContentSize.height
    )
    let desiredFrame = NSWindow.frameRect(forContentRect: desiredContent, styleMask: styleMask)
    let frameSize = NSSize(
      width: min(desiredFrame.width, visibleFrame.width),
      height: min(desiredFrame.height, visibleFrame.height)
    )
    let finalFrame = NSRect(
      x: visibleFrame.midX - frameSize.width / 2,
      y: visibleFrame.midY - frameSize.height / 2,
      width: frameSize.width,
      height: frameSize.height
    )
    return NSWindow.contentRect(forFrameRect: finalFrame, styleMask: styleMask)
  }

  @MainActor
  static func factoryInitialFrame(in visibleFrame: NSRect) -> NSRect {
    factoryInitialContentRect(in: visibleFrame, styleMask: documentStyleMask)
  }

  static func apply(to window: NSWindow, title: String) {
    window.isReleasedWhenClosed = false
    window.toolbarStyle = toolbarStyle
    window.tabbingMode = .preferred
    window.tabbingIdentifier = documentTabbingIdentifier
    window.title = title
    window.contentMinSize = minimumContentSize
  }

  /// Backing colour WebKit composites into the titlebar glass above the
  /// preview page (`WKWebView.underPageBackgroundColor`). Must be the same
  /// surface the editor pane reports for the active theme — `tokens.source` —
  /// or the glass strip reads a different tint on each side of the split
  /// divider: WebKit's default under-page colour is a light warm gray that
  /// glows through dark chrome as a lighter, sepia-tinted patch, and a fixed
  /// `textBackgroundColor` would light-up a dark theme's titlebar.
  ///
  /// This colour and the pre-macOS-26 fallback offset below are the ONLY
  /// chrome truths the preview consumes. The scrolled dissolve itself has one
  /// owner on both panes — the OS: AppKit's automatic content insets for the
  /// editor's scroll view, WebKit's auto-adopted `obscuredContentInsets`
  /// pocket for the preview (measured, polarize L3: the pocket renders the
  /// same scroll-edge ghosts as the editor band, 2–12/255 vs 3–11/255).
  static func titlebarGlassBackingColor(for theme: PensieveTheme) -> NSColor {
    theme.tokens.source.nsColor
  }

  /// Fill for the on-state chips of the toolbar's toggle groups (Rich Markdown,
  /// auto reload, scroll sync, autocomplete). The skin's
  /// `chromeAccent`, the same token table `titlebarGlassBackingColor` reads.
  static func toolbarChipBezelColor(for theme: PensieveTheme) -> NSColor {
    theme.tokens.chromeAccent.nsColor
  }

  /// The glyph AppKit draws over a custom `selectedSegmentBezelColor`.
  ///
  /// Not a colour this app sets — AppKit picks the contrasting content tint
  /// itself — but a measured fact the palette has to be chosen against, so it is
  /// written down where the legibility pin can read it. Measured on the running
  /// toolbar (staged probe app, both a warm sienna and a deep teal bezel): the
  /// selected segment's template image is drawn white.
  static let toolbarChipGlyphColor: NSColor = .white

  /// Every `NSSegmentedControl` the window's toolbar currently hosts.
  ///
  /// A SwiftUI `ControlGroup` in a toolbar is not a row of buttons: the bridge
  /// folds the whole group into ONE `NSSegmentedControl` (`SwiftUISegmentedControl`),
  /// one segment per child. The walk is scoped to `toolbar.items` — and their
  /// subitems, which is where the hosting views actually hang — rather than the
  /// titlebar view tree, so a per-pass assertion stays a handful of nodes.
  static func toolbarSegmentedControls(in window: NSWindow) -> [NSSegmentedControl] {
    var found: [NSSegmentedControl] = []

    func collect(from view: NSView) {
      if let segmented = view as? NSSegmentedControl { found.append(segmented) }
      for subview in view.subviews { collect(from: subview) }
    }

    for item in window.toolbar?.items ?? [] {
      if let view = item.view { collect(from: view) }
      if let group = item as? NSToolbarItemGroup {
        for subitem in group.subitems {
          if let view = subitem.view { collect(from: view) }
        }
      }
    }
    return found
  }

  /// A control whose segments toggle independently — a `ControlGroup` holding
  /// at least one `Toggle`. This is the discriminator that keeps the paint on
  /// the chips the request is about and off everything else in the toolbar: the
  /// segmented mode picker tracks `.selectOne`, a group of plain buttons tracks
  /// `.momentary`, and only a group containing toggles tracks `.selectAny`.
  static func isToggleChipGroup(_ control: NSSegmentedControl) -> Bool {
    control.trackingMode == .selectAny
  }

  /// Repaints the on-state chips of the toolbar's toggle groups from the skin,
  /// setting only what currently disagrees. Returns `true` when something had
  /// to be corrected.
  ///
  /// Why this lives on the AppKit side at all: the toggles are declared in
  /// SwiftUI (`EditorToolbelt`), but a toolbar `ControlGroup` is bridged into a
  /// native segmented control whose selected segment AppKit fills from
  /// `controlAccentColor`. That painter is downstream of every SwiftUI modifier
  /// on the toggle — measured on a staged probe app: a `.tint` on the toggle and
  /// a custom `ToggleStyle` are both dropped, and the chip stays system blue over
  /// a parchment or porcelain titlebar. `selectedSegmentBezelColor` is the one
  /// lever AppKit exposes for it.
  ///
  /// Why it is re-asserted on every pass rather than pinned once: SwiftUI resets
  /// the bezel colour whenever it rebuilds the toolbar — which a skin switch
  /// always does, since the appearance menu's label carries the skin name — so a
  /// one-shot pin would survive exactly until the switch that needs it.
  ///
  /// Why a plain compare-and-set is safe here, when the window appearance next
  /// door needs edge-triggering: this property DOES round-trip. Measured over 45
  /// consecutive passes on the probe — the first pass corrects, every pass after
  /// it reads back the value we wrote and corrects nothing — and the write does
  /// not re-drive the SwiftUI graph (the view body was evaluated once across all
  /// 45). So the never-converging loop `assertedAppearances` exists to prevent
  /// has no analogue on this path.
  @discardableResult
  static func assertToolbarChipTint(on window: NSWindow, for theme: PensieveTheme) -> Bool {
    let wanted = toolbarChipBezelColor(for: theme)
    var corrected = false

    for control in toolbarSegmentedControls(in: window) where isToggleChipGroup(control) {
      guard !colorsMatch(control.selectedSegmentBezelColor, wanted) else { continue }
      control.selectedSegmentBezelColor = wanted
      corrected = true
    }

    return corrected
  }

  // MARK: - Native tab bar

  /// Light or dark, with the vibrant variants folded onto the two answers that
  /// matter. `VibrantDark` and `DarkAqua` are the same SIDE — comparing raw
  /// names would call them a disagreement and rewrite a tab bar that was already
  /// right, taking its vibrancy with it.
  static func appearancePolarity(_ appearance: NSAppearance?) -> NSAppearance.Name? {
    appearance?.bestMatch(from: [.aqua, .darkAqua])
  }

  /// The side the whole window is on, as the tab bar has to agree with it.
  ///
  /// Taken from the SKIN first and from the window only for the adaptive skins,
  /// which name no appearance of their own. Skin-first is not a stylistic choice:
  /// a skin switch is one of the moments the tab bar is rebuilt, and during it
  /// `window.effectiveAppearance` can still be reporting the outgoing half — so
  /// reading the window there would pin the tab bar to the skin being left.
  static func tabBarPolarity(on window: NSWindow, for theme: PensieveTheme) -> NSAppearance.Name? {
    appearancePolarity(windowAppearance(for: theme))
      ?? appearancePolarity(window.effectiveAppearance)
  }

  /// The same side as `polarity`, keeping whatever vibrancy the view had chosen
  /// for itself. A glass node that picked `VibrantLight` is put back to
  /// `VibrantDark`, not to a flat `DarkAqua` that would drop the material.
  static func matchingAppearance(
    for polarity: NSAppearance.Name, preservingVibrancyOf current: NSAppearance?
  ) -> NSAppearance? {
    let vibrant = current?.name == .vibrantLight || current?.name == .vibrantDark
    switch polarity {
    case .darkAqua: return NSAppearance(named: vibrant ? .vibrantDark : .darkAqua)
    default: return NSAppearance(named: vibrant ? .vibrantLight : .aqua)
    }
  }

  /// Every view inside the window's NATIVE TAB BAR that carries an appearance of
  /// its OWN — the self-selectors, and the only nodes worth inspecting.
  ///
  /// The tab bar is not part of the toolbar. It is a separate
  /// `NSTitlebarAccessoryViewController` AppKit builds and owns, so
  /// `toolbarColorScheme` — the declaration `bdbb816` added to stop the toolbar
  /// platters reading the paper — provably does not reach it. Measured on a
  /// two-tab probe (window `darkAqua`, split dark|white content):
  ///
  ///   accessory[0] NSTitlebarAccessoryViewController (layout .bottom)
  ///     NSTabBar                              set=—            eff=VibrantDark
  ///       NSTabBarTrackView                   set=—            eff=VibrantDark
  ///         NSLessExpensiveSubduedGlassEffectView  set=VibrantDark  ← SET
  ///           …
  ///             NSTabButton                   set=—            eff=VibrantDark
  ///               NSGlassEffectView           set=—            eff=VibrantDark
  ///
  /// and declaring an appearance on the ACCESSORY VIEW does not reach the node
  /// that set its own: with the accessory declared `aqua`, `NSTabBar` and
  /// `NSTabBarTrackView` moved to `Aqua` while the glass view stayed on its own
  /// `VibrantDark`. An ancestor declaration is therefore not a fix here, which is
  /// the difference from the toolbar — there AppKit offered a supported lever,
  /// and for the tab bar it offers none.
  private static let tabBarClass: AnyClass? = NSClassFromString("NSTabBar")
  private static let tabBarLookupMaxDepth = 3
  private static let tabBarSelfSelectingMaxDepth = 5

  private static func isTabBarView(_ view: NSView) -> Bool {
    if let tabBarClass {
      return view.isKind(of: tabBarClass)
    }
    return String(describing: type(of: view)) == "NSTabBar"
  }

  private static func findTabBarView(in view: NSView, depth: Int = 0) -> NSView? {
    if isTabBarView(view) { return view }
    guard depth < tabBarLookupMaxDepth else { return nil }
    for subview in view.subviews {
      if let found = findTabBarView(in: subview, depth: depth + 1) {
        return found
      }
    }
    return nil
  }

  static func tabBarSelfSelectingViews(in window: NSWindow) -> [NSView] {
    guard window.styleMask.contains(.titled),
      window.tabGroup?.isTabBarVisible == true
    else { return [] }

    var found: [NSView] = []
    func collect(from view: NSView, depth: Int) {
      if view.appearance != nil { found.append(view) }
      guard depth < tabBarSelfSelectingMaxDepth else { return }
      for subview in view.subviews {
        collect(from: subview, depth: depth + 1)
      }
    }
    for controller in window.titlebarAccessoryViewControllers
    where controller.layoutAttribute == .bottom && !controller.view.isHidden {
      guard let tabBarView = findTabBarView(in: controller.view) else { continue }
      collect(from: tabBarView, depth: 0)
    }
    return found
  }

  private static func hostsTabBar(_ view: NSView) -> Bool {
    findTabBarView(in: view) != nil
  }

  // MARK: - Which affordance asked for a close

  /// Window-space rects of the titlebar accessories that host the native tab
  /// bar — the region every tab affordance lives in.
  ///
  /// Measured on a two-tab probe (macOS 27.0, 900×500 content window, native
  /// tab group): ONE accessory, `layoutAttribute == .bottom`, occupying
  /// `(0, 432, 900, 36)` — full width, directly under the toolbar — with each
  /// tab's "×" a 16×16 `NSButton` at the LEADING edge of its `NSTabButton`,
  /// at `(15, 446)` and `(455, 446)`. The same window's red close button
  /// measures `(9, 477, 14, 14)`. The two affordances occupy DISJOINT bands
  /// (tab bar y 432…468, traffic lights y 477…491) and cannot be confused by a
  /// hit test — which is what lets `closeGesture` tell them apart at all.
  ///
  /// Untitled helper windows are guarded because asking them for titlebar
  /// accessories raises an AppKit exception — the same guard
  /// `belowToolbarChromeHeight` wears. A hidden accessory is skipped: a tab bar
  /// that is not on screen cannot have been clicked.
  static func tabBarAccessoryFrames(in window: NSWindow) -> [NSRect] {
    guard window.styleMask.contains(.titled) else { return [] }
    return window.titlebarAccessoryViewControllers
      .filter { !$0.view.isHidden && hostsTabBar($0.view) }
      .map { $0.view.convert($0.view.bounds, to: nil) }
  }

  /// The decision itself, over plain geometry so it can be driven from a test
  /// without a live tab bar or a synthesized `NSEvent`.
  ///
  /// Only a CLICK inside the tab bar answers `.tab`. Everything else is
  /// `.unreadable`, including a click just outside it and a close with no click
  /// behind it at all — the fail-safe direction, since `.unreadable` keeps the
  /// behaviour this app had before the gesture was readable.
  static func closeGesture(
    clickLocationInWindow point: NSPoint?,
    tabBarFrames: [NSRect]
  ) -> WindowCloseGesture {
    guard let point else { return .unreadable }
    return tabBarFrames.contains { $0.contains(point) } ? .tab : .unreadable
  }

  /// Which affordance is asking `window` to close, read from the event AppKit
  /// is dispatching right now.
  ///
  /// Measured on the probe (macOS 27.0): a click injected through the app's own
  /// event queue is exactly what `NSApp.currentEvent` reports from inside the
  /// close primitive — a red-button click at `(16, 484)` arrives as
  /// `leftMouseUp locationInWindow=(16, 484) window=<the clicked window>`. The
  /// tab "×" fires on `leftMouseDown` and the red button on `leftMouseUp`, so
  /// both phases count; a keyboard `Shift+Cmd+W`, a programmatic close and a
  /// close during teardown all arrive with a non-mouse event or none, and stay
  /// `.unreadable`.
  ///
  /// `event.window === window` is deliberately strict. Measured on the same
  /// probe: closing a NON-SELECTED tab is driven from the tab bar hosted by the
  /// tab group's selected window, so the event's window is that HOST and not
  /// the window being closed. Accepting a group sibling's tab bar would widen
  /// the claim for no benefit — a window with siblings already resolves to
  /// `.tab` through the surviving-sibling heuristic — while a LONE tab, the
  /// case the gesture exists to settle, always hosts its own tab bar and passes
  /// this test.
  @MainActor
  static func closeGesture(closing window: NSWindow, event: NSEvent?) -> WindowCloseGesture {
    closeGesture(
      clickLocationInWindow: clickLocationInWindow(of: event, closing: window),
      tabBarFrames: tabBarAccessoryFrames(in: window))
  }

  static func clickLocationInWindow(of event: NSEvent?, closing window: NSWindow) -> NSPoint? {
    guard let event, event.window === window else { return nil }
    switch event.type {
    case .leftMouseDown, .leftMouseUp, .leftMouseDragged: return event.locationInWindow
    default: return nil
    }
  }

  /// Puts any tab-bar glass that has self-selected the WRONG SIDE back on the
  /// window's. Returns `true` when something had to be corrected.
  ///
  /// The reported symptom is a native tab pill positioned over the preview
  /// column rendering light/cream on a dark window while its neighbour over the
  /// editor column stays dark — the same defect `bdbb816` measured on the
  /// toolbar platters, on a surface that fix could not reach. It is TRANSIENT
  /// (both pills measured dark at 14:50, the right one light at 14:51:49),
  /// because the tab bar is rebuilt out from under any one-shot pin: measured on
  /// the probe, EVERY window in the group carries its own accessory, and
  /// selecting the other tab moves the populated tab bar to that window and
  /// hands it back a glass node with NO appearance of its own — free to
  /// self-select from whatever is composited beneath it.
  ///
  /// Only nodes that disagree in POLARITY are written, so a tab bar that is
  /// already on the right side is not touched at all and keeps its exact
  /// material. Measured on the probe: flipping the three glass nodes to
  /// `VibrantLight` costs ONE repair pass of three writes, and the next 19
  /// passes correct nothing — the write round-trips, so a compare-and-set
  /// converges here. That is what makes this safe to re-assert from a window
  /// update cycle, unlike `NSWindow.appearance` on a scene-owned window, which
  /// does not round-trip and whose per-pass rewrite is the 99% CPU start-up hang
  /// `assertedAppearances` exists to prevent. These are AppKit's own titlebar
  /// accessory views; no SwiftUI scene owns them and none writes an answer back.
  ///
  /// `tabBarViews` exists so the polarity rules can be driven against a known
  /// view shape. The POLARITY half is pinned through this seam; the DISCOVERY
  /// half (`tabBarSelfSelectingViews`) is not, and saying so is the honest
  /// state: `18ef85f` retired the end-to-end pin that drove the real walk,
  /// because building a native tab group inside the unit-test process can
  /// publish a WindowServer surface even from a hidden, offscreen fixture. The
  /// walk's gate — `window.tabGroup?.isTabBarVisible` — has no headless
  /// equivalent, so its non-empty case is covered by isolated UI smoke or not
  /// at all.
  @discardableResult
  static func assertTabBarAppearance(
    on window: NSWindow, for theme: PensieveTheme, tabBarViews: [NSView]? = nil
  ) -> Bool {
    guard let polarity = tabBarPolarity(on: window, for: theme) else { return false }
    var corrected = false

    for view in tabBarViews ?? tabBarSelfSelectingViews(in: window) {
      guard appearancePolarity(view.appearance) != polarity else { continue }
      guard
        let wanted = matchingAppearance(for: polarity, preservingVibrancyOf: view.appearance),
        view.appearance?.name != wanted.name
      else { continue }
      view.appearance = wanted
      corrected = true
    }

    return corrected
  }

  /// The window appearance a skin demands: its fixed light/dark, or `nil` for
  /// the adaptive skins, which follow the system setting.
  static func windowAppearance(for theme: PensieveTheme) -> NSAppearance? {
    theme.appearanceName.map { NSAppearance(named: $0) } ?? nil
  }

  /// The appearance the READING SURFACE wants — the preview WebView and the
  /// exported sheet. Identical to `windowAppearance` for every skin except a
  /// PAIRED one, whose window follows the system while its paper stays white on
  /// both sides. Derived from the theme rather than re-deciding here, so the two
  /// answers cannot drift.
  static func readingSurfaceAppearance(for theme: PensieveTheme) -> NSAppearance? {
    theme.readingSurfaceAppearanceName.map { NSAppearance(named: $0) } ?? nil
  }

  /// The appearance to render an EXPORT under. A paired skin exports its light
  /// half from a dark machine too: the page is paper, and paper is white.
  static func exportAppearance(for theme: PensieveTheme) -> NSAppearance? {
    theme.exportAppearanceName.map { NSAppearance(named: $0) } ?? nil
  }

  /// The same demand expressed at the SwiftUI level, which is the ONLY level a
  /// scene-owned window respects — see `pensieveSkinAppearance`. Derived from
  /// `windowAppearance` rather than from the token table a second time, so the
  /// AppKit and SwiftUI answers cannot drift apart.
  static func preferredColorScheme(for theme: PensieveTheme) -> ColorScheme? {
    switch theme.appearanceName {
    case .some(.darkAqua): return .dark
    case .some: return .light
    case .none: return nil
    }
  }

  /// Everything a skin DECLARES to SwiftUI about a window's chrome: the scheme
  /// for the window, and the scheme for its toolbar. Two fields, ONE decision —
  /// see `SkinChrome`.
  static func skinChrome(for theme: PensieveTheme) -> SkinChrome {
    let scheme = preferredColorScheme(for: theme)
    return SkinChrome(window: scheme, toolbar: scheme)
  }

  /// The window scheme and the TOOLBAR scheme, together, because leaving the
  /// second one unstated is not a neutral default — it is a hand-off.
  ///
  /// On macOS 26 a toolbar is glass, and each `NSToolbarPlatterView` picks its
  /// OWN appearance from the luminance of the content composited beneath it
  /// unless the toolbar states a scheme. A window can therefore be `.darkAqua`
  /// from top to bottom and still hand individual pills a light appearance —
  /// which is exactly what this app does to itself, because a PAIRED skin pins
  /// its reading surface white in BOTH halves (`readingSurfaceAppearanceName`).
  /// The white sheet sits under the trailing half of the toolbar, so AppKit
  /// dresses the pills over it for a light background.
  ///
  /// Measured on an isolated probe (own bundle id, own support dir, typewriter,
  /// system dark, one document open in split mode, window 1300 wide with the
  /// editor/preview divider at x=764):
  ///
  ///   * WITHOUT a declared toolbar scheme — window `darkAqua`, `NSTitlebarView`
  ///     and `NSToolbarView` `VibrantDark`, and then every platter from x=913
  ///     rightwards (plus the clipped-items `»` indicator at x=1252) carrying an
  ///     EXPLICITLY SET `VibrantLight`. Every platter whose centre falls over the
  ///     preview column, and no other. That is the reported symptom: dark
  ///     titlebar, dark leading families, white trailing pills.
  ///   * WITH it — the same window, the same document, every platter
  ///     `DarkAqua`, none carrying an appearance of its own.
  ///
  /// The launcher window has no preview and reproduced nothing, which is why the
  /// bug looked like it came and went with the document rather than with a
  /// commit: it is not a regression from the live-flip fix, and the same mix is
  /// visible in probe captures taken on the code before it.
  ///
  /// Stating the scheme is the supported way out and is idempotent — unlike
  /// writing appearances onto the platters ourselves, which would re-enter the
  /// never-converging write loop `assertedAppearances` exists to prevent.
  struct SkinChrome: Equatable {
    /// `nil` means "follow the system", which is what the adaptive skins want.
    let window: ColorScheme?
    /// Always the SAME answer as `window`. A skin that declares its window dark
    /// and leaves its toolbar to guess is the defect above, spelled out.
    let toolbar: ColorScheme?
  }

  /// The appearance we last WROTE to a window, keyed weakly by that window so an
  /// entry disappears with the window it describes.
  ///
  /// This bookkeeping exists because `NSWindow.appearance` is not a property this
  /// app can read its own writes back from. Measured on the running app (release
  /// build, instrumented `assertWindowChrome`, 1.27 MB restored draft, parchment):
  /// the assignment lands — reading `window.appearance` immediately afterwards
  /// returns the value we set — and by the time the NEXT update pass runs, the
  /// same window (one identity, 125 consecutive passes) reports `appearance ==
  /// nil` and `effectiveAppearance == darkAqua` again. The document windows are
  /// SwiftUI's `AppKitWindow`: the scene owns their appearance and puts its own
  /// answer back after anyone else writes.
  ///
  /// A compare-and-set against that read-back therefore never converges. Every
  /// pass sees the same mismatch and writes again, each write re-drives the
  /// SwiftUI graph into another full `updateNSView`, and that pass writes again —
  /// an unbounded update loop whose every cycle pays the document-sized editor
  /// hot path. That is the reported hang: main thread pinned at 99% CPU with the
  /// window stuck at 0×0, only for a big document (each cycle costs ~140 ms at
  /// 1.27 MB) crossed with a skin that demands a FIXED appearance (the adaptive
  /// skins want `nil`, which is what the window reports anyway, so they never
  /// write and never spin). Measured against the same rig: never writing the
  /// appearance settles at 0% CPU, writing it exactly once settles at 0% CPU,
  /// writing it per pass burns 99%.
  ///
  /// So the appearance is asserted on OUR intent — the value we last wrote for
  /// this window — instead of on a read-back that is not ours to trust. The
  /// healing property `c454889` and `da7954a` exist for is kept by the backing
  /// colour, which DOES round-trip faithfully and which the same external resets
  /// take out: see `assertWindowChrome`.
  @MainActor private static let assertedAppearances =
    NSMapTable<NSWindow, AssertedAppearance>.weakToStrongObjects()

  /// Boxed `NSAppearance.Name?` — `NSMapTable` stores objects, and "this window
  /// was asserted, and what it wanted was the adaptive `nil`" has to be
  /// representable as distinct from "this window was never asserted".
  private final class AssertedAppearance {
    let name: NSAppearance.Name?
    init(_ name: NSAppearance.Name?) { self.name = name }
  }

  /// Re-asserts the window's chrome (appearance + titlebar backing) for a skin,
  /// setting ONLY what currently disagrees. Returns `true` when something
  /// actually had to be corrected.
  ///
  /// This is an INVARIANT re-asserted on every update pass, not a one-shot pin,
  /// and that distinction is still the whole point. A single pin guarded on
  /// "skin changed" loses permanently to any external reset: AppKit re-bridges
  /// the hosting view's toolbar into the window when toolbar CONTENT changes
  /// (the theme picker's label carries the skin name, so every switch
  /// re-bridges), and a tab-group reshuffle re-parents windows — either can hand
  /// the window back a default chrome after we pinned it, with no further skin
  /// change coming to trigger a re-pin.
  ///
  /// What the two halves compare against differs, because only one of them can
  /// be read back honestly:
  ///
  ///   * `backgroundColor` round-trips (measured: a steady pass reports it equal
  ///     to the wanted backing), so it stays a plain compare-and-set — the real
  ///     level-triggered invariant, idempotent in a steady state.
  ///   * `appearance` does NOT round-trip on a SwiftUI-owned window (see
  ///     `assertedAppearances`), so re-deriving "does it disagree?" from the
  ///     window would spin forever. It is edge-triggered on the value we last
  ///     wrote for this window instead: a skin change, a first assert, and a
  ///     window we have never asserted all still write.
  ///
  /// The appearance is ALSO rewritten whenever the backing had to be corrected.
  /// That is what keeps the healing property: an external reset does not take
  /// the appearance alone — it hands the window back a default chrome, backing
  /// included — so the property we CAN read back is the detector for the one we
  /// cannot. It is the same clobber shape the regression tests model (they reset
  /// appearance and backing together, because that is what a re-bridge and a
  /// re-parent do), and the same one the original report described: the titlebar
  /// strip, which is the backing colour, stayed on the previous skin.
  @discardableResult
  static func assertWindowChrome(on window: NSWindow, for theme: PensieveTheme) -> Bool {
    // Editor/preview subviews can be re-parented during sheet animation and
    // native-tab reshuffles. Their theme belongs to the document root; never
    // repaint presentation chrome (sheet, panel, child or elevated surface)
    // merely because a descendant temporarily reports that host as `window`.
    guard DocumentWindowOwnership.isRootSurface(window) else { return false }
    var corrected = false

    let wantedBacking = titlebarGlassBackingColor(for: theme)
    let backingDisagrees = !colorsMatch(window.backgroundColor, wantedBacking)

    let wantedAppearance = windowAppearance(for: theme)
    let asserted = assertedAppearances.object(forKey: window)
    if asserted == nil || asserted?.name != wantedAppearance?.name || backingDisagrees {
      window.appearance = wantedAppearance
      assertedAppearances.setObject(AssertedAppearance(wantedAppearance?.name), forKey: window)
      corrected = true
    }

    if backingDisagrees {
      window.backgroundColor = wantedBacking
      corrected = true
    }

    // The titlebar's TRANSPARENCY is chrome too, and it is the precondition the
    // preview's OS-owned top inset hangs on — see
    // `assertOpaqueTitlebarForWebContentInsets`. Skin-independent, so it does
    // not ride the appearance edge trigger above; it round-trips, so a plain
    // compare-and-set converges here.
    if assertOpaqueTitlebarForWebContentInsets(on: window) {
      corrected = true
    }

    // Ensure scene-owned launcher windows match factory windows: unified
    // toolbar, no hard full-width titlebar separator line cutting across the
    // sidebar, and full-height edge-to-edge sidebar layout behind the traffic
    // lights.
    if assertFullHeightSidebarChrome(on: window) {
      corrected = true
    }

    // The toolbar's on-state chips are chrome too, and they are lost to the same
    // external resets this method exists to heal (a toolbar re-bridge hands the
    // segmented control back its default accent fill).
    if assertToolbarChipTint(on: window, for: theme) {
      corrected = true
    }

    // The native tab bar is chrome too, and it is the one surface the SwiftUI
    // scheme declaration cannot reach at all — see `assertTabBarAppearance`.
    if assertTabBarAppearance(on: window, for: theme) {
      corrected = true
    }

    return corrected
  }

  /// Whether the window is already dressed in the half the skin resolves to
  /// RIGHT NOW — i.e. whether `assertWindowChrome` has caught up with the skin.
  ///
  /// For every skin but a paired one this is permanently true outside a skin
  /// switch: the half is a function of the enum, and the enum is what both
  /// sides read. A PAIRED skin is the case that separates them. Its half is a
  /// function of the system light/dark setting, which can move without any
  /// SwiftUI pass behind it, so between the flip and the next assert the window
  /// is recorded on one half while `windowAppearance(for:)` already answers with
  /// the other. That gap is the whole defect this predicate exists to close.
  ///
  /// It is read from `assertedAppearances` — our own intent — and not from the
  /// window, for the reason that table exists at all: `NSWindow.appearance` does
  /// not round-trip on a scene-owned window, so the window cannot be asked which
  /// half it is on.
  ///
  /// A window `assertWindowChrome` has never reached answers TRUE. There is no
  /// half of ours for it to be behind, and a first-ever repair (the launcher's
  /// toggle chips, before its first chrome pass lands) must not be suppressed by
  /// a rule about a flip that has not happened.
  static func isAssertedToTheSkinsHalf(_ window: NSWindow, for theme: PensieveTheme) -> Bool {
    guard let asserted = assertedAppearances.object(forKey: window) else { return true }
    return asserted.name == windowAppearance(for: theme)?.name
  }

  /// The repair AppKit's own rebuilds need BETWEEN SwiftUI passes: the toolbar's
  /// chip tint and the native tab bar, and nothing that decides which half the
  /// window is on.
  ///
  /// Both surfaces are rebuilt by AppKit without a SwiftUI pass behind them (a
  /// toolbar re-bridge, a tab selection), which is why they are re-asserted from
  /// the window's own update cycle at all — see `WindowChromeSink`. Both also
  /// derive their answer from the SKIN, and for a paired skin the skin's answer
  /// moves the instant the system setting does. Left ungated, the first
  /// `didUpdate` after a live flip therefore paints the tab bar and the chips in
  /// the NEW half while the titlebar, the sidebar and the traffic lights are
  /// still in the old one: the two-tone window the operator photographed, with
  /// the boundary landing on the split divider.
  ///
  /// So this trigger may only ever repair a window INTO the half it already
  /// has. `didUpdate` is a cheap gate here, not a chrome rebuild: polarity
  /// mismatch returns before any chip or tab-bar walk, and an already-correct
  /// surface is a compare-and-set no-op. It never calls
  /// `ToolbarOverflowController.repairClobberedBridge` / `apply(_:to:)` — that
  /// overflow rebuild is gated on the same notification in
  /// `ToolbarOverflowController.handleWindowDidUpdate`, which skips both when
  /// the authored form is still on the group. `assertWindowChrome` stays the
  /// single writer of the half — it is the one that moves a window across, and
  /// it is deliberately kept off this notification (a per-update
  /// `NSWindow.appearance` write is the 99% CPU start-up hang
  /// `assertedAppearances` exists to prevent). A flip reaches the windows
  /// through `ThemeManager`'s sweep instead, one edge per flip.
  @discardableResult
  static func assertBetweenPassChrome(
    on window: NSWindow, for theme: PensieveTheme, tabBarViews: [NSView]? = nil
  ) -> Bool {
    guard isAssertedToTheSkinsHalf(window, for: theme) else { return false }
    var corrected = assertToolbarChipTint(on: window, for: theme)
    if assertTabBarAppearance(on: window, for: theme, tabBarViews: tabBarViews) {
      corrected = true
    }
    return corrected
  }

  /// Re-asserts the chrome of every document window among `windows`.
  ///
  /// The system light/dark setting is the one input to a paired skin's half that
  /// changes with NO SwiftUI pass guaranteed behind it. A window that is not
  /// re-evaluated keeps the half it was last dressed in — indefinitely, for a
  /// background tab that nobody focuses — so the flip needs a sweep of its own
  /// rather than a per-window repair riding some other trigger.
  ///
  /// EDGE-triggered: one sweep per flip, driven from `ThemeManager`'s
  /// system-appearance observation. That is what keeps it clear of the write
  /// loop `7908bfd` fixed, which came from asserting the appearance on a
  /// PER-PASS trigger the window itself posted. Nothing here writes
  /// `NSApp.appearance`, so the sweep cannot re-drive the observation that
  /// started it.
  @MainActor
  static func assertDocumentWindowChrome(among windows: [NSWindow], for theme: PensieveTheme) {
    for window in windows where DocumentWindowOwnership.isDocumentHost(window) {
      assertWindowChrome(on: window, for: theme)
    }
  }

  // MARK: - The pocket's precondition

  /// True where WebKit's automatic `obscuredContentInsets` pocket — the ONE
  /// owner of the preview's top offset (see `PreviewWebView`) — exists at all.
  /// Before macOS 26 there is no pocket and `PreviewTitlebarGlassController`
  /// plumbs the measured glass height as a CSS offset instead, so nothing below
  /// applies there.
  static var webContentInsetsOwnedByOS: Bool {
    if #available(macOS 26.0, *) { return true }
    return false
  }

  /// Whether this window's chrome SUPPRESSES that adoption.
  ///
  /// WebKit only adopts the pocket for a full-size-content window whose
  /// titlebar is not declared transparent; a transparent titlebar means "the
  /// app lays out its own chrome band", so WebKit hands the offset back and
  /// pins the insets at zero.
  static func suppressesAutomaticWebContentInsets(
    styleMask: NSWindow.StyleMask, titlebarAppearsTransparent: Bool
  ) -> Bool {
    styleMask.contains(.fullSizeContentView) && titlebarAppearsTransparent
  }

  /// Puts a window back into the shape where the OS owns the preview's top
  /// inset. Returns `true` when something had to be corrected.
  ///
  /// The two window paths did NOT agree here, and only one of them said so out
  /// loud. An AppKit `DocumentWindow` keeps `NSWindow`'s default opaque
  /// titlebar; the SwiftUI scene-owned launcher — the FIRST window of every
  /// session, and the one restoration loads the recovered document into —
  /// arrives with `titlebarAppearsTransparent = true`, which SwiftUI sets for
  /// its own chrome. Measured on a staged build (macOS 26.6, instrumented
  /// preview sink, `tiny.md` opened into the launcher):
  ///
  ///   * factory `DocumentWindow`, `transparentTitlebar=false`: pocket top
  ///     0 pt at attach, **88 pt one quarter-second later** — adopted, matching
  ///     `frameH − contentLayoutRect.height`.
  ///   * scene `AppKitWindow` (`pensieve.launcher-AppWindow-1`),
  ///     `transparentTitlebar=true`: pocket top **0 pt forever**, while the
  ///     same window measured a 52 pt (80 pt with a tab bar) chrome band. The
  ///     document's first heading sat under the toolbar with no way to scroll
  ///     to it, permanently — the preview never recomputes on its own.
  ///   * the same launcher window with this correction applied: pocket top
  ///     **52 pt one tick after the write**, page start at the glass line, and
  ///     the write ROUND-TRIPS (read back `false`, still `false` 24 passes
  ///     later — SwiftUI does not put its answer back the way it does for
  ///     `NSWindow.appearance`, so this is a plain compare-and-set with no
  ///     write loop).
  ///
  /// This is deliberately the ROOT-CAUSE TRIGGER and not a compensating offset:
  /// with the precondition restored the pocket owns the band again, including
  /// its own re-measurement when a tab bar appears or disappears (52 ↔ 80) and
  /// the scroll-edge dissolve the CSS imitation could never match. Re-asserted
  /// from `assertWindowChrome` for the same reason everything else there is:
  /// a toolbar re-bridge or a tab-group re-parent can hand the window back a
  /// default chrome, and only a level-triggered invariant survives that.
  ///
  /// Only the editor's `NSScrollView` half was ever healthy on the launcher:
  /// AppKit's `automaticallyAdjustsContentInsets` carries no such precondition,
  /// which is why the defect looked preview-specific rather than window-shaped.
  @discardableResult
  static func assertOpaqueTitlebarForWebContentInsets(
    on window: NSWindow,
    osOwnsWebContentInsets: Bool = webContentInsetsOwnedByOS
  ) -> Bool {
    guard osOwnsWebContentInsets else { return false }
    guard
      suppressesAutomaticWebContentInsets(
        styleMask: window.styleMask,
        titlebarAppearsTransparent: window.titlebarAppearsTransparent)
    else { return false }
    window.titlebarAppearsTransparent = false
    return true
  }

  /// Keeps scene-owned launcher windows (`WindowGroup` `AppKitWindow`) aligned
  /// with factory-built `DocumentWindow`s: full-size content mask, unified
  /// toolbar, no full-width separator cutting across the sidebar top edge,
  /// flat sidebar toggle button matching the toolbelt, and
  /// `allowsFullHeightLayout` on the sidebar split item so the sidebar runs
  /// edge-to-edge top to bottom.
  @discardableResult
  static func assertFullHeightSidebarChrome(on window: NSWindow) -> Bool {
    var corrected = false
    if !window.styleMask.contains(.fullSizeContentView) {
      window.styleMask.insert(.fullSizeContentView)
      corrected = true
    }
    if window.toolbarStyle != toolbarStyle {
      window.toolbarStyle = toolbarStyle
      corrected = true
    }
    if window.titlebarSeparatorStyle != .none {
      window.titlebarSeparatorStyle = .none
      corrected = true
    }
    if let rootVC = window.contentViewController {
      var stack: [NSViewController] = [rootVC]
      while let vc = stack.popLast() {
        if let splitVC = vc as? NSSplitViewController,
          let sidebarItem = splitVC.splitViewItems.first,
          !sidebarItem.allowsFullHeightLayout
        {
          sidebarItem.allowsFullHeightLayout = true
          corrected = true
        }
        stack.append(contentsOf: vc.children)
      }
    }
    for item in window.toolbar?.items ?? []
    where item.itemIdentifier.rawValue == "com.apple.SwiftUI.navigationSplitView.toggleSidebar" {
      if item.isBordered {
        item.isBordered = false
        corrected = true
      }
    }
    return corrected
  }

  /// sRGB component comparison. `NSColor ==` is unreliable across colour spaces
  /// and for the catalog/dynamic colours the adaptive skins use, so a plain
  /// equality check would report a permanent mismatch and re-set the backing on
  /// every pass.
  ///
  /// Internal, not private: the preview sink re-asserts its own view-level chrome
  /// (the WebView's under-page backing) on every pass and needs the SAME
  /// comparison, for the same reason — two different comparisons would be two
  /// different definitions of "already correct".
  ///
  /// The tolerance is one 8-bit channel step, not half of one, because
  /// `WKWebView` round-trips `underPageBackgroundColor` through an 8-bit
  /// surface. Measured: setting sRGB `(0.101, 0.1037, 0.1099)` reads back as
  /// `(0.101961, 0.101961, 0.109804)` — a worst case of `0.5/255 ≈ 0.00196`,
  /// which OVERSHOOTS a `1/512 ≈ 0.00195` tolerance. Today's fixed skins are
  /// built from hex, so their components are already 8-bit exact and round-trip
  /// unchanged; any token that was not would make the preview's compare fail
  /// forever and re-set the backing on every single pass — the same never-
  /// converging invariant that made the window appearance spin, on the same hot
  /// path. One channel step is still far finer than any real colour difference,
  /// so an external clobber (a system window background, WebKit's default warm
  /// gray) is nowhere near being mistaken for "already correct".
  static func colorsMatch(_ lhs: NSColor?, _ rhs: NSColor) -> Bool {
    guard let lhs else { return false }
    if lhs == rhs { return true }
    guard
      let left = lhs.usingColorSpace(.sRGB),
      let right = rhs.usingColorSpace(.sRGB)
    else { return false }
    let tolerance = 1.0 / 255.0
    return abs(left.redComponent - right.redComponent) < tolerance
      && abs(left.greenComponent - right.greenComponent) < tolerance
      && abs(left.blueComponent - right.blueComponent) < tolerance
      && abs(left.alphaComponent - right.alphaComponent) < tolerance
  }

  static func titlebarGlassHeight(frameHeight: CGFloat, contentLayoutHeight: CGFloat) -> CGFloat {
    ceil(max(0, frameHeight - contentLayoutHeight))
  }

  static func titlebarGlassHeight(for window: NSWindow?) -> CGFloat {
    guard let window else { return 0 }
    return titlebarGlassHeight(
      frameHeight: window.frame.height,
      contentLayoutHeight: window.contentLayoutRect.height)
  }

  /// Height of the chrome AppKit lays out below the toolbar. In a managed
  /// document window this is the native tab bar, represented as a bottom
  /// titlebar accessory.
  ///
  /// SwiftUI's split-view sidebar budgets for the toolbar but not for this
  /// additional strip. Without an explicit inset its first row is painted
  /// beneath the full-width titlebar background whenever the tab bar appears.
  /// Read the public accessory geometry instead of inferring a gap from the
  /// SwiftUI layout; the latter changes after applying the inset and would
  /// oscillate. Untitled helper windows are guarded because asking them for
  /// titlebar accessories raises an AppKit exception.
  static func belowToolbarChromeHeight(in window: NSWindow?) -> CGFloat {
    guard let window, window.styleMask.contains(.titled) else { return 0 }
    return window.titlebarAccessoryViewControllers
      .filter { $0.layoutAttribute == .bottom && !$0.view.isHidden }
      .reduce(0) { $0 + max(0, $1.view.frame.height) }
  }

  /// Sidebar top inset needed to clear any full-width chrome below the toolbar.
  ///
  /// On pre-macOS-26 layouts a native tab bar spans the full window width across
  /// the sidebar column, so the sidebar must skip `belowToolbarChromeHeight`.
  /// On macOS 26+ (linked against the Tahoe SDK) `NavigationSplitView` renders a
  /// full-height floating sidebar capsule and AppKit scopes the native tab bar to
  /// the detail column only, so adding `belowToolbarChromeHeight` to the sidebar
  /// creates a dead 36 pt gap under the traffic lights.
  static func sidebarBelowToolbarInset(
    in window: NSWindow?,
    floatingSidebarClearsTabBar: Bool = webContentInsetsOwnedByOS
  ) -> CGFloat {
    guard !floatingSidebarClearsTabBar else { return 0 }
    return belowToolbarChromeHeight(in: window)
  }

  static func contentLayoutRect(in view: NSView) -> NSRect? {
    guard let window = view.window else { return nil }
    return view.convert(window.contentLayoutRect, from: nil)
  }

  static func chromeClippedVisibleRect(for view: NSView, fallback visible: NSRect) -> NSRect {
    guard let content = contentLayoutRect(in: view) else { return visible }
    let clipped = visible.intersection(content)
    return clipped.isEmpty ? visible : clipped
  }

  /// True when `window` belongs to a multi-window `NSWindowTabGroup` and is not
  /// the currently selected tab. Unselected background tabs do not display
  /// their toolbar, tab-bar accessory, or preview on screen, so per-update
  /// chrome walks and active WebKit layer-tree display links must skip them.
  static func isUnselectedTabWindow(_ window: NSWindow?) -> Bool {
    guard let window,
      let tabGroup = window.tabGroup,
      tabGroup.windows.count > 1,
      let selectedWindow = tabGroup.selectedWindow
    else {
      return false
    }
    return selectedWindow !== window
  }
}

extension View {
  /// Declares the skin's fixed light/dark for the window hosting this root.
  ///
  /// This is the half of the chrome that `assertWindowChrome` provably CANNOT
  /// deliver, and it is why a light skin used to render a split window: parchment
  /// pane, dark sidebar and traffic lights. The editor and preview paint every
  /// pixel they own from the token table, so they look right whatever the window
  /// appearance says; the sidebar is a system material and the titlebar widgets
  /// are AppKit's, so they follow `effectiveAppearance` — and on a SwiftUI
  /// scene-owned window that stays the SYSTEM appearance no matter what AppKit
  /// writes.
  ///
  /// Measured on a probe app (two windows, same SwiftUI root, dark system, the
  /// shipping edge-triggered assert running on every update pass):
  ///
  ///   * `NSWindow` + `NSHostingView` (the factory tab path) keeps the written
  ///     appearance — `appearance=aqua`, 15/15 passes.
  ///   * the `WindowGroup` scene's own window (the launcher — which is the window
  ///     restoration loads the recovered document into, so it is the FIRST thing
  ///     an operator sees on a cold start) reports `appearance=nil`,
  ///     `effective=darkAqua` on every one of those same passes. The scene owns
  ///     that property and puts its own answer back.
  ///
  /// Re-asserting harder is not the fix — that is exactly the never-converging
  /// write loop `assertedAppearances` exists to prevent (the 99% CPU start-up
  /// hang). Declaring the value where SwiftUI already owns it is: with this
  /// modifier the same probe reports `appearance=aqua` on BOTH windows, follows a
  /// live skin switch in one pass, and returns to the system appearance for the
  /// adaptive skins (`nil`) — with no write loop, because a declared value is
  /// idempotent by construction.
  ///
  /// `assertWindowChrome` stays: it owns the titlebar backing colour, the chip
  /// tint, and the recomposite kick a live skin switch needs on the layer-backed
  /// editor pane. The two agree by construction — both read
  /// `PensieveTheme.appearanceName`.
  ///
  /// The manager is OBSERVED by the modifier itself rather than by the root that
  /// applies it. A skin switch has to rebuild whatever declares the appearance,
  /// and the roots that host document windows hold their `ThemeManager` to hand
  /// it down through `.environmentObject` — reading `.skin` off a plain stored
  /// property there would repaint the panes on a switch and leave the sidebar and
  /// titlebar on the previous skin. Owning the observation here means applying
  /// the modifier is the whole contract; the caller cannot get it half right.
  ///
  /// It declares the TOOLBAR's scheme alongside the window's, from the one
  /// `SkinChrome` value, because on macOS 26 a toolbar left unstated resolves
  /// its glass per pill against whatever is composited under it — see
  /// `SkinChrome` for the measurement.
  func pensieveSkinAppearance(_ themeManager: ThemeManager) -> some View {
    modifier(SkinAppearanceModifier(themeManager: themeManager))
  }
}

private struct SkinAppearanceModifier: ViewModifier {
  @ObservedObject var themeManager: ThemeManager

  func body(content: Content) -> some View {
    let chrome = WindowChromeRecipe.skinChrome(for: themeManager.skin)
    return
      content
      .preferredColorScheme(chrome.window)
      .toolbarColorScheme(chrome.toolbar, for: .windowToolbar)
      .toolbarBackground(.hidden, for: .windowToolbar)
      // The AppKit half of the same contract. Declared here rather than left to
      // the editor because the editor is not a thing every window has — see
      // `WindowChromeSink`.
      .background(WindowChromeSink(theme: themeManager.skin))
  }
}

/// Runs the window-chrome pass for the window hosting this root.
///
/// A hidden zero-size view rather than a lifecycle hook, for the same reasons
/// `ToolbarOverflowSink` is one: the pass needs a WINDOW, and it has to run
/// again after every toolbar re-bridge.
///
/// Why it exists at all — two measured gaps, one mechanism:
///
///   * `assertWindowChrome` had exactly two production callers: the editor's
///     representable and the preview's WebView. A window that hosts NEITHER
///     never received the pass at all, so its toggle chips kept AppKit's
///     `controlAccentColor` fill. That is not a hypothetical window — it is the
///     launcher / empty-workspace window, which is what an operator meets on a
///     cold start and what "New Window" gives her.
///   * On a window that DOES host an editor the pass runs, and still loses.
///     Measured on `ToolbarBridgeRig` (typewriter, wanted `#6e6e6e`): after a
///     skin switch the chip bezel reads `nil` at +50 ms, +350 ms and +1.35 s.
///     The re-bridge the switch itself causes — the appearance picker's label
///     carries the skin name, so switching skins always rebuilds the toolbar —
///     lands AFTER the editor's pass and takes the bezel with it, and WAITING
///     NEVER RESTORES IT: only the next unrelated SwiftUI pass repaints. So the
///     chips were right up until the operator picked a skin, which is the first
///     moment they are supposed to be visible at all.
///
/// The adaptive skins hid both halves for as long as they were the default:
/// their `chromeAccent` IS `controlAccentColor`, so an unpainted chip and a
/// correctly painted one are the same pixels. The report reads "it breaks after
/// switching to Typewriter" for exactly that reason.
///
/// Hence three triggers, and none of them a repaint storm:
///
///   * the SwiftUI pass, which covers a skin change (the modifier observes the
///     manager) and every rebuild of the root;
///   * one runloop turn later, which is where both the first toolbar build and
///     the skin switch's re-bridge land;
///   * every window update cycle — the same `NSWindow.didUpdateNotification`
///     `ToolbarOverflowController` watches. Overflow's observer is a cheap
///     already-authored gate and does not call `repairClobberedBridge` /
///     `apply(_:to:)` when the form is still ours; this sink's observer is the
///     matching cheap gate for chip tint and tab-bar polarity.
///
/// The update-cycle trigger deliberately re-asserts the CHIP TINT and the TAB
/// BAR ONLY, not the whole chrome. Both round-trip faithfully — measured, 45
/// consecutive passes for `selectedSegmentBezelColor` and 19 for the tab bar's
/// glass, correcting once and staying silent after — so a per-update
/// compare-and-set converges, and neither write re-drives the SwiftUI graph.
/// Both are also the two surfaces AppKit rebuilds BETWEEN SwiftUI passes (a
/// toolbar re-bridge, a tab selection), which is exactly what a pass-driven
/// trigger cannot catch.
///
/// The window appearance is the opposite case and stays off this trigger: it
/// does not round-trip on a scene-owned window, and driving that off a
/// notification the window itself posts is how a write loop becomes the 99% CPU
/// start-up hang `assertedAppearances` exists to prevent. The appearance and the
/// titlebar backing therefore stay on the bounded SwiftUI passes, exactly where
/// the editor already drives them.
///
/// That split leaves ONE rule to state, and it is what the update trigger goes
/// through `assertBetweenPassChrome` for: this trigger may repair a window only
/// into the half it ALREADY has. Both surfaces read their side from the skin,
/// and a paired skin's side moves the moment the system setting does — so
/// ungated, the first `didUpdate` after a live flip would paint the tab bar and
/// the chips in the new half a full run-loop turn before anything moved the
/// window across. `assertWindowChrome` is the only writer of the half; a system
/// flip reaches the windows through `ThemeManager`'s sweep, one edge per flip.
struct WindowChromeSink: NSViewRepresentable {
  let theme: PensieveTheme

  /// Holds the window observation across SwiftUI passes. A representable is a
  /// value type, so the live theme is copied in on every `configure` and read
  /// back out by a notification that fires between passes.
  @MainActor
  final class Coordinator {
    @MainActor
    private struct TabStructuralState: Equatable {
      let isTabBarVisible: Bool
      let windowCount: Int
      let selectedWindowID: ObjectIdentifier?
      let toolbarItemCount: Int

      init(window: NSWindow) {
        let tabGroup = window.tabGroup
        self.isTabBarVisible = tabGroup?.isTabBarVisible ?? false
        self.windowCount = tabGroup?.windows.count ?? 0
        self.selectedWindowID = tabGroup?.selectedWindow.map(ObjectIdentifier.init)
        self.toolbarItemCount = window.toolbar?.items.count ?? 0
      }
    }

    var theme: PensieveTheme = .default
    private weak var window: NSWindow?
    private var observer: NSObjectProtocol?
    private var pendingPostPassTask: Task<Void, Never>?
    private var pendingBetweenPassTask: Task<Void, Never>?
    private var lastBetweenPassRunAt: ContinuousClock.Instant?
    private var betweenPassRepairQueued = false
    private var consecutiveBetweenPassCorrections = 0
    private var lastTabStructuralState: TabStructuralState?
    private var lastAssertedWindowID: ObjectIdentifier?
    private var lastAssertedTheme: PensieveTheme?

    private let betweenPassInitialDelay: Duration
    private let betweenPassCooldown: Duration
    private let unconvergedBackoffCooldown: Duration
    private let betweenPassRepair: @MainActor (NSWindow, PensieveTheme) -> Bool
    private let fullChromeAssert: @MainActor (NSWindow, PensieveTheme) -> Bool

    init(
      betweenPassInitialDelay: Duration = .milliseconds(20),
      betweenPassCooldown: Duration = .milliseconds(150),
      unconvergedBackoffCooldown: Duration = .seconds(1),
      betweenPassRepair: @escaping @MainActor (NSWindow, PensieveTheme) -> Bool = {
        window, theme in
        WindowChromeRecipe.assertBetweenPassChrome(on: window, for: theme)
      },
      fullChromeAssert: @escaping @MainActor (NSWindow, PensieveTheme) -> Bool = {
        window, theme in
        WindowChromeRecipe.assertWindowChrome(on: window, for: theme)
      }
    ) {
      self.betweenPassInitialDelay = betweenPassInitialDelay
      self.betweenPassCooldown = betweenPassCooldown
      self.unconvergedBackoffCooldown = unconvergedBackoffCooldown
      self.betweenPassRepair = betweenPassRepair
      self.fullChromeAssert = fullChromeAssert
    }

    func observe(_ candidate: NSWindow?) {
      let window = candidate.flatMap {
        DocumentWindowOwnership.isRootSurface($0) ? $0 : nil
      }
      guard self.window !== window else { return }
      if let observer { NotificationCenter.default.removeObserver(observer) }
      observer = nil
      cancelPendingPasses()
      lastBetweenPassRunAt = nil
      betweenPassRepairQueued = false
      consecutiveBetweenPassCorrections = 0
      lastTabStructuralState = nil
      self.window = window
      guard let window else { return }
      observer = NotificationCenter.default.addObserver(
        forName: NSWindow.didUpdateNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.handleWindowDidUpdate()
        }
      }
    }

    func handleWindowDidUpdate() {
      guard let window else { return }
      guard !WindowChromeRecipe.isUnselectedTabWindow(window) else { return }
      // Cheap polarity gate before scheduling the chip/tab walk. A window still on
      // the outgoing half after a live flip must not be painted from this
      // notification — `assertBetweenPassChrome` repeats the same guard,
      // and this keeps `didUpdate` from even scheduling a repair.
      guard WindowChromeRecipe.isAssertedToTheSkinsHalf(window, for: theme) else {
        return
      }
      scheduleCoalescedBetweenPassRepair(for: window)
    }

    private func scheduleCoalescedBetweenPassRepair(for window: NSWindow) {
      let structuralState = TabStructuralState(window: window)
      if structuralState != lastTabStructuralState {
        lastTabStructuralState = structuralState
        consecutiveBetweenPassCorrections = 0
      }

      // Coalesce bursts of `NSWindow.didUpdateNotification` (cursor blink, typing,
      // scroll, hover) into at most one pending check per cooldown window instead
      // of walking the toolbar and tab bar view hierarchy on every cycle.
      betweenPassRepairQueued = true
      guard pendingBetweenPassTask == nil else { return }
      armBetweenPassRepair()
    }

    private func currentBetweenPassCooldown() -> Duration {
      consecutiveBetweenPassCorrections >= 2 ? unconvergedBackoffCooldown : betweenPassCooldown
    }

    private func remainingBetweenPassDelay() -> Duration {
      let cooldown = currentBetweenPassCooldown()
      guard let lastRun = lastBetweenPassRunAt else { return betweenPassInitialDelay }
      let elapsed = lastRun.duration(to: ContinuousClock.now)
      if elapsed >= cooldown { return betweenPassInitialDelay }
      return max(betweenPassInitialDelay, cooldown - elapsed)
    }

    private func armBetweenPassRepair() {
      let delay = remainingBetweenPassDelay()
      pendingBetweenPassTask = Task { @MainActor [weak self] in
        if delay > .zero {
          try? await Task.sleep(for: delay)
        }
        guard let self, !Task.isCancelled else { return }
        // Re-check at wake. Schedule-time delay is not enough: a repair that
        // landed while this task was sleeping must still honour the cooldown
        // instead of re-entering immediately.
        if let lastRun = self.lastBetweenPassRunAt,
          lastRun.duration(to: ContinuousClock.now) < self.currentBetweenPassCooldown()
        {
          self.pendingBetweenPassTask = nil
          self.armBetweenPassRepair()
          return
        }
        guard self.betweenPassRepairQueued else {
          self.pendingBetweenPassTask = nil
          return
        }
        guard let window = self.window else {
          self.pendingBetweenPassTask = nil
          return
        }
        guard !WindowChromeRecipe.isUnselectedTabWindow(window) else {
          self.pendingBetweenPassTask = nil
          return
        }
        guard WindowChromeRecipe.isAssertedToTheSkinsHalf(window, for: self.theme) else {
          self.pendingBetweenPassTask = nil
          return
        }
        self.betweenPassRepairQueued = false
        self.lastBetweenPassRunAt = ContinuousClock.now
        let corrected = self.betweenPassRepair(window, self.theme)
        self.consecutiveBetweenPassCorrections =
          corrected ? self.consecutiveBetweenPassCorrections + 1 : 0
        self.pendingBetweenPassTask = nil
        if self.betweenPassRepairQueued {
          self.armBetweenPassRepair()
        }
      }
    }

    func configurePass(for candidate: NSWindow?, theme: PensieveTheme) {
      let previousWindow = window
      let previousTheme = self.theme
      self.theme = theme
      observe(candidate)
      guard let window else { return }
      let windowID = ObjectIdentifier(window)
      let needsPass =
        previousWindow !== window || previousTheme != theme || lastAssertedWindowID != windowID
        || lastAssertedTheme != theme
      guard needsPass else { return }
      assertChromeAndSchedulePostPass()
    }

    func assertChromeAndSchedulePostPass() {
      assertChrome()
      pendingPostPassTask?.cancel()
      pendingPostPassTask = Task { @MainActor [weak self] in
        await Task.yield()
        guard let self, !Task.isCancelled else { return }
        self.pendingPostPassTask = nil
        self.assertChrome()
      }
    }

    func assertChrome() {
      guard let window else { return }
      lastAssertedWindowID = ObjectIdentifier(window)
      lastAssertedTheme = theme
      _ = fullChromeAssert(window, theme)
    }

    private func cancelPendingPasses() {
      pendingPostPassTask?.cancel()
      pendingPostPassTask = nil
      pendingBetweenPassTask?.cancel()
      pendingBetweenPassTask = nil
      betweenPassRepairQueued = false
    }

    isolated deinit {
      if let observer { NotificationCenter.default.removeObserver(observer) }
      pendingPostPassTask?.cancel()
      pendingBetweenPassTask?.cancel()
    }
  }

  /// A plain `NSView` plus a dispatch is a timing heuristic: a window that
  /// arrives later than that turn, with no further SwiftUI update behind it,
  /// would never be asserted. `viewDidMoveToWindow()` is AppKit's guaranteed
  /// signal that the window slot changed — the same belt `DocumentWindowAccessor`
  /// wears.
  final class SinkView: NSView {
    var onWindowChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onWindowChanged?()
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = SinkView(frame: .zero)
    view.isHidden = true
    configure(view, coordinator: context.coordinator)
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    guard let view = nsView as? SinkView else { return }
    configure(view, coordinator: context.coordinator)
  }

  private func configure(_ view: SinkView, coordinator: Coordinator) {
    // Reinstalled on every pass so the callback closes over THIS pass's theme.
    let currentTheme = theme
    view.onWindowChanged = { [weak view] in
      guard let view else { return }
      coordinator.configurePass(for: view.window, theme: currentTheme)
    }
    coordinator.configurePass(for: view.window, theme: currentTheme)
  }
}

/// Reports the hosting window's below-toolbar chrome height to SwiftUI.
///
/// The native tab bar can appear or disappear between SwiftUI body passes, so
/// the sink follows the same `NSWindow.didUpdateNotification` boundary as the
/// other AppKit-authored chrome repairs. It only publishes changed values,
/// keeping an idle window converged instead of feeding its own layout updates.
struct SidebarChromeInsetSink: NSViewRepresentable {
  let onChange: (CGFloat) -> Void

  @MainActor
  final class Coordinator {
    var onChange: (CGFloat) -> Void = { _ in }
    private var reported: CGFloat?
    private weak var window: NSWindow?
    private var observer: NSObjectProtocol?

    func observe(_ candidate: NSWindow?) {
      let window = candidate.flatMap {
        DocumentWindowOwnership.isRootSurface($0) ? $0 : nil
      }
      if self.window !== window {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        self.window = window
        if let window {
          observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: window, queue: .main
          ) { [weak self] _ in
            MainActor.assumeIsolated {
              guard let self, !WindowChromeRecipe.isUnselectedTabWindow(self.window) else { return }
              self.report()
            }
          }
        }
      }
      report()
    }

    func report() {
      let height = WindowChromeRecipe.sidebarBelowToolbarInset(in: window)
      guard reported != height else { return }
      reported = height
      onChange(height)
    }

    isolated deinit {
      if let observer { NotificationCenter.default.removeObserver(observer) }
    }
  }

  final class SinkView: NSView {
    var onWindowChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onWindowChanged?()
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = SinkView(frame: .zero)
    view.isHidden = true
    configure(view, coordinator: context.coordinator)
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    guard let view = nsView as? SinkView else { return }
    configure(view, coordinator: context.coordinator)
  }

  private func configure(_ view: SinkView, coordinator: Coordinator) {
    coordinator.onChange = onChange
    view.onWindowChanged = { [weak view] in coordinator.observe(view?.window) }
    coordinator.observe(view.window)
  }
}

private struct SidebarChromeInsetModifier: ViewModifier {
  @State private var inset: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .safeAreaInset(edge: .top, spacing: 0) {
        Color.clear.frame(height: inset)
      }
      .background(SidebarChromeInsetSink { inset = $0 })
  }
}

extension View {
  /// Keeps the sidebar's first row clear of a native tab strip. The inset is
  /// zero for an untabbed window, so the normal launcher layout is unchanged.
  func pensieveSidebarChromeInset() -> some View {
    modifier(SidebarChromeInsetModifier())
  }
}

extension Scene {
  func pensieveDocumentWindowChrome() -> some Scene {
    self
      .windowStyle(.titleBar)
      .windowToolbarStyle(.unified(showsTitle: true))
      .defaultSize(
        width: WindowChromeRecipe.toolbarFittingContentWidth,
        height: WindowChromeRecipe.defaultContentSize.height
      )
      .windowResizability(.contentMinSize)
  }
}
