// swift-tools-version: 5.10
//
// Jot: a native macOS video annotation tool.
//
// This file tells Swift how to build the project. There are no external
// dependencies on purpose: playback, drawing, text and export all run on
// Apple's own AVFoundation, Core Graphics, Core Text and Core Image. The project
// compiles offline and will not rot when some third-party library goes quiet.

import PackageDescription

let package = Package(
    name: "Jot",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        // swift-tools-version 5.10 means this target builds in Swift 5 language
        // mode. Deliberate: Swift 6's strict concurrency checking would demand
        // a lot of ceremony for an app that does its UI work on one thread.
        .executableTarget(
            name: "Jot",
            path: "Sources/Jot"
        )
    ]
)
