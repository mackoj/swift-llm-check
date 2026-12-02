// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "swift-llm-check",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [
    .library(name: "LLMCheck", targets: ["LLMCheck"])
  ],
  dependencies: [
    // See "swift-syntax versions" in README.md for why the range is this wide.
    .package(url: "https://github.com/swiftlang/swift-syntax.git", "601.0.0"..<"700.0.0")
  ],
  targets: [
    .target(
      name: "LLMCheck",
      dependencies: [
        .product(name: "SwiftSyntax", package: "swift-syntax"),
        .product(name: "SwiftParser", package: "swift-syntax"),
      ],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "LLMCheckTests",
      dependencies: ["LLMCheck", .product(name: "SwiftSyntax", package: "swift-syntax")],
      exclude: ["Fixtures"],
      swiftSettings: strictSettings
    ),
  ],
  swiftLanguageModes: [.v6]
)

/// Settings for first-party targets. Warnings are errors only when this package is the root: SwiftPM drops warning
/// control for a remote dependency (SE-0480), so an adopter's build never fails on a warning from LLMCheck.
var strictSettings: [SwiftSetting] {
  [
    .strictMemorySafety(),  // SE-0458
    .enableUpcomingFeature("ExistentialAny"),  // SE-0335
    .enableUpcomingFeature("InternalImportsByDefault"),  // SE-0409
    .enableUpcomingFeature("MemberImportVisibility"),  // SE-0444
    .treatAllWarnings(as: .error),  // SE-0480
  ]
}
