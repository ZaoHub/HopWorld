// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HopWorld-Exchange",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "HopWorldPluginSDK", path: "../../Plugins")],
    targets: [
        .executableTarget(name: "ExchangeService", dependencies: [
            .product(name: "HopWorldPluginSDK", package: "HopWorldPluginSDK")
        ])
    ]
)
