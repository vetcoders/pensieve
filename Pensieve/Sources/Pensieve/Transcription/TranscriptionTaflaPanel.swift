import AppKit
import SwiftUI

@MainActor
final class TranscriptionTaflaPanelController: NSObject, NSWindowDelegate {
  var onVisibilityChanged: (() -> Void)?

  private let themeManager: ThemeManager
  private var themeBinding: TaflaPanelThemeBinding?
  private let service: TranscriptionService
  private let routingState = TranscriptionTaflaRoutingState()
  private let onSend: (TranscriptionSendTarget) -> Bool
  private var panel: NSPanel?
  private var sendEventMonitor: Any?
  private let panelFactory: @MainActor () -> NSPanel
  private let presentPanel: @MainActor (NSPanel) -> Void
  private let dismissPanel: @MainActor (NSPanel) -> Void
  private let panelIsVisible: @MainActor (NSPanel) -> Bool

  init(
    service: TranscriptionService,
    themeManager: ThemeManager = .shared,
    onSend: @escaping (TranscriptionSendTarget) -> Bool = { _ in false },
    panelFactory: (@MainActor () -> NSPanel)? = nil,
    presentPanel: @escaping @MainActor (NSPanel) -> Void = { $0.orderFront(nil) },
    dismissPanel: @escaping @MainActor (NSPanel) -> Void = { $0.orderOut(nil) },
    panelIsVisible: @escaping @MainActor (NSPanel) -> Bool = { $0.isVisible }
  ) {
    self.themeManager = themeManager
    self.service = service
    self.onSend = onSend
    self.panelFactory =
      panelFactory ?? { TranscriptionTaflaPanelController.makeProductionPanelWindow() }
    self.presentPanel = presentPanel
    self.dismissPanel = dismissPanel
    self.panelIsVisible = panelIsVisible
  }

  isolated deinit {
    if let sendEventMonitor {
      NSEvent.removeMonitor(sendEventMonitor)
    }
  }

  var isVisible: Bool {
    panel.map(panelIsVisible) == true
  }

  /// Record stays off unless `TranscriptionService.isCaptureReady` is true
  /// (TCC microphone AND codescribe STT) and a take is not already live.
  static func recordControlEnabled(for service: TranscriptionService) -> Bool {
    service.isCaptureReady && !service.isRecording && !service.isPreparingRecording
      && !service.isStoppingRecording
  }

  func toggle() {
    isVisible ? hide() : show()
  }

  func show() {
    let panel = panel ?? makePanel()
    self.panel = panel
    presentPanel(panel)
    installSendEventMonitor()
    onVisibilityChanged?()
  }

  func hide() {
    closePanel()
  }

  func windowWillClose(_ notification: Notification) {
    // Title-bar close is a real dismiss, not chrome theatre. AppKit may
    // already have ordered the window out; still run the same path as
    // hide() so visibility tracking cannot leave a zombie panel.
    closePanel()
  }

  /// One close path for programmatic hide, the title-bar close box, and
  /// the in-panel dismiss control.
  private func closePanel() {
    if let panel { dismissPanel(panel) }
    removeSendEventMonitor()
    onVisibilityChanged?()
  }

  private func makePanel() -> NSPanel {
    let panel = panelFactory()
    configure(panel)
    return panel
  }

