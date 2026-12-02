// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AntigravityProxyLauncher",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "AntigravityProxyLauncher", targets: ["AntigravityProxyLauncher"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.3")
    ],
    targets: [
        .executableTarget(
            name: "AntigravityProxyLauncher",
            dependencies: [
                .product(name: "Yams", package: "Yams")
            ],
            path: "Sources",
            exclude: [
                "CLI"
            ],
            resources: [
                .copy("Compatibility/compatibility.json")
            ]
        )
    ]
)
