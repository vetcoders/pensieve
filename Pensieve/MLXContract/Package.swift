// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "PensieveMLXContract",
  platforms: [.macOS(.v15)],
  products: [.library(name: "PensieveMLXContract", targets: ["PensieveMLXContract"])],
  targets: [.target(name: "PensieveMLXContract")]
)
