import Foundation
import Core

/// One finished job (done, failed or cancelled), as kept in stats.json.
struct JobStatRecord: Codable, Identifiable, Equatable {
    enum Outcome: String, Codable { case done, failed, cancelled }

    var id: UUID
    var finishedAt: Date
    var provider: ProviderID
    /// nil if unknown (e.g. failed before the audio was prepared).
    var audioSeconds: Double?
    /// Wall clock from start to finish; nil if the job never started.
    var totalSeconds: Double?
    /// Per-stage seconds (rate-limit waits not included). Only for done jobs.
    var prepareSeconds: Double?
    var uploadSeconds: Double?
    var processSeconds: Double?
    var outcome: Outcome
    /// Failed jobs only.
    var errorMessage: String?
    /// Done jobs only.
    var outputWords: Int?
    var outputChars: Int?
    var speakers: Bool
    var timestamps: Bool
    var keyterms: Bool
    /// Computed when the job finished, with the prices of that day. Groq = 0.
    var estimatedCostUSD: Double
    var waitedOnRateLimit: Bool
}

enum StatsPricing {
    /// What a finished job would cost at current list prices (approximate).
    static func cost(provider: ProviderID, audioSeconds: Double, speakers: Bool, keyterms: Bool) -> Double {
        let hours = audioSeconds / 3600
        switch provider {
        case .deepgram:
            return hours * (DeepgramLedger.pricePerHour + (keyterms ? DeepgramLedger.keytermsExtraPerHour : 0))
        case .assemblyAI:
            return hours * (AssemblyLedger.pricePerHour
                            + (speakers ? AssemblyLedger.speakersExtraPerHour : 0)
                            + (keyterms ? AssemblyLedger.keytermsExtraPerHour : 0))
        case .groq:
            return 0
        }
    }

    /// Words = pieces of text with at least one letter (so "[01:02:03]" is not a word).
    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: \.isLetter) }.count
    }
}

/// Append-only list of job records in <Application Support>/<app folder>/stats.json (see `AppFolders`).
@MainActor
final class StatsStore: ObservableObject {
    static let shared = StatsStore()

    @Published private(set) var records: [JobStatRecord] = []
    private let url: URL?

    nonisolated static var defaultURL: URL {
        AppFolders.root().appendingPathComponent("stats.json")
    }

    init(url: URL? = StatsStore.defaultURL) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url) else { return }
        let decoder = Self.decoder
        // One unreadable record must not hide all the others.
        if let lossy = try? decoder.decode([Lossy].self, from: data) {
            records = lossy.compactMap(\.value)
        }
    }

    func append(_ record: JobStatRecord) {
        records.append(record)
        save()
    }

    func reset() {
        records = []
        save()
    }

    private func save() {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(records).write(to: url, options: .atomic)
        } catch {
            // Statistics are a nicety: never bother the user with a write error.
        }
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private struct Lossy: Decodable {
        let value: JobStatRecord?
        init(from decoder: Decoder) throws { value = try? JobStatRecord(from: decoder) }
    }
}

// MARK: - Numbers for the Statistics tab

enum StatsPeriod: String, CaseIterable, Identifiable {
    case month, all
    var id: String { rawValue }
    var title: String { self == .month ? loc("This month", "Этот месяц") : loc("All time", "Всё время") }
}

struct ProviderStats: Equatable {
    var provider: ProviderID
    var files = 0
    var audioSeconds = 0.0
    var costUSD = 0.0
    /// Median seconds of server processing per hour of audio; nil without data.
    var secondsPerAudioHour: Double?
}

struct StatsSummary: Equatable {
    var files = 0
    var audioSeconds = 0.0
    var costUSD = 0.0
    var words = 0
    var longestSeconds = 0.0
    var errors = 0
    var cancelled = 0
    var lastError: JobStatRecord?
    var providers: [ProviderStats] = []

    init(records: [JobStatRecord], period: StatsPeriod, now: Date = Date(), calendar: Calendar = .current) {
        let scoped = records.filter { period == .all || calendar.isDate($0.finishedAt, equalTo: now, toGranularity: .month) }
        var perProvider = Dictionary(uniqueKeysWithValues: ProviderID.allCases.map { ($0, ProviderStats(provider: $0)) })
        var speeds: [ProviderID: [Double]] = [:]
        for r in scoped {
            switch r.outcome {
            case .done:
                files += 1
                audioSeconds += r.audioSeconds ?? 0
                costUSD += r.estimatedCostUSD
                words += r.outputWords ?? 0
                longestSeconds = max(longestSeconds, r.audioSeconds ?? 0)
                perProvider[r.provider]?.files += 1
                perProvider[r.provider]?.audioSeconds += r.audioSeconds ?? 0
                perProvider[r.provider]?.costUSD += r.estimatedCostUSD
                if !r.waitedOnRateLimit, let a = r.audioSeconds, a >= 60, let p = r.processSeconds, p > 0 {
                    speeds[r.provider, default: []].append(p / (a / 3600))
                }
            case .failed:
                errors += 1
                if lastError.map({ r.finishedAt > $0.finishedAt }) ?? true { lastError = r }
            case .cancelled:
                cancelled += 1
            }
        }
        for (p, values) in speeds where !values.isEmpty {
            let s = values.sorted()
            perProvider[p]?.secondsPerAudioHour = s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        providers = ProviderID.allCases.compactMap { perProvider[$0] }
    }

    var mostUsed: ProviderID? {
        providers.filter { $0.files > 0 }.max { $0.files < $1.files }?.provider
    }
}

extension UsageText {
    /// "92,000" / "92 000"
    static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.locale = AppLanguage.current.locale
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// "25 s per hour" / "3 min per hour"
    static func speed(_ secondsPerHour: Double) -> String {
        if secondsPerHour < 120 {
            let s = max(1, Int(secondsPerHour.rounded()))
            return loc("\(s) s per hour", "час за \(s) с")
        }
        let m = Int((secondsPerHour / 60).rounded())
        return loc("\(m) min per hour", "час за \(m) мин")
    }

    /// "Dec 12 at 2:05 PM" / "12.12 в 14:05"
    static func dayAndTime(_ date: Date) -> String {
        let language = AppLanguage.current
        let f = DateFormatter()
        f.locale = language.locale
        f.dateFormat = language == .ru ? "dd.MM 'в' HH:mm" : "MMM d 'at' h:mm a"
        return f.string(from: date)
    }
}
