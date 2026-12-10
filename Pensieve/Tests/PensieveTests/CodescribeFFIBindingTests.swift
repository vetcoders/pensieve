import AVFoundation
import CodescribeBridge
import Synchronization
import XCTest

@testable import Pensieve

/// Binding + capture-ready tests for the in-process codescribe_ffi seam.
/// UniFFI `NoHandle` objects free a null Rust handle on deinit and SIGSEGV,
/// so these tests stay on type-level proofs plus `DictationEngine` doubles.
@MainActor
final class CodescribeFFIBindingTests: XCTestCase {
  func testUniffiSeamExposesHotkeysAndTranscriptionListener() {
    let hotkeysType: CodescribeHotkeysProtocol.Type = CodescribeHotkeys.self
    XCTAssertEqual(String(describing: hotkeysType), "CodescribeHotkeys")

    let listenerType: CsTranscriptionListener.Type = CodescribeListenerBridge.self
    XCTAssertEqual(String(describing: listenerType), "CodescribeListenerBridge")

    XCTAssertEqual(String(describing: CodescribeSTTEngine.self), "CodescribeSTTEngine")
  }

  func testTranscriptionServiceImplementsDictationEventListener() {
    let service = TranscriptionService(
      engine: FakeDictationEngine(),
      cadenceCommitNanoseconds: 0)
    let listener: any DictationEventListener = service
    XCTAssertEqual(String(describing: type(of: listener)), "TranscriptionService")
  }

  func testInjectedEngineFactorySuppliesTheDictationEngine() {
    let engine = FakeDictationEngine()
    let isolated = TranscriptionService(
      engineFactory: { engine },
      cadenceCommitNanoseconds: 0)
    XCTAssertTrue(isolated.activeEngine() === engine)
  }

  func testCaptureReadyRequiresMicrophoneAndSTTNotProviderOAuth() {
    struct Axes: Sendable {
      var microphoneStatus: AVAuthorizationStatus
      var sttReady: Bool
      var grokOAuthReady: Bool
    }
    let axes = Mutex(
      Axes(microphoneStatus: .denied, sttReady: true, grokOAuthReady: true))

    let service = TranscriptionService(
      engine: FakeDictationEngine(),
      microphoneAuthorizationProvider: { axes.withLock { $0.microphoneStatus } },
      sttReadinessProbe: { axes.withLock { $0.sttReady } },
      cadenceCommitNanoseconds: 0)

    service.refreshCaptureReadiness()
    XCTAssertFalse(
      service.isCaptureReady,
      "denied TCC must disable Record regardless of STT or OAuth")

    axes.withLock {
      $0.microphoneStatus = .authorized
      $0.sttReady = false
      $0.grokOAuthReady = true
    }
    service.refreshCaptureReadiness()
    XCTAssertFalse(
      service.isCaptureReady,
      "STT-not-ready must disable Record even with mic + dummy OAuth")

    axes.withLock {
      $0.sttReady = true
      $0.grokOAuthReady = false
    }
    service.refreshCaptureReadiness()
    XCTAssertTrue(service.isCaptureReady)
    XCTAssertFalse(
      axes.withLock { $0.grokOAuthReady },
      "OAuth/Grok flag is dummy state; readiness must ignore it")
    XCTAssertTrue(service.isCaptureReady, "flipping OAuth off must not disable ready")

    axes.withLock { $0.grokOAuthReady = true }
    service.refreshCaptureReadiness()
    XCTAssertTrue(service.isCaptureReady, "flipping OAuth on must not be what enables ready")
  }

