// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "PensieveMLXContract",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "PensieveMLXContract", targets: ["PensieveMLXContract"]),
    .library(name: "PensieveDictationAudio", targets: ["PensieveDictationAudio"]),
  ],
  targets: [
    .target(name: "PensieveMLXContract"),
    .target(name: "PensieveDictationAudio", dependencies: ["PensieveMLXContract"]),
  ]
)
