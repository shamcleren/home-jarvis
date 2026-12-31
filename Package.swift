// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HomeJarvis",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "MiniSkydiveKit", path: "ThirdParty/MiniSkydiveKit",
                exclude: ["LICENSE"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "JarvisLink"),
        .target(name: "JarvisCore", dependencies: ["JarvisLink"]),
        .executableTarget(name: "HomeJarvis", dependencies: ["JarvisCore", "JarvisLink", "MiniSkydiveKit"]),
        .testTarget(name: "JarvisCoreTests", dependencies: ["JarvisCore", "HomeJarvis", "JarvisLink"])
    ]
)
