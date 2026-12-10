import Foundation
import MLX
import PensieveMLXContract
import Synchronization
import os

actor ServiceScheduler {
  struct Job: Sendable {
    let peer: ServicePeer
    let request: MLXRequest
  }

  struct Running {
    let job: Job
    let task: Task<Void, Never>
  }

  private let models = ServiceModels()
  private var pending: [Job] = []
  private var running: Running?
  private var idle: Task<Void, Never>?
  private var reapWhenIdle = false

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
      if let running, case .generate = running.job.request.operation {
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
    Memory.clearCache()
    guard critical else { return }
    // Never terminate the process with active or queued audio. Stop the
    // generation first and exit after the final audio job has drained.
    reapWhenIdle = true
    if let running, case .generate = running.job.request.operation {
      running.job.peer.finish(.memoryPressure)
      running.task.cancel()
    }
    let rejected = pending.filter { $0.request.operation.priority == .text }
    pending.removeAll { $0.request.operation.priority == .text }
    for job in rejected { job.peer.finish(.memoryPressure) }
    if running == nil { startNext() }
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
    let task = Task {
      job.peer.send(.pid(ProcessInfo.processInfo.processIdentifier))
      do {
        try await models.run(job.request, emit: job.peer.send)
        job.peer.finish()
      } catch is CancellationError {
        job.peer.finish(.interrupted)
      } catch {
        Logger(subsystem: "io.vetcoders.pensieve.mlx", category: "inference")
          .error("Model operation failed: \(String(reflecting: type(of: error)), privacy: .public)")
        job.peer.finish(error as? MLXServiceError ?? .inferenceFailed)
      }
      running = nil
      startNext()
    }
    running = Running(job: job, task: task)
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
      let request = try? PropertyListDecoder().decode(MLXRequest.self, from: payload)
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

  func send(_ event: MLXEvent) {
    state.withLock {
      guard $0 == .submitted else { return }
      deliver(event)
    }
  }

  func finish(_ error: MLXServiceError? = nil) {
    state.withLock {
      guard $0 == .submitted else { return }
      $0 = .closed
      deliver(error.map(MLXEvent.failed) ?? .finished)
    }
  }

  private func deliver(_ event: MLXEvent) {
    guard let payload = try? PropertyListEncoder().encode(event),
      let receiver = connection?.remoteObjectProxy as? PensieveMLXEventsProtocol
    else { return }
    receiver.deliver(payload)
  }
}

final class ServiceListener: NSObject, NSXPCListenerDelegate {
  private let scheduler = ServiceScheduler()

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
    GPU.metallib = library
    Memory.cacheLimit =
      ProcessInfo.processInfo.physicalMemory <= 24 * 1024 * 1024 * 1024
      ? 64 * 1024 * 1024 : 256 * 1024 * 1024
    let delegate = ServiceListener()
    let pressure = delegate.watchMemory()
    let listener = NSXPCListener.service()
    listener.delegate = delegate
    withExtendedLifetime((delegate, pressure)) { listener.resume() }
  }
}
