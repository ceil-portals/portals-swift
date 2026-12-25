// swift-tools-version: 6.0
// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import PackageDescription

// The limits the package builds the portals core with. Every C target uses them: the C library's own files, and the
// file that creates a core for Swift, which holds a complete core by value.
let limits: [CSetting] = [
  .define("PORTAL_MAX_EXPOSED", to: "4"),
  .define("PORTAL_MAX_CONNECTIONS", to: "64"),
  .define("PORTAL_QUEUE_SIZE", to: "16384"),
  .define("PORTAL_FRAME_SIZE", to: "16384"),
  // How many levels deep the JSON packager converts a value. It is also the highest `maxDepth` that `PortalsCore`
  // accepts, so every value that a core can send has a JSON form. With a higher number, Swift needs more stack to
  // release a value.
  .define("PORTAL_JSON_DEPTH", to: "512"),
]

let package = Package(
  name: "CeilPortals",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [
    // The portals core in C, run from Swift, with an in-memory medium and the ethers that need only Foundation:
    // over two named pipes, to a program this side starts, over a USB serial port, and to a portal over HTTP.
    .library(name: "CeilPortals", targets: ["CeilPortals"]),
    // The Bluetooth LE ether, as a separate product, so that an app without Bluetooth does not link CoreBluetooth.
    .library(name: "CeilPortalsBle", targets: ["CeilPortalsBle"]),
    // End-to-end encryption for an ether that sends its frames through a relay. It depends on no other target.
    .library(name: "CeilPortalsE2EE", targets: ["CeilPortalsE2EE"]),
  ],
  targets: [
    // The portals core in C: the C library's own files, from its repository, a git submodule in `portals-c`.
    .target(
      name: "CPortalsCore", path: "portals-c/core", sources: ["src/portals.c", "src/cbor.c"],
      publicHeadersPath: "src", cSettings: limits),
    // The JSON packager in C, from the same repository: it converts frames between the core's bytes and JSON text,
    // for an ether whose medium carries text.
    .target(
      name: "CPortalsJson", dependencies: ["CPortalsCore"], path: "portals-c/packager-json",
      sources: ["src/portals_json.c"], publicHeadersPath: "src", cSettings: limits),
    // The shim that creates a core for Swift, with this package's function table.
    .target(name: "CPortals", dependencies: ["CPortalsCore"], cSettings: limits),
    .target(
      name: "CeilPortals", dependencies: ["CPortals", "CPortalsJson"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .target(name: "CeilPortalsBle", dependencies: ["CeilPortals"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .target(name: "CeilPortalsE2EE", swiftSettings: [.swiftLanguageMode(.v5)]),
    .executableTarget(name: "CeilPortalsTry", dependencies: ["CeilPortals"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .executableTarget(
      name: "CeilPortalsChecks", dependencies: ["CeilPortals", "CeilPortalsBle"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(
      name: "CeilPortalsTests", dependencies: ["CeilPortals", "CeilPortalsBle"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(
      name: "CeilPortalsE2EETests", dependencies: ["CeilPortalsE2EE"], swiftSettings: [.swiftLanguageMode(.v5)]),
  ]
)
