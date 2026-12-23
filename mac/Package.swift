// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Skiff",
  platforms: [.macOS(.v15)],
  dependencies: [.package(url: "https://github.com/stasel/WebRTC.git", exact: "159.0.0")],
  targets: [
    .target(name: "SkiffCore", dependencies: ["WebRTC"]),
    .executableTarget(name: "Skiff", dependencies: ["SkiffCore"]),
    .executableTarget(name: "SkiffRemote", dependencies: ["SkiffCore"]),
    .executableTarget(name: "Bench", dependencies: ["SkiffCore"]),
    .testTarget(name: "SkiffCoreTests", dependencies: ["SkiffCore"]),
  ],
  swiftLanguageModes: [.v5]
)
