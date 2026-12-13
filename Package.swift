// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [.strictMemorySafety()]

let package = Package(
  name: "SimpleMusicPlayer",
  platforms: [.macOS("27.0")],
  products: [
    .executable(name: "simple-music-player", targets: ["SimpleMusicPlayer"]),
    .library(name: "PlayerCore", targets: ["PlayerCore"]),
  ],
  targets: [
    .target(
      name: "PlayerCore",
      swiftSettings: strictSettings,
      linkerSettings: [.linkedFramework("AudioToolbox"), .linkedFramework("CoreAudio")]
    ),
    .executableTarget(
      name: "SimpleMusicPlayer",
      dependencies: ["PlayerCore"],
      swiftSettings: strictSettings
    ),
    .testTarget(
      name: "PlayerCoreTests",
      dependencies: ["PlayerCore"],
      swiftSettings: strictSettings,
      linkerSettings: [.linkedFramework("AudioToolbox")]
    ),
  ]
)
