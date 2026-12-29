// swift-tools-version:5.9
import PackageDescription

var targets: [Target] = [
    .target(name: "SnipItCore"),
    .testTarget(name: "SnipItCoreTests", dependencies: ["SnipItCore"], resources: [.copy("Fixtures")]),
]
var products: [Product] = [.library(name: "SnipItCore", targets: ["SnipItCore"])]

// The SwiftUI app only builds on a Mac. The core and its tests build anywhere.
#if os(macOS)
targets.append(.executableTarget(name: "SnipIt", dependencies: ["SnipItCore"]))
products.append(.executable(name: "SnipIt", targets: ["SnipIt"]))
#endif

let package = Package(
    name: "SnipIt",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
