import CoreImage
import Foundation
import HuggingFace
import MLX
import MLXAudioTTS
import MLXAudioVAD
import MLXEmbedders
import MLXGuidedGeneration
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import MLXVLM
import MLXWhisper
import PensieveMLXContract
import Tokenizers

actor ServiceModels {
  private enum Kind: Equatable { case whisper, language, vision, embedding, vad, tts }
  private enum Model {
    case whisper(WhisperEngine)
    case language(ModelContainer)
    case embedding(EmbedderModelContainer)
    case vad(SileroVAD)
    case tts(KokoroModel)
  }

  private var resident: (id: String, kind: Kind, model: Model)?

  func run(_ request: MLXRequest, emit: @Sendable (MLXEvent) -> Void) async throws {
    try Task.checkCancellation()
    defer {
      if request.residencyHint == .evictAfter || Task.isCancelled {
        resident = nil
        Memory.clearCache()
      }
    }
    switch request.operation {
    case .ping:
      return
    case .transcribe(let pcm, let language, let hotwords):
      try validate(pcm)
      guard hotwords.count <= 64, hotwords.allSatisfy({ $0.utf8.count <= 256 }) else {
        throw MLXServiceError.invalidRequest
      }
      guard case .whisper(let model) = try await load(request.model, kind: .whisper) else {
        throw MLXServiceError.modelUnavailable
      }
      let options = WhisperTranscriptionOptions(
        language: language.whisperCode, alignWords: true,
        hotwords: hotwords.map { .init(term: $0, boost: 2) })
      let result = try await model.transcribe(pcm16kMono: pcm, options: options)
      try Task.checkCancellation()
      emit(
        .transcription(
          text: result.text, language: language.tag(detected: result.detectedLanguage),
          words: result.segments.flatMap { segment in
            (segment.words ?? []).map { MLXWord(text: $0.word, start: $0.start, end: $0.end) }
          }))
    case .generate(let prompt, let imageData, let maxTokens, let jsonSchema):
      guard !prompt.isEmpty, prompt.utf8.count <= 512_000, (1...4096).contains(maxTokens),
        imageData.count <= 8, jsonSchema.map({ $0.utf8.count <= 32_000 }) ?? true
      else { throw MLXServiceError.invalidRequest }
      let images = try imageData.map { data in
        guard let image = CIImage(data: data), image.extent.width <= 8192,
          image.extent.height <= 8192
        else { throw MLXServiceError.invalidRequest }
        return UserInput.Image.ciImage(image)
      }
      guard
        case .language(let model) = try await load(
          request.model, kind: images.isEmpty ? .language : .vision)
      else { throw MLXServiceError.modelUnavailable }
      try await generate(
        model, prompt: prompt, images: images, maxTokens: maxTokens, jsonSchema: jsonSchema,
        emit: emit)
    case .embed(let text):
      guard !text.isEmpty, text.utf8.count <= 32_000 else { throw MLXServiceError.invalidRequest }
      guard case .embedding(let model) = try await load(request.model, kind: .embedding) else {
        throw MLXServiceError.modelUnavailable
      }
      let vector = await model.perform { context in
        let tokens = Array(context.tokenizer.encode(text: text, addSpecialTokens: true).prefix(512))
        let input = MLXArray(tokens).expandedDimensions(axis: 0)
        let mask = MLXArray.ones(like: input)
        let output = context.model(
          input, positionIds: nil, tokenTypeIds: nil, attentionMask: mask)
        return context.pooling(output, mask: mask, normalize: true, applyLayerNorm: true)
          .asArray(Float.self)
      }
      try Task.checkCancellation()
      emit(.embedding(vector))
    case .detectSpeech(let pcm):
      try validate(pcm)
      guard case .vad(let model) = try await load(request.model, kind: .vad) else {
        throw MLXServiceError.modelUnavailable
      }
      let ranges = try model.getSpeechTimestamps(MLXArray(pcm), sampleRate: 16_000)
      try Task.checkCancellation()
      emit(.speechRanges(ranges.map { Double($0.start) / 16_000..<Double($0.end) / 16_000 }))
    case .synthesize(let text, let voice, let language):
      guard !text.isEmpty, text.utf8.count <= 4000,
        !voice.isEmpty, voice.utf8.count <= 64,
        voice.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
        !language.isEmpty, language.utf8.count <= 16
      else { throw MLXServiceError.invalidRequest }
      guard case .tts(let model) = try await load(request.model, kind: .tts) else {
        throw MLXServiceError.modelUnavailable
      }
      // Await the synthesis itself so cancellation never overlaps another
      // model with still-running audio kernels from a detached stream producer.
      let samples = try await model.generate(
        text: text, voice: voice, refAudio: nil, refText: nil, language: language,
        generationParameters: model.defaultGenerationParameters
      ).asArray(Float.self)
      try Task.checkCancellation()
      for start in stride(from: 0, to: samples.count, by: model.sampleRate) {
        try Task.checkCancellation()
        emit(
          .pcm(
            samples: Array(samples[start..<min(start + model.sampleRate, samples.count)]),
            sampleRate: model.sampleRate))
      }
    }
  }

  private func validate(_ pcm: [Float]) throws {
    guard !pcm.isEmpty, pcm.count <= 28 * 16_000, pcm.allSatisfy(\.isFinite) else {
      throw MLXServiceError.invalidRequest
    }
  }

  private func load(_ id: String, kind: Kind) async throws -> Model {
    if let resident, resident.id == id, resident.kind == kind { return resident.model }
    self.resident = nil
    Memory.clearCache()
    let directory = try await modelDirectory(id, requiresTokenizer: kind == .whisper)
    try Task.checkCancellation()
    try verifyMemoryBeforeLoad()
    let model: Model
    switch kind {
    case .whisper:
      model = .whisper(try WhisperEngine(weightsDirectory: directory))
    case .language:
      model = .language(
        try await LLMModelFactory.shared.loadContainer(
          from: directory, using: #huggingFaceTokenizerLoader()))
    case .vision:
      model = .language(
        try await VLMModelFactory.shared.loadContainer(
          from: directory, using: #huggingFaceTokenizerLoader()))
    case .embedding:
      model = .embedding(
        try await EmbedderModelFactory.shared.loadContainer(
          from: directory, using: #huggingFaceTokenizerLoader()))
    case .vad:
      model = .vad(try SileroVAD.fromModelDirectory(directory))
    case .tts:
      model = .tts(try await KokoroModel.fromModelDirectory(directory))
    }
    try Task.checkCancellation()
    resident = (id, kind, model)
    return model
  }

  private func verifyMemoryBeforeLoad() throws {
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/memory_pressure")
    probe.arguments = ["-Q"]
    let output = Pipe()
    probe.standardOutput = output
    probe.standardError = FileHandle.nullDevice
    do { try probe.run() } catch { throw MLXServiceError.memoryPressure }
    let report = output.fileHandleForReading.readDataToEndOfFile()
    probe.waitUntilExit()
    guard probe.terminationStatus == 0,
      let percentLine = String(decoding: report, as: UTF8.self).split(separator: "\n")
        .first(where: { $0.hasPrefix("System-wide memory free percentage: ") }),
      let percent = Int(percentLine.split(separator: " ").last?.dropLast() ?? ""),
      percent >= 15
    else { throw MLXServiceError.memoryPressure }
  }

  private func generate(
    _ model: ModelContainer, prompt: String, images: sending [UserInput.Image], maxTokens: Int,
    jsonSchema: String?, emit: @Sendable (MLXEvent) -> Void
  ) async throws {
    let input = try await model.prepare(input: UserInput(prompt: prompt, images: images))
    try Task.checkCancellation()
    var parameters = MLXLMCommon.GenerateParameters(maxTokens: maxTokens, temperature: 0)
    parameters.kvBits = 8
    if let jsonSchema {
      let tokenizer = await model.tokenizer
      let configuration = await model.configuration
      guard let eos = tokenizer.eosTokenId, let grammarEOS = Int32(exactly: eos) else {
        throw MLXServiceError.modelUnavailable
      }
      var stops = Set([eos])
      stops.formUnion(configuration.eosTokenIds)
      for token in configuration.extraEOSTokens {
        if let stop = tokenizer.convertTokenToId(token) { stops.insert(stop) }
      }
      let vocabulary = TokenizerVocabExtractor.extractForGrammar(from: tokenizer)
      let grammarTokenizer = try GrammarTokenizer(
        vocab: vocabulary.vocab, vocabType: vocabulary.vocabType,
        eosTokenId: grammarEOS, stopTokenIds: stops.sorted())
      let constraint = try GrammarConstraint(
        tokenizer: grammarTokenizer, jsonSchema: jsonSchema, anyWhitespace: false)
      try await model.perform(nonSendable: input) { context, prepared in
        try Task.checkCancellation()
        defer { Stream.defaultStream.synchronize() }
        _ = try GuidedGenerationLoop.run(
          input: prepared, context: context, constraint: constraint, maxTokens: maxTokens,
          vocabSize: grammarTokenizer.vocabSize, kvBits: 8
        ) { chunk in
          guard !Task.isCancelled else { return false }
          emit(.text(chunk))
          return true
        }
      }
      try Task.checkCancellation()
      return
    }
    let (stream, producer) = try await model.generateTask(input: input, parameters: parameters)
    try await withTaskCancellationHandler {
      for await event in stream {
        if Task.isCancelled { break }
        if case .chunk(let text) = event { emit(.text(text)) }
      }
      await producer.value
      try Task.checkCancellation()
    } onCancel: {
      producer.cancel()
    }
  }

  private func modelDirectory(_ id: String, requiresTokenizer: Bool) async throws -> URL {
    guard let repo = Repo.ID(rawValue: id) else { throw MLXServiceError.invalidRequest }
    let cache = HubCache.default
    let hub = HubClient(cache: cache)
    let cached = cache.cachedFilePath(
      repo: repo, kind: .model, revision: "main", filename: "config.json")
    let config: URL
    if let cached {
      config = cached
    } else {
      config = try await hub.downloadFile(at: "config.json", from: repo)
    }
    try probe(config)
    let directory = config.deletingLastPathComponent()
    let files = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    let hasTokenizer = files.contains { $0.lastPathComponent == "tokenizer.json" }
    if cached != nil, !requiresTokenizer || hasTokenizer,
      files.contains(where: { $0.pathExtension == "safetensors" })
    {
      for file in files where file.pathExtension == "safetensors" { try probe(file) }
      return directory
    }
    let snapshot = try await hub.downloadSnapshot(
      of: repo, matching: ["*.json", "*.safetensors", "*.npz", "*.txt", "*.model", "*.pt"])
    try probe(snapshot.appendingPathComponent("config.json"))
    if requiresTokenizer { try probe(snapshot.appendingPathComponent("tokenizer.json")) }
    return snapshot
  }

  private func probe(_ file: URL) throws {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    guard try handle.read(upToCount: 1)?.count == 1 else { throw MLXServiceError.modelUnavailable }
  }
}
