// swift-tools-version: 5.9
import PackageDescription

// A WireGuard peer inside the app (wireguard-go over gVisor's netstack, built by build.sh into
// OvisWireGuard.xcframework), so the app reaches PCs at home without the WireGuard app's system VPN, and without the
// Network Extension entitlement a free team cannot have. Only the app's own SSH goes through it.
let package = Package(
    name: "OvisWireGuard",
    platforms: [.iOS(.v15)],
    products: [.library(name: "OvisWireGuard", targets: ["OvisWireGuard"])],
    dependencies: [.package(path: "../OvisSshCore")],
    targets: [
        .binaryTarget(name: "OvisWireGuardC", path: "OvisWireGuard.xcframework"),
        .target(name: "OvisWireGuard", dependencies: ["OvisWireGuardC", .product(name: "OvisSshCore", package: "OvisSshCore")])
    ]
)
