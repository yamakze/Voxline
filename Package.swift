// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Voxline",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "Voxline", targets: ["VoxlineApp"])],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift", revision: "1e2a163736dfa5a198e637ae44c114e1c6d5cc2d"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")
    ],
    targets: [
        .target(name: "VoxlineCore", path: "Sources/Voxline/Core", resources: [.process("Resources")]),
        .binaryTarget(name: "CTinyASR", path: ".build/tinyasr/CTinyASR.xcframework"),
        .target(name: "VoxlineTinyASR", dependencies: ["VoxlineCore", "CTinyASR"], path: "Sources/Voxline/TinyASR",
                resources: [.process("Resources")]),
        .target(name: "VoxlineMedia", dependencies: ["VoxlineCore"], path: "Sources/Voxline/Media", resources: [.process("Resources")]),
        .target(name: "VoxlineTranslation", dependencies: ["VoxlineCore"], path: "Sources/Voxline/Translation", resources: [.process("Resources")]),
        .target(name: "VoxlineWhisperKit", dependencies: ["VoxlineCore", .product(name: "WhisperKit", package: "argmax-oss-swift")], path: "Sources/Voxline/WhisperKit", resources: [.process("Resources")]),
        .target(name: "VoxlineWorkflow", dependencies: ["VoxlineTinyASR", "VoxlineCore", "VoxlineMedia", "VoxlineWhisperKit", "VoxlineTranslation"], path: "Sources/Voxline/Workflow", resources: [.process("Resources")]),
        .executableTarget(name: "VoxlineApp", dependencies: ["VoxlineTinyASR", "VoxlineCore", "VoxlineMedia", "VoxlineWhisperKit", "VoxlineTranslation", "VoxlineWorkflow", .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS]))], path: "Sources/Voxline/App", resources: [.process("Resources")], linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"], .when(platforms: [.macOS]))]),
        .testTarget(name: "VoxlineBenchmarks", dependencies: ["VoxlineTinyASR", "VoxlineApp", "VoxlineCore", "VoxlineMedia", "VoxlineTranslation", "VoxlineWhisperKit", "VoxlineWorkflow"]),
        .testTarget(name: "VoxlineTranslationTests", dependencies: ["VoxlineTranslation", "VoxlineCore", "VoxlineMedia"]),
        .testTarget(name: "VoxlineCoreTests", dependencies: ["VoxlineCore"]),
        .testTarget(name: "VoxlineMediaTests", dependencies: ["VoxlineMedia", "VoxlineCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VoxlineAppTests", dependencies: ["VoxlineTinyASR", "VoxlineApp", "VoxlineCore", "VoxlineMedia", "VoxlineTranslation", "VoxlineWhisperKit", "VoxlineWorkflow"]),
        .testTarget(name: "VoxlineWorkflowTests", dependencies: ["VoxlineWorkflow", "VoxlineCore", "VoxlineMedia", "VoxlineTinyASR", "VoxlineWhisperKit", "VoxlineTranslation"]),
        .testTarget(name: "VoxlineTinyASRTests", dependencies: ["VoxlineTinyASR", "VoxlineCore"]),
        .testTarget(name: "VoxlineWhisperKitTests", dependencies: ["VoxlineWhisperKit"])
    ]
)
