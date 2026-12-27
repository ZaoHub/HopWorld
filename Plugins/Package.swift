// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HopWorldPluginSDK",
    platforms: [.macOS(.v13)],
    products: [.library(name: "HopWorldPluginSDK", targets: ["HopWorldPluginSDK"])],
    targets: [.target(name: "HopWorldPluginSDK")]
)