  private static func makeProductionPanelWindow() -> NSPanel {
    // Production intentionally allocates an eager AppKit panel. Tests inject
    // their own `defer: true` fixture and no-op presentation closures so unit
    // tests never publish a native WindowServer surface.
    NonActivatingTaflaPanel(
      contentRect: NSRect(x: 160, y: 160, width: 720, height: 520),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
  }

  private func configure(_ panel: NSPanel) {
    panel.title = "Dictation"
    TaflaPanelChrome.configure(panel)
    themeBinding = TaflaPanelThemeBinding(panel: panel, themeManager: themeManager)
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    panel.minSize = NSSize(width: 560, height: 420)
    panel.contentMinSize = NSSize(width: 560, height: 420)
    panel.backgroundColor = .clear
    panel.isOpaque = false
    // Default HUD chrome can sit at `.none` and vanish from screen
    // recordings. `.readOnly` keeps the panel capturable without handing
    // remote control to a screen-sharing peer.
    panel.sharingType = .readOnly

    let root = TranscriptionTaflaPanelView(
      service: service,
      routingState: routingState,
      onSend: { [weak self] target in self?.sendComposition(target: target) == true },
      onClose: { [weak self] in
        self?.hide()
      }
    )
    let hostingView = NSHostingView(rootView: root.environmentObject(themeManager))
    // Match Codescribe's proven floating-panel host: the window owns its size,
    // while an absolute frame sync keeps SwiftUI from exporting changing
    // fitting-size constraints back into the resizable panel.
    hostingView.sizingOptions = []
    hostingView.translatesAutoresizingMaskIntoConstraints = true
    hostingView.autoresizingMask = []
    let contentContainer = TaflaContentContainer(hostingView: hostingView)
    contentContainer.setAccessibilityIdentifier("pensieve.dictation.panel")
    contentContainer.setAccessibilityRole(.group)
    contentContainer.setAccessibilityLabel("Dictation controls")
    contentContainer.setAccessibilityHelp(
      "Record speech, review the transcript, and insert it into the active document."
    )
    panel.contentView = contentContainer
  }

  private func sendComposition(target: TranscriptionSendTarget) -> Bool {
    onSend(target)
  }

  private func installSendEventMonitor() {
    guard sendEventMonitor == nil else { return }
    sendEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.isVisible else { return event }
      guard event.keyCode == 36 else { return event }
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      guard flags.contains(.shift) else { return event }
      // Agent dispatch is click-only by design; the hotkey sends only to the editor.
      guard self.routingState.sendTarget == .editor else { return event }
      return self.sendComposition(target: self.routingState.sendTarget) ? nil : event
    }
  }

  private func removeSendEventMonitor() {
    if let sendEventMonitor {
      NSEvent.removeMonitor(sendEventMonitor)
    }
    sendEventMonitor = nil
  }
}

@MainActor
private final class TranscriptionTaflaRoutingState: ObservableObject {
  @Published var language: TranscriptionLanguageChoice = .automatic
  @Published var formatMode: TranscriptionFormatMode = .cleanUp
  @Published var sendTarget: TranscriptionSendTarget = .editor
}

private struct TranscriptionTaflaPanelView: View {
  @EnvironmentObject private var themeManager: ThemeManager
  @ObservedObject var service: TranscriptionService
  @ObservedObject var routingState: TranscriptionTaflaRoutingState
  let onSend: (TranscriptionSendTarget) -> Bool
  let onClose: () -> Void

  @State private var controlError: String?
  @State private var isFormatting = false

  var body: some View {
    ZStack {
      TaflaSurfaceBackground(theme: themeManager.skin)
      VStack(alignment: .leading, spacing: 14) {
        header
        Divider()
        modeControls
        transcript
        actionBar
        footer
      }
      .padding(20)
    }
    .foregroundStyle(
      Color(nsColor: themeManager.skin.tokens.text.nsColor),
      Color(nsColor: themeManager.skin.tokens.muted.nsColor)
    )
    .tint(Color(nsColor: themeManager.skin.tokens.legibleAccent))
    .preferredColorScheme(WindowChromeRecipe.skinChrome(for: themeManager.skin).window)
    .ignoresSafeArea(.container, edges: .top)
    .frame(minWidth: 520, minHeight: 380)
    .accessibilityIdentifier("pensieve.dictation.root")
  }

  private var modeControls: some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Language")
          .font(.caption)
          .foregroundStyle(.secondary)

