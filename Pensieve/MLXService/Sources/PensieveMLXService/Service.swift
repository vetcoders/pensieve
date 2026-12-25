import Foundation
import MLXServiceContract
import MLXServiceRuntime
import PensieveMLXContract
import Synchronization
import os

actor ServiceScheduler {
  struct Job: Sendable {
    let peer: ServicePeer
    let request: PensieveMLXContract.MLXRequest
  }

  struct Running {
    let job: Job
    let task: Task<Void, Never>
  }

  private let runtime: MLXServiceRuntime
  private var pending: [Job] = []
  private var running: Running?
  private var idle: Task<Void, Never>?
  private var reapWhenIdle = false

  init(runtime: MLXServiceRuntime) {
    self.runtime = runtime
  }

  func submit(_ job: Job) {
    guard !job.peer.isClosed else { return }
    idle?.cancel()
    if reapWhenIdle, job.request.operation.priority == .text {
      job.peer.finish(.memoryPressure)
      return
    }
    if job.request.operation.priority == .audio {
      let position = pending.firstIndex { $0.request.operation.priority == .text }
      pending.insert(job, at: position ?? pending.endIndex)
      if let running, Self.isPreemptibleTextOperation(running.job.request.operation) {
        running.job.peer.finish(.preempted)
        running.task.cancel()
      }
    } else {
      pending.append(job)
    }
    startNext()
  }

  func cancel(_ peer: ServicePeer) {
    pending.removeAll { $0.peer === peer }
    if running?.job.peer === peer {
      running?.task.cancel()
    }
  }

  func pressure(critical: Bool) {
    guard critical else {
      Task { await runtime.clearCache() }
      return
    }
    // Never terminate the process with active or queued audio. Stop any
    // active text generation or embedding first and exit after audio drains.
    reapWhenIdle = true
    if let running, Self.isPreemptibleTextOperation(running.job.request.operation) {
      running.job.peer.finish(.memoryPressure)
      running.task.cancel()
    }
    let rejected = pending.filter { $0.request.operation.priority == .text }
    pending.removeAll { $0.request.operation.priority == .text }
    for job in rejected { job.peer.finish(.memoryPressure) }
    Task { await runtime.evict() }
    if running == nil { startNext() }
  }

  private static func isPreemptibleTextOperation(
    _ operation: PensieveMLXContract.MLXOperation
  ) -> Bool {
    switch operation {
    case .generate, .embed:
      true
    case .transcribe, .detectSpeech, .synthesize, .ping:
      false
    }
  }

  private func startNext() {
    guard running == nil else { return }
    pending.removeAll { $0.peer.isClosed }
    guard !pending.isEmpty else {
      if reapWhenIdle { exit(0) }
      idle?.cancel()
      idle = Task {
        // The default sleep tolerance can extend a five-minute timer.
        do { try await Task.sleep(for: .seconds(300), tolerance: .zero) } catch { return }
        guard running == nil, pending.isEmpty else { return }
        exit(0)
      }
      return
    }
    let job = pending.removeFirst()
    let runtimeRequest = Self.bridgeRequest(job.request)
    let task = Task {
      job.peer.send(.pid(ProcessInfo.processInfo.processIdentifier))
      do {
        try await runtime.run(runtimeRequest) { event in
          if let bridged = Self.bridgeEvent(event) {
            job.peer.send(bridged)
          }
        }
        job.peer.finish()
      } catch is CancellationError {
        job.peer.finish(.interrupted)
      } catch let error as MLXServiceContract.MLXServiceError {
        job.peer.finish(Self.bridgeError(error))
      } catch {
        Logger(subsystem: "io.vetcoders.pensieve.mlx", category: "inference")
          .error("Model operation failed: \(String(reflecting: type(of: error)), privacy: .public)")
        job.peer.finish(.inferenceFailed)
      }
      running = nil
      startNext()
    }
    running = Running(job: job, task: task)
  }

  private static func bridgeRequest(_ request: PensieveMLXContract.MLXRequest)
    -> MLXServiceContract.MLXRequest
  {
    let residency: MLXServiceContract.MLXResidency =
      switch request.residencyHint {
      case .keepWarm: .keepWarm
      case .evictAfter: .evictAfter
      }
    let operation: MLXServiceContract.MLXOperation =
      switch request.operation {
      case .transcribe(let pcm, let language, let hotwords):
        .transcribe(
          pcm16kMono: pcm,
          language: MLXServiceContract.MLXLanguage(rawValue: language.rawValue),
          hotwords: hotwords)
      case .generate(let prompt, let images, let maxTokens, let jsonSchema):
        .generate(prompt: prompt, images: images, maxTokens: maxTokens, jsonSchema: jsonSchema)
      case .embed(let text):
        .embed(text: text)
      case .detectSpeech(let pcm):
        .detectSpeech(audio: .pcm16kMono(pcm))
      case .synthesize(let text, let voice, let language):
        .synthesize(text: text, voice: voice, language: language)
      case .ping:
        .ping
      }
    return MLXServiceContract.MLXRequest(
      operation: operation, model: request.model, residencyHint: residency)
  }

  private static func bridgeEvent(_ event: MLXServiceContract.MLXEvent)
    -> PensieveMLXContract.MLXEvent?
  {
    switch event {
    case .pid(let pid):
      return .pid(pid)
    case .text(let chunk):
      return .text(chunk)
    case .transcription(let text, let language, let words, _):
      let mappedLanguage =
        PensieveMLXContract.MLXTranscriptionLanguage(rawValue: language.rawValue) ?? .auto
      return .transcription(
        text: text,
        language: mappedLanguage,
        words: words.map {
          PensieveMLXContract.MLXWord(text: $0.text, start: $0.start, end: $0.end)
        }
      )
    case .embedding(let vector):
      return .embedding(vector)
    case .speechRanges(let ranges):
      return .speechRanges(ranges)
    case .pcm(let samples, let sampleRate):
      return .pcm(samples: samples, sampleRate: sampleRate)
    case .speakerTurns, .capabilities:
      return nil
    case .finished:
      return .finished
    case .failed(let error):
      return .failed(bridgeError(error))
    }
  }

  private static func bridgeError(_ error: MLXServiceContract.MLXServiceError)
    -> PensieveMLXContract.MLXServiceError
  {
    switch error {
    case .invalidRequest, .unsupportedContract: .invalidRequest
    case .interrupted: .interrupted
    case .modelUnavailable: .modelUnavailable
    case .inferenceFailed: .inferenceFailed
    case .preempted: .preempted
    case .memoryPressure: .memoryPressure
    }
  }
}

