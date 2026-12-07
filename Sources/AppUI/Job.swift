import Foundation
import UniformTypeIdentifiers
import Core

enum JobStatus: Equatable {
    case waiting
    case preparing(Double)
    case uploading(Double)
    case processing(Double?)
    case waitingRateLimit(until: Date)
    case done(URL)
    case failed(String)
    case cancelled

    /// Not finished yet (waiting or running).
    var isActive: Bool {
        switch self {
        case .waiting, .preparing, .uploading, .processing, .waitingRateLimit: return true
        case .done, .failed, .cancelled: return false
        }
    }

    var isRunning: Bool { isActive && self != .waiting }
}

struct Job: Identifiable, Equatable {
    let id = UUID()
    let input: URL
    /// Snapshot of the user's choices at the moment the file was added.
    let options: TranscriptionOptions
    var status: JobStatus = .waiting
    /// Set when the job starts running.
    var progress: JobProgress?
    /// The text could only be saved in the app's own folder (no access to the folder of the original).
    var savedInAppFolderOnly = false
    var startedAt: Date?
    var finishedAt: Date?

    var fileName: String { input.lastPathComponent }
}

// MARK: - Which files are accepted

enum MediaFilter {
    /// Extensions macOS may not map to audio/video types by itself.
    private static let extraExtensions: Set<String> = [
        "mkv", "webm", "ogg", "oga", "opus", "flac", "wma", "wmv", "amr", "aac", "ac3",
        "m4a", "m4b", "mp3", "wav", "aif", "aiff", "caf", "mp4", "m4v", "mov", "avi",
        "3gp", "mts", "m2ts", "ts", "mpg", "mpeg", "flv"
    ]

    static func isMedia(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { return false }
        let ext = url.pathExtension.lowercased()
        if let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: ext) {
            if type.conforms(to: .audiovisualContent) || type.conforms(to: .audio) || type.conforms(to: .movie) {
                return true
            }
        }
        return extraExtensions.contains(ext)
    }

    /// Types offered in the "Choose files" panel.
    static var allowedTypes: [UTType] {
        var types: [UTType] = [.audiovisualContent, .audio, .movie]
        for ext in ["mkv", "webm", "ogg", "opus", "flac", "wma", "amr"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }
}

// MARK: - Text for the UI

enum Format {
    /// "3 min 12 s", "45 s", "1 h 05 min"
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: loc("%d h %02d min", "%d ч %02d мин"), h, m) }
        if m > 0 { return loc("\(m) min \(s) s", "\(m) мин \(s) с") }
        return loc("\(s) s", "\(s) с")
    }

    /// "2:15" or "1:02:15"
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "2:35 PM" for today, "Dec 5, 2:35 PM" for earlier days (Russian: "14:35", "5 дек, 14:35").
    static func timeOrDate(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return time(date) }
        let language = AppLanguage.current
        let f = DateFormatter()
        f.locale = language.locale
        f.dateFormat = language == .ru ? "d MMM, HH:mm" : "MMM d, h:mm a"
        return f.string(from: date)
    }

    static func time(_ date: Date) -> String {
        let language = AppLanguage.current
        let f = DateFormatter()
        f.locale = language.locale
        f.dateFormat = language == .ru ? "HH:mm" : "h:mm a"
        return f.string(from: date)
    }

    static func percent(_ v: Double) -> String { "\(Int((min(max(v, 0), 1) * 100).rounded()))%" }
}

extension Job {
    var statusText: String {
        let provider = options.provider
        switch status {
        case .waiting: return loc("Queued", "В очереди")
        case .preparing: return runningText(loc("Preparing audio…", "Готовлю звук…"))
        case .uploading: return runningText(loc("Uploading…", "Загружаю…"))
        case .processing: return runningText(loc("Transcribing…", "Расшифровываю…"))
        case .waitingRateLimit(let until):
            return loc("Waiting for the \(provider.displayName) limit — \(Format.clock(until.timeIntervalSinceNow)) left",
                       "Жду лимит \(provider.displayName) — ещё \(Format.clock(until.timeIntervalSinceNow))")
        case .done:
            if let s = startedAt, let f = finishedAt {
                let d = Format.duration(f.timeIntervalSince(s))
                return loc("Done in \(d)", "Готово за \(d)")
            }
            return loc("Done", "Готово")
        case .failed(let message): return loc("Error: \(message)", "Ошибка: \(message)")
        case .cancelled: return loc("Cancelled", "Отменено")
        }
    }

    private func runningText(_ base: String) -> String {
        guard let p = progress else { return base }
        if p.almostDone { return loc("Almost done…", "Почти готово…") }
        if let r = p.remaining { return "\(base) \(ProgressEstimator.remainingText(r))" }
        return base
    }

    /// Overall progress 0...1 (never goes back), nil if there is nothing to show.
    var progressValue: Double? {
        switch status {
        case .preparing, .uploading, .processing, .waitingRateLimit: return progress?.shown ?? 0
        default: return nil
        }
    }

    var showsProgressBar: Bool {
        switch status {
        case .preparing, .uploading, .processing, .waitingRateLimit: return true
        default: return false
        }
    }
}
