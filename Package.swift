// swift-tools-version: 6.2
// sleepguard: keeps a MacBook awake with the lid closed while it runs.
// Author: Yaroslav Stanislavyk
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "sleepguard",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "sleepguard", targets: ["sleepguard"])
    ],
    targets: [
        .target(name: "SleepguardCore", swiftSettings: swiftSettings),
        .executableTarget(
            name: "sleepguard",
            dependencies: ["SleepguardCore"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SleepguardTests",
            dependencies: ["SleepguardCore", "sleepguard"],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
