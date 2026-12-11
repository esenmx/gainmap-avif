// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "gainmap-avif",
  // ISO 21496-1 gain maps are read through ImageIO from macOS 15.
  platforms: [.macOS(.v15)],
  products: [
    .executable(name: "gainmap-avif", targets: ["gainmap-avif"])
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    .package(url: "https://github.com/swiftlang/swift-subprocess", from: "1.0.3"),
  ],
  targets: [
    .target(
      name: "GainMapAVIF",
      dependencies: [.product(name: "Subprocess", package: "swift-subprocess")]
    ),
    .executableTarget(
      name: "gainmap-avif",
      dependencies: [
        "GainMapAVIF",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .testTarget(name: "GainMapAVIFTests", dependencies: ["GainMapAVIF"]),
  ]
)