final class ServicePeer: NSObject, PensieveMLXServiceProtocol, @unchecked Sendable {
  private enum State {
    case ready, submitted, closed
  }

  private let state = Mutex(State.ready)
  private let scheduler: ServiceScheduler
  // Configured by the listener before activation. Only Foundation's
  // thread-safe proxy access is used here, serialized with terminal delivery.
  private weak var connection: NSXPCConnection?
  var isClosed: Bool { state.withLock { $0 == .closed } }

  init(connection: NSXPCConnection, scheduler: ServiceScheduler) {
    self.connection = connection
    self.scheduler = scheduler
  }

  func submit(_ payload: Data) {
    let accepted = state.withLock {
      guard $0 == .ready else { return false }
      $0 = .submitted
      return true
    }
    guard accepted else { return }
    guard payload.count <= 64 * 1024 * 1024,
      let request = try? PropertyListDecoder().decode(
        PensieveMLXContract.MLXRequest.self, from: payload)
    else {
      finish(.invalidRequest)
      return
    }
    Task { await scheduler.submit(.init(peer: self, request: request)) }
  }

  func cancel() {
    state.withLock { $0 = .closed }
    Task { await scheduler.cancel(self) }
  }

  func send(_ event: PensieveMLXContract.MLXEvent) {
    state.withLock {
      guard $0 == .submitted else { return }
      deliver(event)
    }
  }

  func finish(_ error: PensieveMLXContract.MLXServiceError? = nil) {
    state.withLock {
      guard $0 == .submitted else { return }
      $0 = .closed
      deliver(error.map(PensieveMLXContract.MLXEvent.failed) ?? .finished)
    }
  }

  private func deliver(_ event: PensieveMLXContract.MLXEvent) {
    guard let payload = try? PropertyListEncoder().encode(event),
      let receiver = connection?.remoteObjectProxy as? PensieveMLXEventsProtocol
    else { return }
    receiver.deliver(payload)
  }
}

final class ServiceListener: NSObject, NSXPCListenerDelegate {
  private let scheduler: ServiceScheduler

  init(runtime: MLXServiceRuntime) {
    self.scheduler = ServiceScheduler(runtime: runtime)
  }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
    -> Bool
  {
    let peer = ServicePeer(connection: connection, scheduler: scheduler)
    connection.exportedInterface = NSXPCInterface(with: PensieveMLXServiceProtocol.self)
    connection.exportedObject = peer
    connection.remoteObjectInterface = NSXPCInterface(with: PensieveMLXEventsProtocol.self)
    connection.invalidationHandler = { [weak peer] in peer?.cancel() }
    connection.interruptionHandler = { [weak peer] in peer?.cancel() }
    connection.activate()
    return true
  }

  func watchMemory() -> any DispatchSourceMemoryPressure {
    let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
    pressure.setEventHandler { [weak pressure, scheduler] in
      guard let level = pressure?.data else { return }
      let critical = level.contains(.critical)
      Task { await scheduler.pressure(critical: critical) }
    }
    pressure.activate()
    return pressure
  }
}

@main
enum PensieveMLXService {
  static func main() {
    guard let library = Bundle.main.url(forResource: "default", withExtension: "metallib") else {
      Logger(subsystem: "io.vetcoders.pensieve.mlx", category: "bootstrap")
        .error("Missing default.metallib in the service bundle")
      exit(1)
    }
    let cacheLimit =
      ProcessInfo.processInfo.physicalMemory <= 24 * 1024 * 1024 * 1024
      ? 64 * 1024 * 1024 : 256 * 1024 * 1024
    let runtime = MLXServiceRuntime(
      configuration: MLXServiceRuntimeConfiguration(
        cacheLimitBytes: cacheLimit,
        metalLibrary: library))
    let delegate = ServiceListener(runtime: runtime)
    let pressure = delegate.watchMemory()
    let listener = NSXPCListener.service()
    listener.delegate = delegate
    withExtendedLifetime((delegate, pressure)) { listener.resume() }
  }
}
