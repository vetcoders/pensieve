import CoreGraphics

/// Geometry for the Ask dock and the native floating panel.
///
/// In docked mode, content size is the owner window's content size. The dock
/// sits above the status bar (26 pt) and is clamped so the editor floor stays
/// at least 160 pt.
///
/// In floating mode, allocation applies to the native panel's own window
/// bounds independently of the editor or status bar.
enum AskSurfaceLayout {
  /// `EditorStatusBar` uses a fixed 26 pt frame.
  static let statusBarHeight: CGFloat = 26
  static let gripHeight: CGFloat = 10
  static let chromeHeight: CGFloat = 36
  static let compactChromeHeight: CGFloat = 62
  static let compactHeaderWidth: CGFloat = 680

  static func usesCompactHeader(width: CGFloat) -> Bool { width < compactHeaderWidth }

  /// Composer grows naturally with its draft from a sleek single-line floor up
  /// to the 112 pt design cap; it is never taller than `composerMaxHeight`.
  static let composerMinHeight: CGFloat = 48
  static let composerMaxHeight: CGFloat = 112
  /// Dedicated document-edit approval band placed above the composer, outside
  /// `composerMaxHeight`, so diff preview + Decline / Allow once never clip.
  static let approvalMinHeight: CGFloat = 136
  static let approvalMaxHeight: CGFloat = 240
  static let approvalTranscriptReserve: CGFloat = 72
  static let expandedTranscriptFloor: CGFloat = 240
  static let editorFloorAtMinimum: CGFloat = 160
  static let minimumContentHeight: CGFloat = 480
  static let minimumPanelWidth: CGFloat = 360
  static let minimumPanelHeight: CGFloat = 260
  static let defaultPanelSize = CGSize(width: 640, height: 520)
  static let controlSide: CGFloat = 28
  static let referenceContent = CGSize(width: 900, height: 700)

  /// Grip, header, and the composer cap. The transcript is the slack above this.
  static var collapsedDockHeight: CGFloat {
    gripHeight + chromeHeight + composerMaxHeight
  }

  /// Collapsed floating-panel height for a given panel width, honoring compact
  /// two-row chrome and an active edit approval when present.
  static func collapsedPanelHeight(
    width: CGFloat,
    approvalHeight: CGFloat = 0,
    composerHeight: CGFloat? = nil
  ) -> CGFloat {
    let chromeH = usesCompactHeader(width: width) ? compactChromeHeight : chromeHeight
    let composerH = resolvedComposerHeight(composerHeight)
    let approvalH =
      approvalHeight > 0 ? min(max(approvalHeight, approvalMinHeight), approvalMaxHeight) : 0
    return gripHeight + chromeH + approvalH + composerH
  }

  /// Default expanded dock: the reference transcript floor plus chrome.
  static var preferredExpandedDockHeight: CGFloat {
    collapsedDockHeight + expandedTranscriptFloor
  }

  /// The native host has already reserved the dock and status geometry. Its
  /// bounds belong entirely to Ask; subtracting the editor floor here again
  /// would shrink the transcript to a handful of lines.
  ///
  /// Respects `presentation.isExpanded` in both docked and floating modes and
  /// reserves a dedicated, unclipped slot for document-edit approvals above the
  /// composer.
  static func allocateHosted(
    content rawContent: CGSize,
    presentation: AskPresentationState,
    approvalHeight: CGFloat = 0,
    composerHeight: CGFloat? = nil
  ) -> AskSurfaceAllocation {
    let region = CGRect(origin: .zero, size: sanitize(rawContent))
    let parts = split(
      region: region,
      isExpanded: presentation.isExpanded,
      approvalHeight: approvalHeight,
      composerHeight: composerHeight)
    return AskSurfaceAllocation(
      editor: .zero, grip: parts.grip, chrome: parts.chrome,
      transcript: parts.transcript, approval: parts.approval, composer: parts.composer,
      status: .zero, askRegion: region,
      controls: controls(grip: parts.grip, chrome: parts.chrome, mode: presentation.mode))
  }

