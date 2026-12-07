// swift-tools-version:5.10
import PackageDescription

// Module layout (see docs/ARCHITECTURE.md):
//   Core        - shared types and protocols (the contract between modules). Depends on nothing.
//   AudioPrep   - audio extraction/compression with AVFoundation, splitting into chunks.
//   Providers   - Deepgram, AssemblyAI and Groq clients plus the transcript text formatter.
//   AppUI       - SwiftUI views, job queue, settings, Keychain. Depends only on Core.
//   Transcriber - the .app executable: @main and wiring of the concrete implementations.
//   transcribe-cli - command-line harness for running the pipeline without the UI.
let package = Package(
    name: "Transcriber",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "Core"),
        .target(name: "AudioPrep", dependencies: ["Core"]),
        .target(name: "Providers", dependencies: ["Core"]),
        .target(name: "AppUI", dependencies: ["Core"]),
        .executableTarget(name: "Transcriber", dependencies: ["Core", "AudioPrep", "Providers", "AppUI"]),
        .executableTarget(name: "transcribe-cli", dependencies: ["Core", "AudioPrep", "Providers"]),
        .testTarget(name: "ProvidersTests", dependencies: ["Providers", "Core"]),
        .testTarget(name: "AudioPrepTests", dependencies: ["AudioPrep", "Core"]),
        .testTarget(name: "AppUITests", dependencies: ["AppUI", "Core"]),
    ],
    swiftLanguageVersions: [.v5]
)
