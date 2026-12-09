// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SnatchCam",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SnatchCore", targets: ["SnatchCore"]),
        .executable(name: "snatch", targets: ["snatch"]),
        .executable(name: "SnatchCam", targets: ["SnatchCam"]),
    ],
    dependencies: [
        .package(url: "https://github.com/getsentry/sentry-cocoa", from: "8.0.0"),
    ],
    targets: [
        .target(name: "SnatchCore"),
        .executableTarget(
            name: "snatch",
            dependencies: ["SnatchCore"],
            exclude: ["Info.plist"],
            linkerSettings: [
                // Embed an Info.plist so TCC shows usage strings for camera, mic and system audio.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/snatch/Info.plist"]),
            ]
        ),
        // The macOS app (SwiftUI). scripts/build-app.sh wraps the binary into "Snatch Cam.app".
        .executableTarget(name: "SnatchCam", dependencies: ["SnatchCore", .product(name: "Sentry", package: "sentry-cocoa")]),
        .testTarget(name: "SnatchCoreTests", dependencies: ["SnatchCore"]),
    ],
    swiftLanguageModes: [.v5]
)
