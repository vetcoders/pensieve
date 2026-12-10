import Foundation
import PensieveMLXContract

@main
struct Smoke {
  enum Failure: Error {
    case usage, timeout, emptyResult, wrongProcess, missingPreemption
  }

  static let client = PensieveMLXClient()

  static func main() async {
    do {
      try await run()
    } catch {
      FileHandle.standardError.write(Data("PensieveMLXSmoke: \(error)\n".utf8))
      exit(EXIT_FAILURE)
    }
  }

  private static func run() async throws {
    let args = CommandLine.arguments
    if args.dropFirst().first == "--dictation" {
      try await DictationSmoke.run(Array(args.dropFirst(2)))
      return
    }
    guard args.count == 4 else {
      print("usage: PensieveMLXSmoke speech-f32le-16k.pcm owner/whisper-model owner/llm-model")
      throw Failure.usage
    }
    let bytes = try Data(contentsOf: URL(fileURLWithPath: args[1]))
    guard bytes.count.isMultiple(of: MemoryLayout<Float>.size) else { throw Failure.usage }
    let pcm = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let clock = ContinuousClock()
    try await withThrowingTaskGroup(of: Void.self) { tasks in
      tasks.addTask {
        try await Task.sleep(for: .seconds(180))
        throw Failure.timeout
      }
      tasks.addTask {
        let start = clock.now
        let ping = try await pid()
        let generation = MLXRequest(
          operation: .generate(
            prompt: "Write a long guide to autumn gardening in English.", images: [],
            maxTokens: 4096), model: args[3])
        let first = AsyncStream<Int32>.makeStream()
        let text = Task {
          var process: Int32?
          var firstChunk = true
          defer { first.continuation.finish() }
          do {
            for try await event in client.events(for: generation) {
              switch event {
              case .pid(let value): process = value
              case .text(let token) where !token.isEmpty && firstChunk:
                firstChunk = false
                print("first LLM chunk after \(start.duration(to: clock.now))")
                if let process { first.continuation.yield(process) }
              default: break
              }
            }
          } catch MLXServiceError.preempted {
            return true
          }
          return false
        }
        defer { text.cancel() }
        var started = first.stream.makeAsyncIterator()
        guard
          await withTaskCancellationHandler(
            operation: {
              await started.next()
            }, onCancel: { text.cancel() }) == ping
        else { throw Failure.wrongProcess }
        let audioStart = clock.now
        let speech = MLXRequest(
          operation: .transcribe(pcm16kMono: pcm, language: .english, hotwords: []),
          model: args[2], residencyHint: .evictAfter)
        var transcript = false
        for try await event in client.events(for: speech) {
          switch event {
          case .pid(let value) where value != ping: throw Failure.wrongProcess
          case .transcription(let value, _, let words) where !value.isEmpty:
            transcript = true
            print(
              "STT returned \(value.count) characters and \(words.count) words after \(audioStart.duration(to: clock.now))"
            )
          default: break
          }
        }
        guard transcript else { throw Failure.emptyResult }
        guard try await text.value else { throw Failure.missingPreemption }

        let receiving = AsyncStream<Void>.makeStream()
        let cancelled = Task {
          defer { receiving.continuation.finish() }
          for try await event in client.events(for: generation) {
            if case .text = event { receiving.continuation.yield(()) }
          }
        }
        var chunks = receiving.stream.makeAsyncIterator()
        defer { cancelled.cancel() }
        guard
          await withTaskCancellationHandler(
            operation: {
              await chunks.next()
            }, onCancel: { cancelled.cancel() }) != nil
        else { throw Failure.emptyResult }
        cancelled.cancel()
        _ = await cancelled.result
        let reconnect = try await pid()
        guard reconnect == ping else { throw Failure.wrongProcess }
        let guided = MLXRequest(
          operation: .generate(
            prompt: "Return an object with ready set to true.", images: [], maxTokens: 64,
            jsonSchema:
              #"{"type":"object","properties":{"ready":{"const":true}},"required":["ready"],"additionalProperties":false}"#
          ),
          model: args[3], residencyHint: .evictAfter)
        var json = ""
        for try await event in client.events(for: guided) {
          if case .text(let token) = event { json += token }
        }
        let payload = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Bool]
        guard payload == ["ready": true] else { throw Failure.emptyResult }
        print(
          "PASS on PID \(ping): audio preemption, mid-stream cancellation, fresh XPC connection and guided JSON"
        )
      }
      defer { tasks.cancelAll() }
      try await tasks.next()
    }
  }

  private static func pid() async throws -> Int32 {
    var process: Int32?
    for try await event in client.events(for: MLXRequest(operation: .ping, model: "")) {
      if case .pid(let value) = event { process = value }
    }
    guard let process else { throw Failure.wrongProcess }
    return process
  }
}
