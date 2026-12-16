// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "PensieveMLXService",
  platforms: [.macOS("26.2")],
  dependencies: [
    .package(path: "../Sources/MLXContract"),
    .package(
      url: "https://github.com/LibraxisAI/mlx-swift-lm.git",
      revision: "b6b7bc15ceff824aa8cc158a87274a90364219ec"),
  ],
  targets: [
    .executableTarget(
      name: "PensieveMLXService",
      dependencies: [
        .product(name: "PensieveMLXContract", package: "MLXContract"),
        .product(name: "MLXServiceContract", package: "mlx-swift-lm"),
        .product(name: "MLXServiceRuntime", package: "mlx-swift-lm"),
      ]),
    .executableTarget(
      name: "PensieveMLXSmoke",
      dependencies: [
        .product(name: "PensieveMLXContract", package: "MLXContract"),
        .product(name: "PensieveDictationAudio", package: "MLXContract"),
      ]),
  ]
)