  func testFailingSTTFactoryReportsErrorWithoutReplacingTheEngine() async {
    let factoryCalls = BindingLockedCounter()
    let failing = FakeDictationEngine(
      modelLoaded: false,
      initModelHandler: {
        struct CodescribeSTTUnavailable: Error, LocalizedError {
          var errorDescription: String? { "codescribe stt unavailable" }
        }
        throw CodescribeSTTUnavailable()
      })
    let service = TranscriptionService(
      engineFactory: {
        factoryCalls.add(1)
        return failing
      },
      requiresMicrophonePermission: { _ in false },
      cadenceCommitNanoseconds: 0)

    service.startRecording()
    for _ in 0..<200 where service.lastError == nil {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertEqual(service.lastError, "codescribe stt unavailable")
    XCTAssertFalse(service.isRecording)
    XCTAssertFalse(service.isPreparingRecording)
    XCTAssertEqual(factoryCalls.value, 1)
    XCTAssertTrue(service.activeEngine() === failing)
  }

  func testListenerBridgeForwardsPreviewFinalStatusAndError() {
    let listener = RecordingDictationListener()
    let stopped = BindingLockedCounter()
    let bridge = CodescribeListenerBridge(target: listener) {
      stopped.add(1)
    }

    bridge.onRecordingPreparing()
    bridge.onTranscriptProjection(event: Self.projection(text: "draft take", terminal: false))
    bridge.onTranscriptProjection(event: Self.projection(text: "final take", terminal: true))
    bridge.onRecordingFinalising()
    bridge.onError(message: "mic failed")
    bridge.onRecordingStopped()

    XCTAssertEqual(listener.previews, ["draft take"])
    XCTAssertEqual(listener.finals.map(\.text), ["final take"])
    XCTAssertEqual(listener.statuses, [.thinking, .thinking])
    XCTAssertEqual(listener.errors, ["mic failed"])
    XCTAssertEqual(stopped.value, 1)
  }

  func testAccumulationCadenceWorksAgainstCodescribeEngineFake() {
    let engine = FakeDictationEngine()
    let service = TranscriptionService(engine: engine, cadenceCommitNanoseconds: 0)

    service.receivePreview("opening thought")
    service.receiveFinal("opening thought", language: "en")
    service.receivePreview("second utterance extended")

    XCTAssertEqual(service.committed, "opening thought")
    XCTAssertEqual(service.preview, "second utterance extended")
    XCTAssertEqual(service.rendered, "opening thought second utterance extended")
    XCTAssertTrue(service.activeEngine() === engine)
  }

  private static func projection(text: String, terminal: Bool) -> CsTranscriptProjectionEvent {
    CsTranscriptProjectionEvent(
      schema: "cs.transcript.projection",
      sequence: 1,
      emittedAt: "2026-09-18T00:00:00Z",
      sessionId: "session",
      mode: "dictation",
      reducerRevision: 1,
      reducerAction: terminal ? "seal" : "append",
      occurrenceSessionId: "session",
      captureEpoch: 0,
      sampleStart: 0,
      sampleEnd: 0,
      documentIndex: 0,
      label: "",
      renderedText: text,
      deliveryText: text,
      phase: terminal ? "final" : "live",
      canPaste: false,
      canInsert: false,
      canCopy: false,
      canRetranscribe: false,
      canFormat: false,
      canSendToAgent: false,
      terminal: terminal,
      lifecycleTerminal: terminal,
      delivery: .unattempted,
      acousticReceipts: [],
      sealCoverage: nil,
      consultationPresentations: [],
      uncertainSpans: [])
  }
}

private final class RecordingDictationListener: DictationEventListener, @unchecked Sendable {
  struct Final: Equatable {
    var text: String
    var language: String
  }

  var previews: [String] = []
  var finals: [Final] = []
  var statuses: [DictationStatusSignal] = []
  var errors: [String] = []

  func onTranscriptionPreview(text: String) { previews.append(text) }
  func onTranscriptionFinal(text: String, language: String) {
    finals.append(Final(text: text, language: language))
  }
  func onStatusChanged(signal: DictationStatusSignal) { statuses.append(signal) }
  func onError(msg: String) { errors.append(msg) }
}

private final class BindingLockedCounter: Sendable {
  private struct State: Sendable {
    var value = 0
  }
  private let state = Mutex(State())

  func add(_ delta: Int) {
    state.withLock { $0.value += delta }
  }

  var value: Int {
    state.withLock { $0.value }
  }
}
