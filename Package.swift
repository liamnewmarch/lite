// swift-tools-version:6.0
import PackageDescription

// Lite — [Li]am's [T]erminal [E]mulator.
// Apple Silicon / macOS 27+ only. Dependencies are git submodules, nothing is fetched:
// SwiftTerm (Vendor/SwiftTerm) is compiled as a target below; swift-toml
// (Vendor/swift-toml, MIT, Mattt; TOML 1.1 via a bundled toml++) is a local package.
let package = Package(
    name: "Lite",
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(path: "Vendor/swift-toml"),
    ],
    targets: [
        // SwiftTerm (MIT, Miguel de Icaza): the VT parser + screen state only; its views are
        // never used. Imported only by Sources/TermCore/SwiftTermEngine.swift (the engine) and
        // Sources/Lite/TerminalView+Keyboard.swift (its keyboard router).
        // Built from the submodule with this manifest rather than upstream's, which would
        // pull in swift-png, swift-argument-parser and swift-docc-plugin (none used on macOS).
        // Sources/SwiftTermBridge is Lite's own, compiled into the module (by the plugin,
        // since a target's sources must live under its path) so it can use internal API
        // (scrolling). Upstream's files are never edited.
        .target(
            name: "SwiftTerm",
            path: "Vendor/SwiftTerm/Sources/SwiftTerm",
            exclude: ["Documentation.docc", "Mac/README.md", "Apple/Metal/Shaders.metal", "iOS"],
            // Upstream warnings (mostly in its unused AppKit view) aren't ours to fix.
            swiftSettings: [.unsafeFlags(["-suppress-warnings"])],
            // Generates upstream's build info + terminfo table, and adds Sources/SwiftTermBridge.
            plugins: ["SwiftTermBuildInfo"]
        ),
        .executableTarget(
            name: "SwiftTermBuildInfoGenerator",
            path: "Vendor/SwiftTerm/Sources/SwiftTermBuildInfoGenerator"
        ),
        .plugin(
            name: "SwiftTermBuildInfo",
            capability: .buildTool(),
            dependencies: ["SwiftTermBuildInfoGenerator"]
        ),

        // forkpty + execve in C: Swift can't fork safely.
        .target(name: "CPty", path: "Sources/CPty"),

        // Terminal model + PTY. No AppKit/Metal.
        .target(
            name: "TermCore",
            dependencies: ["CPty", "SwiftTerm", .product(name: "TOML", package: "swift-toml")],
            path: "Sources/TermCore"
        ),

        // Metal + CoreText renderer. Shaders live in Resources/Shaders.metal (compiled at launch).
        .target(
            name: "TermRender",
            dependencies: ["TermCore"],
            path: "Sources/TermRender",
            linkerSettings: [
                .linkedFramework("Metal"), .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"), .linkedFramework("AppKit"),
            ]
        ),

        .executableTarget(
            name: "Lite",
            // SwiftTerm here only for its keyboard router (TerminalView+Keyboard.swift).
            dependencies: ["TermCore", "TermRender", "SwiftTerm", .product(name: "TOML", package: "swift-toml")],
            path: "Sources/Lite",
            linkerSettings: [.linkedFramework("AppKit")]
        ),

        .testTarget(name: "TermCoreTests", dependencies: ["TermCore"], path: "Tests/TermCoreTests"),
    ]
)
