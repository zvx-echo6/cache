// swift-tools-version: 5.9

import PackageDescription

// The LiteRT-LM C API, prebuilt by Google. Same release as Android (litertlmVersion in app/android/gradle.properties); the URL and
// checksum are those of the release's own Package.swift.
let package = Package(
  name: "cache_litert",
  platforms: [
    .iOS("15.0")
  ],
  products: [
    // Flutter requires a hyphenated product name.
    .library(name: "cache-litert", targets: ["cache_litert"])
  ],
  dependencies: [],
  targets: [
    .target(
      name: "cache_litert",
      dependencies: [.target(name: "CLiteRTLM")]
    ),
    .binaryTarget(
      name: "CLiteRTLM",
      url: "https://github.com/google-ai-edge/LiteRT-LM/releases/download/v0.19.1/CLiteRTLM.xcframework.zip",
      checksum: "21cf294b3dfdd9c8166b0f7934ed392d5c69c8bfa57cd1a20e341a7d16874017"
    ),
  ]
)
