// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Wortfang",
    platforms: [.macOS(.v14)],
    targets: [
        // Everything that does not touch the screen: reading order, sentences, translation, the word list.
        .target(name: "WortfangCore", path: "Sources/WortfangCore"),
        // The menu bar app: screen capture, text recognition, overlay, word list window.
        .executableTarget(name: "Wortfang", dependencies: ["WortfangCore"], path: "Sources/Wortfang"),
        .testTarget(name: "WortfangCoreTests", dependencies: ["WortfangCore"], path: "Tests/WortfangCoreTests"),
    ]
)