  static func allocate(
    content rawContent: CGSize,
    presentation: AskPresentationState,
    approvalHeight: CGFloat = 0,
    composerHeight: CGFloat? = nil
  ) -> AskSurfaceAllocation {
    let content = sanitize(rawContent)
    let statusH = statusHeight(for: content.height)
    let status = CGRect(
      x: 0, y: content.height - statusH, width: content.width, height: statusH)
    switch presentation.mode {
    case .hidden:
      return AskSurfaceAllocation(
        editor: CGRect(x: 0, y: 0, width: content.width, height: content.height - statusH),
        grip: .zero,
        chrome: .zero,
        transcript: .zero,
        approval: .zero,
        composer: .zero,
        status: status,
        askRegion: .zero,
        controls: [])
    case .docked:
      if isSlotAllocation(content: content, presentation: presentation) {
        return allocateSlot(
          content: content,
          presentation: presentation,
          approvalHeight: approvalHeight,
          composerHeight: composerHeight)
      }
      let dockH = displayedDockHeight(
        presentation: presentation, content: content, approvalHeight: approvalHeight)
      let editorH = max(0, content.height - statusH - dockH)
      let ask = CGRect(x: 0, y: editorH, width: content.width, height: dockH)
      let parts = split(
        region: ask,
        isExpanded: presentation.isExpanded,
        approvalHeight: approvalHeight,
        composerHeight: composerHeight)
      return AskSurfaceAllocation(
        editor: CGRect(x: 0, y: 0, width: content.width, height: editorH),
        grip: parts.grip,
        chrome: parts.chrome,
        transcript: parts.transcript,
        approval: parts.approval,
        composer: parts.composer,
        status: status,
        askRegion: ask,
        controls: controls(grip: parts.grip, chrome: parts.chrome, mode: .docked))
    case .floating:
      return allocateSlot(
        content: content,
        presentation: presentation,
        approvalHeight: approvalHeight,
        composerHeight: composerHeight)
    }
  }

  static func allocateSlot(
    content rawContent: CGSize,
    presentation: AskPresentationState,
    approvalHeight: CGFloat = 0,
    composerHeight: CGFloat? = nil
  ) -> AskSurfaceAllocation {
    let content = sanitize(rawContent)
    let ask = CGRect(origin: .zero, size: content)
    let parts = split(
      region: ask,
      isExpanded: presentation.isExpanded,
      approvalHeight: approvalHeight,
      composerHeight: composerHeight)
    return AskSurfaceAllocation(
      editor: .zero,
      grip: parts.grip,
      chrome: parts.chrome,
      transcript: parts.transcript,
      approval: parts.approval,
      composer: parts.composer,
      status: .zero,
      askRegion: ask,
      controls: controls(grip: parts.grip, chrome: parts.chrome, mode: presentation.mode))
  }

  static func isSlotAllocation(content: CGSize, presentation: AskPresentationState) -> Bool {
    if content.height < minimumContentHeight {
      return true
    }
    if abs(content.height - presentation.preferredDockHeight) < 0.5 {
      return true
    }
    if !presentation.isExpanded && abs(content.height - collapsedDockHeight) < 0.5 {
      return true
    }
    return false
  }

  static func displayedDockHeight(
    presentation: AskPresentationState,
    content rawContent: CGSize,
    approvalHeight: CGFloat = 0
  ) -> CGFloat {
    let content = sanitize(rawContent)
    let maxDock = maxDockHeight(content: content)
    guard presentation.mode == .docked else { return 0 }
    if !presentation.isExpanded {
      let extraApproval =
        approvalHeight > 0 ? min(max(approvalHeight, approvalMinHeight), approvalMaxHeight) : 0
      return min(collapsedDockHeight + extraApproval, maxDock)
    }
    return min(max(presentation.preferredDockHeight, 0), maxDock)
  }

  static func maxDockHeight(content rawContent: CGSize) -> CGFloat {
    let content = sanitize(rawContent)
    let statusH = statusHeight(for: content.height)
    return max(0, content.height - statusH - editorFloor(contentHeight: content.height))
  }

  /// 160 pt while the content can also hold the chrome band. Shorter than that,
  /// the editor yields so the header controls and the status bar stay inside.
  static func editorFloor(contentHeight: CGFloat) -> CGFloat {
    let afterStatus = max(0, contentHeight - statusHeight(for: contentHeight))
    let room = max(0, afterStatus - gripHeight - chromeHeight)
    return min(editorFloorAtMinimum, room)
  }

  static func safeRect(_ content: CGSize) -> CGRect {
    let size = sanitize(content)
    let statusH = statusHeight(for: size.height)
    return CGRect(x: 0, y: 0, width: size.width, height: max(0, size.height - statusH))
  }

  static func statusHeight(for contentHeight: CGFloat) -> CGFloat {
    min(statusBarHeight, max(0, contentHeight))
  }

  static func sanitize(_ content: CGSize) -> CGSize {
    CGSize(width: max(content.width, 0), height: max(content.height, 0))
  }

