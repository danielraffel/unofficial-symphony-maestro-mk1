// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Maestro",
    platforms: [
        // The app's real minimum (Info.plist, README). With .v15 here the
        // build was stamped as a macOS 15 SDK app, so macOS drew it with the
        // older window, sidebar and control styles (trial, 2026-12-16).
        .macOS("26.0")
    ],
    products: [
        .executable(name: "MaestroApp", targets: ["MaestroApp"]),
        .executable(name: "HardwareTest", targets: ["HardwareTest"]),
        .library(name: "MaestroCore", targets: ["MaestroCore"]),
        .library(name: "MaestroDevice", targets: ["MaestroDevice"]),
    ],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")],
    targets: [
        // MARK: - App
        .executableTarget(
            name: "MaestroApp",
            dependencies: ["MaestroCore", "MaestroDevice", .product(name: "Sparkle", package: "Sparkle")],
            path: "MaestroApp",
            resources: [
                .copy("Resources/AppIcon.icns"),
                .copy("Resources/AppIconRounded.icns"),
                .copy("Resources/Terms.html"),
                .copy("Resources/Privacy.html"),
                .copy("Resources/Acknowledgements.html"),
            ],
            // SwiftPM stamps the app with its minimum as the SDK version (26.0).
            // Stamp the SDK it is built with, macOS 27, as the helper, plug-in
            // and driver are, while it still runs on macOS 26 (owner,
            // 2026-12-17). Update the second number with the Xcode SDK.
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos",
                              "-Xlinker", "26.0", "-Xlinker", "27.3"]),
            ]
        ),

        // MARK: - Core domain model + business logic
        .target(
            name: "MaestroCore",
            path: "MaestroCore"
        ),

        // MARK: - Device communication abstraction
        .target(
            name: "MaestroDevice",
            dependencies: ["MaestroCore"],
            path: "MaestroDevice",
            linkerSettings: [
                .linkedFramework("IOUSBHost", .when(platforms: [.macOS])),
                .linkedFramework("IOKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreAudio", .when(platforms: [.macOS])),
            ]
        ),

        // MARK: - C shim for deprecated CoreAudio APIs
        .target(
            name: "LegacyCoreAudio",
            path: "LegacyCoreAudio",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreAudio", .when(platforms: [.macOS])),
            ]
        ),

        // MARK: - Hardware Test CLI
        .executableTarget(
            name: "HardwareTest",
            dependencies: ["MaestroCore", "MaestroDevice", "LegacyCoreAudio"],
            path: "HardwareTest",
            linkerSettings: [
                .linkedFramework("CoreAudio", .when(platforms: [.macOS])),
            ]
        ),

        // MARK: - Tests
        .testTarget(
            name: "MaestroCoreTests",
            dependencies: ["MaestroCore"],
            path: "Tests/MaestroCoreTests"
        ),
        // Layout checks for app views that need no AppState or hardware.
        .testTarget(
            name: "MaestroAppTests",
            dependencies: ["MaestroApp", "MaestroCore"],
            path: "Tests/MaestroAppTests",
            resources: [.copy("USBRestore-v6.trace"), .copy("USBRouteScenarios-v6.trace")]
        ),
        .testTarget(
            name: "MaestroDeviceTests",
            dependencies: ["MaestroDevice"],
            path: "Tests/MaestroDeviceTests"
        ),
    ]
)
