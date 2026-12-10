// swift-tools-version:6.2
// Pensieve — native macOS markdown editor (file-first, source-first)

import PackageDescription

let package = Package(
  name: "Pensieve",
  platforms: [
    .macOS(.v15)
  ],
  products: [
    .executable(name: "Pensieve", targets: ["Pensieve"])
  ],
  dependencies: [
    .package(path: "Sources/MLXContract"),
    .package(url: "https://github.com/apple/swift-markdown", from: "0.4.0"),
    .package(url: "https://github.com/groue/GRDB.swift", from: "6.0.0"),
  ],
  targets: [
    .executableTarget(
      name: "Pensieve",
      dependencies: [
        .product(name: "PensieveMLXContract", package: "MLXContract"),
        .product(name: "PensieveDictationAudio", package: "MLXContract"),
        .product(name: "Markdown", package: "swift-markdown"),
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      resources: [
        .copy("Resources/markdown.css"),
        .copy("Resources/gfm.css"),
        .copy("Resources/mermaid.min.js"),
        .copy("Resources/katex.min.js"),
        .copy("Resources/katex.inline.min.css"),
        // Bundled OFL theme fonts (family→files manifest in
        // BundledFonts.swift). `.copy` preserves the per-family
        // directory tree verbatim — including each family's OFL.txt
        // license next to its faces — so the runtime registrar can walk
        // it and CoreText reads genuine TrueType data. `.process` would
        // flatten/rename and is meant for image/localized assets.
        .copy("Resources/Fonts"),
      ]
    ),
    .testTarget(
      name: "PensieveTests",
      dependencies: [
        "Pensieve",
        .product(name: "GRDB", package: "GRDB.swift"),
      ]
    ),
  ],
  swiftLanguageModes: [.v6]
)
