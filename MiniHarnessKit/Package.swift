// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MiniHarnessKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v15),
    ],
    products: [
        .library(name: "MiniRuntimeSPI", targets: ["MiniRuntimeSPI"]),
        .library(name: "MiniAgentCore", targets: ["MiniAgentCore"]),
        .library(name: "MiniTerminalUI", targets: ["MiniTerminalUI"]),
        .library(name: "MiniRuntimeTesting", targets: ["MiniRuntimeTesting"]),
    ],
    targets: [
        // Target 1: Zero-dependency runtime SPI
        .target(
            name: "MiniRuntimeSPI",
            dependencies: []
        ),

        // Target 2: Pure Swift Agent harness core (strictly depends ONLY on MiniRuntimeSPI)
        .target(
            name: "MiniAgentCore",
            dependencies: ["MiniRuntimeSPI"]
        ),

        // Target 3: Runtime-agnostic terminal UI primitives (strictly depends ONLY on MiniRuntimeSPI)
        .target(
            name: "MiniTerminalUI",
            dependencies: ["MiniRuntimeSPI"]
        ),

        // Shared test support (MockRuntime + cross-backend RuntimeContractTestSuite)
        .target(
            name: "MiniRuntimeTesting",
            dependencies: ["MiniRuntimeSPI"]
        ),

        // Unit & contract test targets
        .testTarget(
            name: "MiniRuntimeSPITests",
            dependencies: ["MiniRuntimeSPI", "MiniRuntimeTesting"]
        ),
        .testTarget(
            name: "MiniAgentCoreTests",
            dependencies: ["MiniAgentCore", "MiniRuntimeSPI", "MiniRuntimeTesting"]
        ),
        .testTarget(
            name: "MiniTerminalUITests",
            dependencies: ["MiniTerminalUI", "MiniRuntimeSPI", "MiniRuntimeTesting"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
