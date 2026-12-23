// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "HappyLauncher",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "HappyLauncher", targets: ["HappyLauncher"])
    ],
    targets: [
        .executableTarget(name: "HappyLauncher", resources: [.copy("Mermaid"), .copy("InstallTranslation.sh")]),
        .testTarget(name: "HappyLauncherTests", dependencies: ["HappyLauncher"])
    ]
)
