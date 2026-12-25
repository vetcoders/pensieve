import AppKit
import SwiftUI

/// Generic Ask chrome. The transcript, optional document-edit approval, and
/// composer are slots the assembly view fills with whichever transport owns
/// the turn. This view does not create a session or subscribe to a stream.
///
/// In docked mode, it is placed in the owner window's detail view above the
/// status bar. In floating mode, it lives inside the native AppKit panel (`TaflaPanel`).
///
/// Narrow panels put scope/provider/readiness on a second compact row; the
/// title and surface buttons retain their width instead of wrapping or clipping.
struct AskSurface<Transcript: View, Approval: View, Composer: View, HeaderControls: View>: View {
  @Binding var presentation: AskPresentationState
  var dockOwnerSize: CGSize? = nil
  var approvalHeight: CGFloat = 0
  @ViewBuilder var headerControls: (Bool) -> HeaderControls
  @ViewBuilder var transcript: () -> Transcript
  @ViewBuilder var approval: () -> Approval
  @ViewBuilder var composer: () -> Composer
  @EnvironmentObject private var themeManager: ThemeManager
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  @State private var dockDragStart: CGFloat?

  init(
    presentation: Binding<AskPresentationState>,
    dockOwnerSize: CGSize? = nil,
    approvalHeight: CGFloat = 0,
    @ViewBuilder headerControls: @escaping (Bool) -> HeaderControls,
    @ViewBuilder transcript: @escaping () -> Transcript,
    @ViewBuilder approval: @escaping () -> Approval,
    @ViewBuilder composer: @escaping () -> Composer
  ) {
    self._presentation = presentation
    self.dockOwnerSize = dockOwnerSize
    self.approvalHeight = approvalHeight
    self.headerControls = headerControls
    self.transcript = transcript
    self.approval = approval
    self.composer = composer
  }

  init(
    presentation: Binding<AskPresentationState>,
    dockOwnerSize: CGSize? = nil,
    @ViewBuilder headerControls: @escaping (Bool) -> HeaderControls,
    @ViewBuilder transcript: @escaping () -> Transcript,
    @ViewBuilder composer: @escaping () -> Composer
  ) where Approval == EmptyView {
    self.init(
      presentation: presentation,
      dockOwnerSize: dockOwnerSize,
      approvalHeight: 0,
      headerControls: headerControls,
      transcript: transcript,
      approval: { EmptyView() },
      composer: composer)
  }

