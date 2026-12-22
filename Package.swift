// swift-tools-version:6.0

import Foundation
import PackageDescription

let package = Package(
  name: "ocacli",
  platforms: [
    .macOS(.v15),
  ],
  products: [
    .executable(
      name: "ocacli",
      targets: ["ocacli"]
    ),
  ],
  dependencies: [
    .package(url: "https://github.com/PADL/AsyncLineReader", branch: "main"),
    .package(url: "https://github.com/PADL/SwiftOCA", branch: "main"),
    .package(url: "https://github.com/PADL/OcaFirmwareImageContainer", branch: "main"),
    // on main for as long as SwiftOCA is
    .package(url: "https://github.com/swhitty/FlyingFox", branch: "main"),
    .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.1.7"),
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.2.0"),
    .package(url: "https://github.com/apple/swift-algorithms", from: "1.2.0"),
    .package(url: "https://github.com/apple/swift-log", from: "1.0.0"),
    .package(url: "https://github.com/apple/swift-crypto", from: "3.10.0"),
  ],
  targets: [
    .executableTarget(
      name: "ocacli",
      dependencies: [
        "AsyncLineReader",
        "SwiftOCA",
        .product(name: "SwiftOCASecure", package: "SwiftOCA"),
        .product(name: "SwiftOCAXMI", package: "SwiftOCA"),
        "OcaFirmwareImageContainer",
        .product(name: "FlyingFox", package: "FlyingFox"),
        .product(name: "FlyingSocks", package: "FlyingFox"),
        .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
        .product(name: "Algorithms", package: "swift-algorithms"),
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: [.enableUpcomingFeature("NonisolatedNonsendingByDefault")]
    ),
    .testTarget(
      name: "ocacliTests",
      dependencies: [
        "ocacli",
        "OcaFirmwareImageContainer",
        "SwiftOCA",
        .product(name: "FlyingSocks", package: "FlyingFox"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "SwiftOCADevice", package: "SwiftOCA"),
      ]
    ),
  ],
  swiftLanguageVersions: [.v5]
)
