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
    dependencies: [
        // Updates (menu bar "檢查更新…", settings page). Pinned: the framework is copied into the app and signed
        // with the app's identity by the packaging script.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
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
            dependencies: [
                "ZyfixerCore", "ZyfixerFakes", "ZyfixerApple", "ZyfixerDictionary", "ZyfixerUI", "ZyfixerTracker",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/ZyfixerCapture",
            // No Info.plist linked into the program (until 2026-12-03 it carried one with only a name, for runs from
            // .build/release): inside Zyfixer.app that one hid the app's own Info.plist from Bundle.main, so the
            // program had no bundle identifier, version or update settings.
            linkerSettings: [.unsafeFlags([
                // Inside Zyfixer.app the program is Contents/MacOS/ZyfixerCapture and Sparkle.framework is in
                // Contents/Frameworks. (Run from .build/release, SwiftPM's own @loader_path finds the copy there.)
                "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
            ])]
        ),
        .executableTarget(name: "ZyfixerApp", path: "Sources/ZyfixerApp"),
    ]
)
