// swift-tools-version: 6.0
import PackageDescription

// SheepRemote — SheepTerm's remote desktop: RDP and VNC (RFB), written from the protocol documents, no third-party
// code. `SheepRemoteCore` = the engines, sans-I/O like SheepSSH, on every platform (swift-crypto stands in for CryptoKit
// off the Mac, as in SheepSSH; big numbers and AES-CBC are SheepSSH's own). `SheepRemote` = the Mac's socket, TLS and view; Windows and Linux bring their own.
#if os(macOS)
let crypto: [Package.Dependency] = [], cryptoTarget: [Target.Dependency] = []
let mac: [Target] = [
    .target(name: "SheepRemote", dependencies: ["SheepRemoteCore"], swiftSettings: [.swiftLanguageMode(.v6)]),
    // Tests only: the system's zlib, the oracle for our own Inflate.
    .systemLibrary(name: "CZ", path: "Tests/CZ"),
    .testTarget(name: "SheepRemoteTests", dependencies: ["SheepRemote", "SheepRemoteCore", "CZ", .product(name: "SheepSSH", package: "SheepSSH")], swiftSettings: [.swiftLanguageMode(.v5)]),
]
let macProducts: [Product] = [.library(name: "SheepRemote", targets: ["SheepRemote"])]
#else
let crypto: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0")]
let cryptoTarget: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
let mac: [Target] = [], macProducts: [Product] = []
#endif

let package = Package(
    name: "SheepRemote",
    platforms: [.macOS("26.0")],
    products: [.library(name: "SheepRemoteCore", targets: ["SheepRemoteCore"])] + macProducts,
    dependencies: crypto + [.package(path: "../SheepSSH")],
    targets: [.target(name: "SheepRemoteCore", dependencies: cryptoTarget + [.product(name: "SheepSSH", package: "SheepSSH")], swiftSettings: [.swiftLanguageMode(.v6)])] + mac
)