  private static func resolvedComposerHeight(_ requested: CGFloat?) -> CGFloat {
    guard let requested else { return composerMaxHeight }
    return min(max(requested, composerMinHeight), composerMaxHeight)
  }

  private static func split(
    region: CGRect,
    isExpanded: Bool = true,
    approvalHeight: CGFloat = 0,
    composerHeight: CGFloat? = nil
  ) -> (
    grip: CGRect, chrome: CGRect, transcript: CGRect, approval: CGRect, composer: CGRect
  ) {
    var remaining = max(0, region.height)
    let gripH = min(gripHeight, remaining)
    remaining -= gripH
    let chromeH = min(
      usesCompactHeader(width: region.width) ? compactChromeHeight : chromeHeight, remaining)
    remaining -= chromeH

    let desiredComposer = resolvedComposerHeight(composerHeight)
    let composerH: CGFloat
    let approvalH: CGFloat

    if approvalHeight > 0 {
      let clampedApprovalDesired = min(max(approvalHeight, approvalMinHeight), approvalMaxHeight)
      let compactComposer = min(desiredComposer, remaining)
      let availableAboveComposer = max(0, remaining - compactComposer)
      if isExpanded {
        let maxWithTranscript = max(
          approvalMinHeight, availableAboveComposer - approvalTranscriptReserve)
        let preferredApproval = min(clampedApprovalDesired, maxWithTranscript)
        if preferredApproval <= availableAboveComposer {
          approvalH = preferredApproval
          composerH = compactComposer
        } else {
          let trimmedComposer = min(
            compactComposer, max(composerMinHeight, remaining - approvalMinHeight))
          composerH = min(trimmedComposer, remaining)
          approvalH = max(0, min(clampedApprovalDesired, remaining - composerH))
        }
      } else {
        let trimmedComposer = min(
          compactComposer, max(composerMinHeight, remaining - approvalMinHeight))
        composerH = min(trimmedComposer, remaining)
        approvalH = max(0, min(clampedApprovalDesired, remaining - composerH))
      }
      remaining = max(0, remaining - composerH - approvalH)
    } else {
      composerH = min(desiredComposer, remaining)
      approvalH = 0
      remaining -= composerH
    }

    let transcriptH = isExpanded ? max(0, remaining) : 0
    var y = region.minY
    let grip = CGRect(x: region.minX, y: y, width: region.width, height: gripH)
    y += gripH
    let chrome = CGRect(x: region.minX, y: y, width: region.width, height: chromeH)
    y += chromeH
    let transcript = CGRect(x: region.minX, y: y, width: region.width, height: transcriptH)
    y += transcriptH
    let approval = CGRect(x: region.minX, y: y, width: region.width, height: approvalH)
    y += approvalH
    let composer = CGRect(x: region.minX, y: y, width: region.width, height: composerH)
    return (grip, chrome, transcript, approval, composer)
  }

  private static func controls(
    grip: CGRect, chrome: CGRect, mode: AskPresentationMode
  ) -> [AskControlFrame] {
    var frames: [AskControlFrame] = []
    if grip.width >= 1, grip.height >= 1 {
      frames.append(AskControlFrame(role: .grip, frame: grip))
    }
    guard chrome.width >= 1, chrome.height >= 1 else { return frames }
    var roles: [AskControlRole] = [.expand, .presentation, .hide]
    if mode == .floating {
      roles.insert(.alwaysOnTop, at: 0)
    }
    let gap: CGFloat = 4
    let inset: CGFloat = 8
    let count = CGFloat(roles.count)
    let available = max(0, chrome.width - inset * 2 - gap * (count - 1))
    let width = min(controlSide, available / count)
    let height = min(controlSide, max(0, chrome.height - 4))
    guard width >= 1, height >= 1 else { return frames }
    var x = chrome.maxX - inset - width
    let y = chrome.midY - height / 2
    for role in roles.reversed() {
      frames.append(
        AskControlFrame(
          role: role, frame: CGRect(x: x, y: y, width: width, height: height)))
      x -= width + gap
    }
    return frames
  }
}

enum AskControlRole: String, Equatable, Sendable {
  case grip
  case alwaysOnTop
  case expand
  case presentation
  case hide
}

struct AskControlFrame: Equatable, Sendable {
  var role: AskControlRole
  var frame: CGRect
}

struct AskSurfaceAllocation: Equatable, Sendable {
  var editor: CGRect
  var grip: CGRect
  var chrome: CGRect
  var transcript: CGRect
  var approval: CGRect = .zero
  var composer: CGRect
  var status: CGRect
  var askRegion: CGRect
  var controls: [AskControlFrame]
}
