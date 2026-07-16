// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacAlive",
    platforms: [.macOS(.v13)],
    targets: [
        // Pure logic + thin OS wrappers. Lives apart from the executable so it
        // can be tested without colliding with the @main symbol.
        .target(
            name: "MacAliveCore",
            path: "Sources/MacAliveCore"
        ),
        .executableTarget(
            name: "MacAlive",
            dependencies: ["MacAliveCore"],
            path: "Sources/MacAlive"
        ),
        .testTarget(
            name: "MacAliveCoreTests",
            dependencies: ["MacAliveCore"],
            path: "Tests/MacAliveCoreTests"
        ),
    ]
)
