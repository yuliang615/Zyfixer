// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Zyfixer",
    platforms: [.macOS(.v12)],
    products: [
        .library(name: "ZyfixerCore", targets: ["ZyfixerCore"]),
        .library(name: "ZyfixerFakes", targets: ["ZyfixerFakes"]),
        .library(name: "ZyfixerApple", targets: ["ZyfixerApple"]),
        .library(name: "ZyfixerDictionary", targets: ["ZyfixerDictionary"]),
        .library(name: "ZyfixerUI", targets: ["ZyfixerUI"]),
        .library(name: "ZyfixerTracker", targets: ["ZyfixerTracker"]),
        .executable(name: "ZyfixerCapture", targets: ["ZyfixerCapture"]),
        .executable(name: "ZyfixerApp", targets: ["ZyfixerApp"]),
    ],
    targets: [
        .target(name: "ZyfixerCore", path: "Sources/ZyfixerCore"),
        .target(
            name: "ZyfixerFakes",
            path: "Sources/ZyfixerFakes",
            publicHeadersPath: ".",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .target(
            name: "ZyfixerApple",
            dependencies: ["ZyfixerCore", "ZyfixerFakes"],
            path: "Sources/ZyfixerApple"
        ),
        .target(
            name: "ZyfixerDictionary",
            dependencies: ["ZyfixerCore", "ZyfixerApple"],
            path: "Sources/ZyfixerDictionary"
        ),
        .target(
            name: "ZyfixerUI",
            dependencies: ["ZyfixerCore", "ZyfixerApple", "ZyfixerDictionary"],
            path: "Sources/ZyfixerUI"
        ),
        .target(
            name: "ZyfixerTracker",
            dependencies: ["ZyfixerCore", "ZyfixerApple", "ZyfixerDictionary", "ZyfixerUI"],
            path: "Sources/ZyfixerTracker"
        ),
        .executableTarget(
            name: "ZyfixerCapture",
            dependencies: ["ZyfixerCore", "ZyfixerFakes", "ZyfixerApple", "ZyfixerDictionary", "ZyfixerUI", "ZyfixerTracker"],
            path: "Sources/ZyfixerCapture",
            exclude: ["Info.plist"],
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                "-Xlinker", "Sources/ZyfixerCapture/Info.plist"
            ])]
        ),
        .executableTarget(name: "ZyfixerApp", path: "Sources/ZyfixerApp"),
    ]
)
