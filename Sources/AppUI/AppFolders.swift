import Foundation

/// Where the app keeps its own data inside ~/Library/Application Support.
///
/// Older versions used a Russian folder name. If that folder exists it keeps being used (nothing is
/// moved); otherwise the folder has an English name. The same rule applies to the transcripts subfolder.
enum AppFolders {
    static let legacyRootName = "Чипуквица"
    static let rootName = "Cheapukvitsa"
    static let legacyTranscriptsName = "Расшифровки"
    static let transcriptsName = "Transcripts"

    /// `support` is the Application Support directory; by default it is the user's Application Support directory.
    static func root(in support: URL = defaultSupport) -> URL {
        let legacy = support.appendingPathComponent(legacyRootName, isDirectory: true)
        return exists(legacy) ? legacy : support.appendingPathComponent(rootName, isDirectory: true)
    }

    /// Folder with a copy of every transcript.
    static func transcripts(in support: URL = defaultSupport) -> URL {
        let root = root(in: support)
        let legacy = root.appendingPathComponent(legacyTranscriptsName, isDirectory: true)
        return exists(legacy) ? legacy : root.appendingPathComponent(transcriptsName, isDirectory: true)
    }

    private static var defaultSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    }

    private static func exists(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
