// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Argent",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "argent-spike", targets: ["ArgentSpike"]),
        .executable(name: "Argent", targets: ["ArgentApp"]),
        .executable(name: "argent-remove", targets: ["ArgentRemoveHelper"]),
        .executable(name: "argent-agent-fixture", targets: ["ArgentAgentFixture"]),
        .executable(name: "argent-channel-probe", targets: ["ArgentChannelProbe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(
            name: "ArgentCore",
            resources: [.copy("Resources")]
        ),
        .executableTarget(
            name: "ArgentSpike",
            dependencies: ["ArgentCore", "ArgentRoll"]
        ),
        .target(
            name: "ArgentRoll",
            dependencies: ["ArgentCore"]
        ),
        .target(name: "ArgentAgent"),
        .executableTarget(name: "ArgentAgentFixture", dependencies: ["ArgentAgent"]),
        .executableTarget(name: "ArgentChannelProbe", dependencies: ["ArgentAgent"]),
        .executableTarget(
            name: "ArgentApp",
            dependencies: [
                "ArgentCore",
                "ArgentRoll",
                "ArgentAgent",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.copy("Resources")]
        ),
        .executableTarget(
            name: "ArgentRemoveHelper",
            dependencies: ["ArgentCore"]
        ),
        .testTarget(
            name: "ArgentRemoveHelperTests",
            dependencies: ["ArgentRemoveHelper", "ArgentRoll"]
        ),
        .testTarget(
            name: "ArgentCoreTests",
            dependencies: ["ArgentCore"],
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "ArgentRollTests",
            dependencies: ["ArgentRoll"]
        ),
        .testTarget(
            name: "ArgentAppTests",
            dependencies: ["ArgentApp", "ArgentTestSupport"]
        ),
        .target(name: "ArgentTestSupport", dependencies: ["ArgentCore"], path: "Tests/ArgentTestSupport"),
        .testTarget(name: "ArgentAgentProtocolTests", dependencies: ["ArgentAgent"], exclude: ["Replay"]),
        .testTarget(
            name: "ArgentAgentHandlerTests",
            dependencies: ["ArgentApp", "ArgentAgent", "ArgentCore", "ArgentRoll", "ArgentTestSupport"]
        ),
        .testTarget(
            name: "ArgentRemoveTests",
            dependencies: ["ArgentApp"]
        ),
    ]
)
