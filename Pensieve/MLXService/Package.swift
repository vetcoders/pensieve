// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "PensieveMLXService",
  platforms: [.macOS("26.2")],
  dependencies: [
    .package(path: "../Sources/MLXContract"),
    .package(
      url: "https://github.com/LibraxisAI/mlx-swift-lm.git",
      revision: "7aafb0adab60749d08f870d3501057fd2673059a"),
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
