// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "PensieveMLXService",
  platforms: [.macOS("26.2")],
  dependencies: [
    .package(path: "../Sources/MLXContract"),
    .package(
      url: "https://github.com/LibraxisAI/mlx-swift-lm.git",
      revision: "6d55f2967ce1317cad6bb4072dd188eaa0eddb2a"),
    .package(
      url: "https://github.com/LibraxisAI/mlx-audio-swift.git",
      revision: "09ff3feeac7830d7b822a10fc7c1f30a891da4d7"),
    .package(
      url: "https://github.com/Layr-Labs/mlx-swift.git",
      revision: "c633d221d627898502046714dcca677d9374a1ab"),
    .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "1.0.2"),
    .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
  ],
  targets: [
    .executableTarget(
      name: "PensieveMLXService",
      dependencies: [
        .product(name: "PensieveMLXContract", package: "MLXContract"),
        .product(name: "MLX", package: "mlx-swift"),
        .product(name: "MLXWhisper", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXVLM", package: "mlx-swift-lm"),
        .product(name: "MLXEmbedders", package: "mlx-swift-lm"),
        .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
        .product(name: "MLXGuidedGeneration", package: "mlx-swift-lm"),
        .product(name: "HuggingFace", package: "swift-huggingface"),
        .product(name: "Tokenizers", package: "swift-transformers"),
        .product(name: "MLXAudioVAD", package: "mlx-audio-swift"),
        .product(name: "MLXAudioTTS", package: "mlx-audio-swift"),
      ]),
    .executableTarget(
      name: "PensieveMLXSmoke",
      dependencies: [
        .product(name: "PensieveMLXContract", package: "MLXContract"),
        .product(name: "PensieveDictationAudio", package: "MLXContract"),
      ]),
  ]
)
