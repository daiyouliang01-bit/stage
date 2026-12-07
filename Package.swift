// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "MacStage",
  platforms: [
    .macOS(.v14),
  ],
  products: [
    .executable(name: "MacStage", targets: ["MacStage"]),
  ],
  targets: [
    .executableTarget(
      name: "MacStage",
      path: "macos-app/Sources",
      swiftSettings: [
        .define("MACSTAGE_DEBUG_HARNESS", .when(configuration: .debug)),
      ],
      linkerSettings: [
        .linkedLibrary("sqlite3"),
      ]
    ),
  ]
)