  var body: some View {
    GeometryReader { proxy in
      let content = proxy.size
      let layout = AskSurfaceLayout.allocateHosted(
        content: content,
        presentation: presentation,
        approvalHeight: approvalHeight)
      let tokens = themeManager.skin.tokens
      let shellRole: AskChromeRole =
        presentation.mode == .floating ? .floatingShell : .dockShell
      let shellMaterial = AskChromeMaterial.resolve(
        majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        reduceTransparency: reduceTransparency,
        role: shellRole)
      let palette = AskSurfacePalette.resolve(tokens: tokens, material: shellMaterial)
      let resizeBounds = presentation.mode == .docked ? (dockOwnerSize ?? content) : content
      panel(layout: layout, content: resizeBounds, palette: palette, material: shellMaterial)
        .frame(width: max(layout.askRegion.width, 0), height: max(layout.askRegion.height, 0))
        .opacity(presentation.mode == .hidden ? 0 : 1)
        .allowsHitTesting(presentation.mode != .hidden && layout.askRegion.height > 1)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityIdentifier("pensieve.askSurface")
  }

  private func panel(
    layout: AskSurfaceAllocation,
    content: CGSize,
    palette: AskSurfacePalette,
    material: AskChromeMaterial
  ) -> some View {
    let shape = RoundedRectangle(
      cornerRadius: presentation.mode == .floating ? 14 : 0, style: .continuous)
    return VStack(spacing: 0) {
      grip(layout: layout, content: content, palette: palette)
      chrome(layout: layout, content: content, palette: palette)
      if presentation.isExpanded {
        transcript()
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .layoutPriority(1)
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("pensieve.askSurface.transcript")
      }
      if layout.approval.height > 0 {
        approval()
          .frame(maxWidth: .infinity, alignment: .topLeading)
          .frame(height: max(layout.approval.height, 0))
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("pensieve.askSurface.approval")
      }
      composer()
        .padding(.top, 6)
        .padding(.bottom, presentation.mode == .floating ? 14 : 8)
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .frame(maxHeight: max(layout.composer.height, 0))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pensieve.askSurface.composer")
      if !presentation.isExpanded {
        Spacer(minLength: 0)
      }
    }
    .foregroundStyle(Color(nsColor: palette.text))
    .tint(Color(nsColor: themeManager.skin.tokens.legibleAccent))
    .background { shellBackground(material: material, shape: shape, palette: palette) }
    .clipShape(shape)
    .accessibilityElement(children: .contain)
    .accessibilityAdjustableAction { direction in
      let delta: CGFloat = direction == .increment ? 24 : -24
      update { state in
        if state.mode == .docked {
          let bounds = dockOwnerSize ?? content
          state.resizeDock(to: state.preferredDockHeight + delta, in: bounds)
        } else if state.mode == .floating {
          state.preferredFloatSize.width = max(
            AskSurfaceLayout.minimumPanelWidth, state.preferredFloatSize.width + delta)
          state.preferredFloatSize.height = max(
            AskSurfaceLayout.minimumPanelHeight, state.preferredFloatSize.height + delta)
        }
      }
    }
  }

  @ViewBuilder
  private func grip(
    layout: AskSurfaceAllocation, content: CGSize, palette: AskSurfacePalette
  ) -> some View {
    if presentation.mode == .floating {
      ZStack {
        WindowDragHandle()
        Image(systemName: AskSurfaceSymbol.grip)
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(Color(nsColor: palette.muted))
      }
      .frame(maxWidth: .infinity)
      .frame(height: max(layout.grip.height, 0))
      .accessibilityIdentifier("pensieve.askSurface.grip")
      .accessibilityLabel("Move Ask")
      .help("Drag to move Ask window")
    } else {
      Image(systemName: AskSurfaceSymbol.grip)
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(Color(nsColor: palette.muted))
        .frame(maxWidth: .infinity)
        .frame(height: max(layout.grip.height, 0))
        .contentShape(Rectangle())
        .gesture(dockGripDrag(content: content))
        .accessibilityIdentifier("pensieve.askSurface.grip")
        .accessibilityLabel("Resize Ask")
        .help("Drag to resize Ask")
    }
  }

  private func chrome(
    layout: AskSurfaceAllocation, content: CGSize, palette: AskSurfacePalette
  ) -> some View {
    let compact = AskSurfaceLayout.usesCompactHeader(width: layout.chrome.width)
    return VStack(spacing: 4) {
      HStack(spacing: 8) {
        if presentation.mode == .floating {
          Text("Ask")
            .font(palette.headingFont)
            .foregroundStyle(Color(nsColor: palette.text))
            .fixedSize()
            .background(WindowDragHandle())
        } else {
          Text("Ask")
            .font(palette.headingFont)
            .foregroundStyle(Color(nsColor: palette.text))
            .fixedSize()
        }
        if !compact { headerControls(false) }
        Spacer(minLength: 0)
        chromeButtons(content: content, palette: palette)
          .fixedSize()
      }
      if compact {
        HStack(spacing: 8) {
          headerControls(true)
          Spacer(minLength: 0)
        }
      }
    }
    .padding(.horizontal, 12)
    .frame(height: max(layout.chrome.height, 0))
  }

  private func chromeButtons(content: CGSize, palette: AskSurfacePalette) -> some View {
    HStack(spacing: 4) {
      if presentation.mode == .floating {
        alwaysOnTopButton(palette: palette)
      }
      expandButton(content: content, palette: palette)
      presentationButton(content: content, palette: palette)
      hideButton(palette: palette)
    }
    .buttonStyle(.plain)
  }

  private func alwaysOnTopButton(palette: AskSurfacePalette) -> some View {
    let aot = presentation.isAlwaysOnTop
    return Button {
      update { state in
        state.isAlwaysOnTop.toggle()
      }
    } label: {
      Image(
        systemName: aot ? AskSurfaceSymbol.alwaysOnTopActive : AskSurfaceSymbol.alwaysOnTopInactive
      )
      .frame(width: 25, height: 25)
      .contentShape(Rectangle())
    }
    .foregroundStyle(Color(nsColor: palette.text))
    .accessibilityIdentifier("pensieve.askSurface.alwaysOnTop")
    .accessibilityLabel(aot ? "Disable Always on Top" : "Enable Always on Top")
    .help(
      aot
        ? "Keep Ask on top of other windows (active)"
        : "Keep Ask on top of other windows (inactive)")
  }

  private func expandButton(content: CGSize, palette: AskSurfacePalette) -> some View {
    let expanded = presentation.isExpanded
    let bounds = dockOwnerSize ?? content
    return Button {
      update { state in
        _ = state.apply(expanded ? .collapse : .expand, content: bounds)
      }
    } label: {
      Image(systemName: expanded ? AskSurfaceSymbol.collapse : AskSurfaceSymbol.expand)
        .frame(width: 25, height: 25)
        .contentShape(Rectangle())
    }
    .foregroundStyle(Color(nsColor: palette.text))
    .accessibilityIdentifier("pensieve.askSurface.expand")
    .accessibilityLabel(expanded ? "Collapse transcript" : "Expand transcript")
    .help(expanded ? "Collapse the transcript" : "Expand the transcript")
  }

  private func presentationButton(content: CGSize, palette: AskSurfacePalette) -> some View {
    let floating = presentation.mode == .floating
    let bounds = dockOwnerSize ?? content
    return Button {
      update { state in
        _ = state.apply(floating ? .dock : .float, content: bounds)
      }
    } label: {
      Image(systemName: floating ? AskSurfaceSymbol.dock : AskSurfaceSymbol.float)
        .frame(width: 25, height: 25)
        .contentShape(Rectangle())
    }
    .foregroundStyle(Color(nsColor: palette.text))
    .accessibilityIdentifier("pensieve.askSurface.presentation")
    .accessibilityLabel(floating ? "Dock Ask" : "Float Ask")
    .help(floating ? "Dock Ask in the window" : "Float Ask in a native panel")
  }

  private func hideButton(palette: AskSurfacePalette) -> some View {
    Button {
      update { state in
        _ = state.apply(.hide, content: .zero)
      }
    } label: {
      Image(systemName: AskSurfaceSymbol.hide)
        .frame(width: 25, height: 25)
        .contentShape(Rectangle())
    }
    .foregroundStyle(Color(nsColor: palette.text))
    .accessibilityIdentifier("pensieve.askSurface.hide")
    .accessibilityLabel("Hide Ask")
    .help("Hide Ask. The current reply keeps running.")
  }

  @ViewBuilder
  private func shellBackground(
    material: AskChromeMaterial, shape: RoundedRectangle, palette: AskSurfacePalette
  ) -> some View {
    switch material {
    case .solidTheme, .plain:
      shape.fill(Color(nsColor: palette.background))
    case .systemMaterial, .liquidGlass:
      TaflaSurfaceBackground(
        theme: themeManager.skin,
        cornerRadius: presentation.mode == .floating ? 14 : 0
      )
    }
  }

  private func dockGripDrag(content: CGSize) -> some Gesture {
    DragGesture(minimumDistance: 1)
      .onChanged { value in
        let bounds = dockOwnerSize ?? content
        let start =
          dockDragStart
          ?? AskSurfaceLayout.displayedDockHeight(
            presentation: presentation, content: bounds, approvalHeight: approvalHeight)
        if dockDragStart == nil { dockDragStart = start }
        update { state in
          AskPointerRoute.apply(
            .dockResize,
            to: &state,
            content: bounds,
            dockStart: start,
            translation: value.translation)
        }
      }
      .onEnded { _ in
        dockDragStart = nil
      }
  }

  private func update(_ body: (inout AskPresentationState) -> Void) {
    var copy = presentation
    body(&copy)
    presentation = copy
  }
}

/// Ink and type taken from `ThemeTokens`. Solid backing is the source token,
/// which is the surface the rest of the chrome already measures contrast on.
struct AskSurfacePalette: Equatable {
  var text: NSColor
  var muted: NSColor
  var background: NSColor
  var headingFamily: String
  var headingSize: CGFloat
  var material: AskChromeMaterial

  var headingFont: Font {
    if headingFamily.isEmpty {
      return .system(size: headingSize, weight: .semibold)
    }
    return .custom(headingFamily, size: headingSize).weight(.semibold)
  }

  static func resolve(tokens: ThemeTokens, material: AskChromeMaterial) -> AskSurfacePalette {
    AskSurfacePalette(
      text: tokens.text.nsColor,
      muted: tokens.muted.nsColor,
      background: tokens.source.nsColor,
      headingFamily: tokens.previewHeadingFamily,
      headingSize: 12,
      material: material)
  }
}

/// Initiates native macOS window dragging on mouse down.
struct WindowDragHandle: NSViewRepresentable, Equatable {
  func makeNSView(context: Context) -> WindowDragHandleView {
    WindowDragHandleView()
  }

  func updateNSView(_ nsView: WindowDragHandleView, context: Context) {}

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }
}

final class WindowDragHandleView: NSView {
  override func mouseDown(with event: NSEvent) {
    window?.performDrag(with: event)
  }
}
