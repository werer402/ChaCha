// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChaCha",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ChaCha", targets: ["ChaChaApp"])],
    targets: [
        .target(name: "ChaChaCore"),
        .executableTarget(name: "ChaChaApp", dependencies: ["ChaChaCore"]),
        .testTarget(name: "ChaChaCoreTests", dependencies: ["ChaChaCore"]),
        .target(name: "ChaChaMobileCore", path: "iOS/ChaCha",
                exclude: ["BankForms.swift", "ChaChaApp.swift", "Services.swift"], sources: ["Bank.swift"]),
        .testTarget(name: "ChaChaMobileCoreTests", dependencies: ["ChaChaMobileCore"])
    ]
)
