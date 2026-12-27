// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HopWorldPluginFixture",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "HopWorldPluginSDK", path: "../../../Plugins")],
    targets: [
        .executableTarget(name: "HopWorldPluginFixture", dependencies: [
            .product(name: "HopWorldPluginSDK", package: "HopWorldPluginSDK")
        ])
    ]
)
