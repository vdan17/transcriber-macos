import Foundation

/// Diagnostics: when the TRANSCRIBER_DEBUG_DIR environment variable is set, providers write
/// the raw service responses there. Without the variable nothing happens (the cost is one environment lookup).
enum DebugDump {
    static let environmentKey = "TRANSCRIBER_DEBUG_DIR"

    static var directoryFromEnvironment: URL? {
        guard let path = ProcessInfo.processInfo.environment[environmentKey], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Write errors are ignored on purpose: diagnostics must never break a transcription.
    static func write(_ data: Data, name: String, in dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent(name))
    }
}