        Menu {
          ForEach(TranscriptionLanguageChoice.allCases) { language in
            Button {
              routingState.language = language
            } label: {
              if routingState.language == language {
                Label(language.title, systemImage: "checkmark")
              } else {
                Text(language.title)
              }
            }
          }
        } label: {
          HStack(spacing: 6) {
            Text(routingState.language.title)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
          }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens))
        .disabled(
          service.isRecording || service.isPreparingRecording || service.isStoppingRecording
        )
        .accessibilityLabel("Recognition language")
        .accessibilityIdentifier("pensieve.dictation.language")
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      VStack(alignment: .leading, spacing: 6) {
        Text("AI action")
          .font(.caption)
          .foregroundStyle(.secondary)

        HStack(spacing: 4) {
          ForEach(TranscriptionFormatMode.allCases) { mode in
            Button {
              routingState.formatMode = mode
            } label: {
              Text(mode.title).lineLimit(2)
            }
            .buttonStyle(
              ThemeControlButtonStyle(
                tokens: themeManager.skin.tokens, isSelected: routingState.formatMode == mode)
            )
            .accessibilityAddTraits(routingState.formatMode == mode ? .isSelected : [])
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("AI action")
        .accessibilityIdentifier("pensieve.dictation.mode")

        Text(routingState.formatMode.detail)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("pensieve.dictation.modeDescription")
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      VStack(alignment: .leading, spacing: 6) {
        Text("Send result to")
          .font(.caption)
          .foregroundStyle(.secondary)

        HStack(spacing: 4) {
          ForEach(TranscriptionSendTarget.allCases) { target in
            Button {
              routingState.sendTarget = target
            } label: {
              Text(target.title).lineLimit(2)
            }
            .buttonStyle(
              ThemeControlButtonStyle(
                tokens: themeManager.skin.tokens, isSelected: routingState.sendTarget == target)
            )
            .accessibilityAddTraits(routingState.sendTarget == target ? .isSelected : [])
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Send result to")
        .accessibilityIdentifier("pensieve.dictation.target")
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(12)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: themeManager.skin.tokens.codeBackground.nsColor).opacity(0.62))
    }
  }

  private var header: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Label(
          "Dictation",
          systemImage: service.isRecording ? "waveform.circle.fill" : "waveform.circle"
        )
        .font(.title3.weight(.semibold))
        .accessibilityIdentifier("pensieve.dictation.title")

        Text("Record speech, clean it up for the editor, or send it to an agent.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 16)
        .background(WindowDragHandle())

      Button(action: start) {
        HStack(spacing: 6) {
          if service.isPreparingRecording {
            ProgressView()
              .controlSize(.small)
          } else {
            Image(systemName: "mic.fill")
          }
          Text(service.isPreparingRecording ? "Preparing…" : "Record")
        }
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens, isPrimary: true))
      .frame(minWidth: 92)
      .disabled(!TranscriptionTaflaPanelController.recordControlEnabled(for: service))
      .help(recordHelp)
      .accessibilityIdentifier("pensieve.dictation.start")

      Button(action: stop) {
        Label(service.isPreparingRecording ? "Cancel" : "Stop", systemImage: "stop.fill")
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens))
      // Enabled during Preparing too: a slow/hung model load must stay
      // cancellable, otherwise the panel has no control to leave that state.
      .disabled(
        service.isStoppingRecording || (!service.isRecording && !service.isPreparingRecording)
      )
      .help(service.isPreparingRecording ? "Cancel Preparation" : "Stop Recording")
      .accessibilityIdentifier("pensieve.dictation.stop")

      Divider()
        .frame(height: 24)

      Button(action: onClose) {
        Image(systemName: "xmark")
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens))
      .help("Hide Dictation")
      .accessibilityIdentifier("pensieve.dictation.close")
    }
  }

  private var transcript: some View {
    ScrollViewReader { proxy in
      ScrollView {
        Group {
          if service.rendered.isEmpty {
            Text("Your live transcript will appear here.")
              .foregroundStyle(.secondary)
          } else {
            Text(service.rendered)
              .foregroundStyle(.primary)
              .textSelection(.enabled)
          }
        }
        .font(.system(.body, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(12)
        .id("pensieve.dictation.transcript.bottom")
      }
      .background(Color(nsColor: themeManager.skin.tokens.source.nsColor).opacity(0.58))
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .stroke(Color.primary.opacity(0.12), lineWidth: 1)
      }
      .accessibilityIdentifier("pensieve.dictation.transcript")
      .onChange(of: service.rendered) {
        proxy.scrollTo("pensieve.dictation.transcript.bottom", anchor: .bottom)
      }
    }
  }

  private var actionBar: some View {
    HStack(spacing: 10) {
      Button(action: reset) {
        Label("Clear", systemImage: "arrow.counterclockwise")
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens))
      .disabled(service.isStoppingRecording)
      .help("Reset Transcript")
      .accessibilityIdentifier("pensieve.dictation.reset")

      Button(action: format) {
        Label(
          isFormatting || service.isFormatting
            ? "Working…" : routingState.formatMode.actionTitle,
          systemImage: formatSystemImageName
        )
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens))
      .disabled(
        !service.hasComposedText || !service.isFormattingAvailable || isFormatting
          || service.isFormatting || service.isStoppingRecording
      )
      .help(formatActionHelp)
      .accessibilityIdentifier("pensieve.dictation.format")

      Button(action: copyTranscript) {
        Label("Copy", systemImage: "doc.on.doc")
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens))
      .disabled(!service.hasComposedText || service.isStoppingRecording)
      .help("Copy Transcript")
      .accessibilityIdentifier("pensieve.dictation.copy")

      Spacer(minLength: 12)

      Button(action: send) {
        Label(
          routingState.sendTarget.actionTitle,
          systemImage: routingState.sendTarget.actionSystemImageName)
      }
      .buttonStyle(ThemeControlButtonStyle(tokens: themeManager.skin.tokens, isPrimary: true))
      .disabled(!service.hasComposedText || service.isStoppingRecording)
      .help(routingState.sendTarget.actionHelp)
      .accessibilityIdentifier("pensieve.dictation.send")
    }
  }

  private var footer: some View {
    HStack(spacing: 10) {
      Circle()
        .fill(service.isRecording ? Color.red : Color.secondary.opacity(0.55))
        .frame(width: 8, height: 8)
        .accessibilityIdentifier("pensieve.dictation.recordingIndicator")

      Text(statusText)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .accessibilityIdentifier("pensieve.dictation.status")

      Spacer()

      if let errorText {
        Text(errorText)
          .font(.caption)
          .foregroundStyle(.red)
          .lineLimit(1)
          .truncationMode(.middle)
          .accessibilityIdentifier("pensieve.dictation.error")
      }
    }
  }

  private var statusText: String {
    if let dispatchStatus = service.dispatchStatus {
      return dispatchStatus
    }
    let recordingState: String
    if service.isStoppingRecording {
      recordingState = "Finishing"
    } else if service.isPreparingRecording {
      recordingState = "Preparing"
    } else {
      recordingState = service.isRecording ? "Recording" : "Idle"
    }
    guard let lastStatus = service.lastStatus else { return recordingState }
    return "\(recordingState) - \(lastStatus.label)"
  }

  private var errorText: String? {
    controlError ?? service.lastError
  }

  private var formatSystemImageName: String {
    isFormatting || service.isFormatting ? "wand.and.stars.inverse" : "wand.and.stars"
  }

  private var formatActionHelp: String {
    guard service.isFormattingAvailable else {
      return "Configure an AI provider in Settings to use this action."
    }
    return routingState.formatMode.detail
  }

  private var recordHelp: String {
    if !service.isCaptureReady {
      return "Recording is unavailable until capture is ready."
    }
    return service.isPreparingRecording ? "Loading speech model…" : "Start Recording"
  }

  private func start() {
    // Model init + capture start run in the background; failures surface
    // through service.lastError (already part of errorText).
    service.startRecording(language: routingState.language.engineIdentifier)
    controlError = nil
  }

  private func stop() {
    if service.isPreparingRecording {
      service.cancelPreparation()
      controlError = nil
      return
    }
    Task {
      do {
        _ = try await service.stopRecording()
        controlError = nil
      } catch {
        controlError = error.localizedDescription
      }
    }
  }

  private func reset() {
    service.resetTranscript()
    controlError = nil
  }

  private func format() {
    isFormatting = true
    Task {
      _ = await service.formatComposition(mode: routingState.formatMode)
      isFormatting = false
      controlError = service.lastError
    }
  }

  private func copyTranscript() {
    let text = service.rendered.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    controlError = nil
  }

  private func send() {
    if onSend(routingState.sendTarget) {
      controlError = nil
    } else {
      controlError = routingState.sendTarget.failureMessage
    }
  }
}

extension DictationStatusSignal {
  fileprivate var label: String {
    switch self {
    case .thinking:
      return "Thinking"
    case .error:
      return "Error"
    }
  }
}
