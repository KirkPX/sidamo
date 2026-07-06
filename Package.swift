// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Sidamo",
    platforms: [.macOS(.v13)],
    targets: [
        // All logic lives here so it can be unit-tested without a GUI.
        .target(name: "SidamoCore"),
        // Thin AppKit shell: menu bar item + power assertion + CLI entry.
        .executableTarget(name: "Sidamo", dependencies: ["SidamoCore"]),
        .testTarget(name: "SidamoCoreTests", dependencies: ["SidamoCore"]),
    ]
)
