import Foundation
import Core

/// Stages of one job, in order. Groq has no separate upload stage.
enum Stage: String, Codable, CaseIterable {
    case prepare, upload, process

    var order: Int { switch self { case .prepare: return 0; case .upload: return 1; case .process: return 2 } }
}

/// Expected seconds of work per minute of audio, for each stage.
struct StageRates: Equatable {
    var prepare: Double
    var upload: Double
    var process: Double

    func rate(_ stage: Stage) -> Double {
        switch stage {
        case .prepare: return prepare
        case .upload: return upload
        case .process: return process
        }
    }
}

/// What one successful job actually took (stage times exclude waiting for rate limits).
struct HistoryRecord: Codable, Equatable {
    var provider: ProviderID
    var audioSeconds: Double
    var prepareSec: Double
    var uploadSec: Double
    var processSec: Double
    var date: Date

    func seconds(_ stage: Stage) -> Double {
        switch stage {
        case .prepare: return prepareSec
        case .upload: return uploadSec
        case .process: return processSec
        }
    }
}

/// Pure functions behind the overall progress bar and the "time left" text.
enum ProgressEstimator {
    /// The bar never shows more than this until the job is really done.
    static let cap = 0.97
    /// Time-based progress inside a stage stops here, so the bar does not claim the stage is finished.
    static let stageTimeCap = 0.97
    static let keepPerProvider = 20
    static let medianOver = 10
    static let minAudioSeconds = 60.0

    static func stages(for provider: ProviderID) -> [Stage] {
        switch provider {
        case .deepgram, .assemblyAI: return [.prepare, .upload, .process]
        case .groq: return [.prepare, .process]
        }
    }

    /// Initial estimates (seconds per audio minute), used until there is history; measured on an M1.
    static func defaultRates(for provider: ProviderID) -> StageRates {
        switch provider {
        case .deepgram: return StageRates(prepare: 0.2, upload: 0.3, process: 0.3)
        case .assemblyAI: return StageRates(prepare: 0.2, upload: 0.45, process: 1.5)
        case .groq: return StageRates(prepare: 0.2, upload: 0, process: 0.5)
        }
    }

    // MARK: History

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        let mid = s.count / 2
        return s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2
    }

    /// Per stage: median of stageSec / audioMinutes over the last 10 usable records of this provider
    /// (records of audio shorter than a minute are ignored); the default if there are none.
    static func rates(for provider: ProviderID, history: [HistoryRecord]) -> StageRates {
        let usable = history
            .filter { $0.provider == provider && $0.audioSeconds >= minAudioSeconds }
            .sorted { $0.date < $1.date }
            .suffix(medianOver)
        var result = defaultRates(for: provider)
        guard !usable.isEmpty else { return result }
        func perMinute(_ stage: Stage) -> Double? {
            median(usable.map { $0.seconds(stage) / ($0.audioSeconds / 60) })
        }
        if let v = perMinute(.prepare) { result.prepare = v }
        if stages(for: provider).contains(.upload), let v = perMinute(.upload) { result.upload = v }
        if let v = perMinute(.process) { result.process = v }
        return result
    }

    /// Adds a record and keeps only the newest 20 per provider.
    static func appending(_ record: HistoryRecord, to history: [HistoryRecord]) -> [HistoryRecord] {
        var all = history + [record]
        for p in ProviderID.allCases {
            let mine = all.filter { $0.provider == p }.sorted { $0.date < $1.date }
            if mine.count > keepPerProvider {
                let drop = mine.prefix(mine.count - keepPerProvider)
                all.removeAll { r in drop.contains(r) }
            }
        }
        return all
    }

    // MARK: Estimate

    struct Input {
        var provider: ProviderID
        var rates: StageRates
        /// nil until we know the length of the recording.
        var audioSeconds: Double?
        var stage: Stage
        /// Real progress of the current stage if the service reports it, 0...1.
        var real: Double?
        /// Seconds spent in the current stage, not counting rate-limit waits.
        var stageElapsed: TimeInterval
    }

    struct Output: Equatable {
        /// Overall, 0...cap.
        var fraction: Double
        var remaining: TimeInterval?
        var almostDone: Bool
    }

    static func estimate(_ i: Input) -> Output {
        let stages = stages(for: i.provider)
        let idx = stages.firstIndex(of: i.stage) ?? 0
        let weights = stages.map { i.rates.rate($0) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return Output(fraction: 0, remaining: nil, almostDone: false) }

        let audioMin = i.audioSeconds.map { $0 / 60 }
        let expectedCurrent = audioMin.map { $0 * weights[idx] }

        var timeBased = 0.0
        if let e = expectedCurrent, e > 0 { timeBased = min(i.stageElapsed / e, stageTimeCap) }
        let real = i.real.map { min(max($0, 0), 1) }
        let f = max(real ?? 0, timeBased)

        let done = weights.prefix(idx).reduce(0, +)
        let raw = (done + f * weights[idx]) / total
        let fraction = min(max(raw, 0), cap)

        var remaining: TimeInterval?
        if let audioMin, let e = expectedCurrent {
            let later = weights.suffix(from: idx + 1).reduce(0, +) * audioMin
            var current = max(0, (1 - f) * e)
            // With real progress, the actual speed so far beats the expected one.
            if let real, real >= 0.05, i.stageElapsed > 2 {
                current = i.stageElapsed * (1 - real) / real
            }
            remaining = current + later
        }
        return Output(fraction: fraction, remaining: remaining, almostDone: fraction >= cap - 1e-9)
    }

    /// "≈ 2 min left", "≈ 40 s left", "less than a minute"
    static func remainingText(_ seconds: TimeInterval) -> String {
        let fiveSeconds = Int((seconds / 5).rounded()) * 5
        if seconds >= 57.5 {
            let m = max(1, Int((seconds / 60).rounded()))
            return loc("≈ \(m) min left", "≈ \(m) мин осталось")
        }
        if fiveSeconds >= 10 { return loc("≈ \(fiveSeconds) s left", "≈ \(fiveSeconds) с осталось") }
        return loc("less than a minute", "меньше минуты")
    }
}

/// Everything the UI needs to know about the progress of one running job.
struct JobProgress: Equatable {
    var rates: StageRates
    var audioSeconds: Double?
    var stage: Stage = .prepare
    var stageStart: Date
    var real: Double?
    var paused: TimeInterval = 0
    var pauseStart: Date?
    var stageSecs: [Stage: Double] = [:]
    var hadRateLimit = false
    /// Overall fraction shown in the bar. Never decreases.
    var shown = 0.0
    var remaining: TimeInterval?
    var almostDone = false
    /// Bumped every second so views refresh (countdowns).
    var tick = 0

    init(rates: StageRates, now: Date = Date()) {
        self.rates = rates
        self.stageStart = now
    }

    func stageElapsed(now: Date) -> TimeInterval {
        let current = pauseStart.map { now.timeIntervalSince($0) } ?? 0
        return max(0, now.timeIntervalSince(stageStart) - paused - current)
    }

    /// Feed every status change of the job here.
    mutating func apply(_ status: JobStatus, provider: ProviderID, now: Date = Date()) {
        if case .waitingRateLimit = status {
            hadRateLimit = true
            if pauseStart == nil { pauseStart = now }
            return
        }
        if let p = pauseStart { paused += now.timeIntervalSince(p); pauseStart = nil }

        let new: Stage, newReal: Double?
        switch status {
        case .preparing(let p): new = .prepare; newReal = p
        case .uploading(let p): new = .upload; newReal = p
        case .processing(let p): new = .process; newReal = provider == .groq ? p : nil
        default: return
        }
        if new != stage {
            guard new.order > stage.order else { return }
            stageSecs[stage] = stageElapsed(now: now)
            stage = new
            stageStart = now
            paused = 0
        }
        real = newReal
        recompute(provider: provider, now: now)
    }

    mutating func recompute(provider: ProviderID, now: Date = Date()) {
        tick += 1
        guard pauseStart == nil else { return }          // frozen while waiting for a rate limit
        let out = ProgressEstimator.estimate(.init(
            provider: provider, rates: rates, audioSeconds: audioSeconds,
            stage: stage, real: real, stageElapsed: stageElapsed(now: now)))
        shown = max(shown, out.fraction)
        remaining = out.remaining
        almostDone = shown >= ProgressEstimator.cap - 1e-9
    }

    mutating func finalize(now: Date = Date()) {
        stageSecs[stage] = stageElapsed(now: now)
    }

    func record(provider: ProviderID, now: Date = Date()) -> HistoryRecord? {
        guard !hadRateLimit, let a = audioSeconds, a >= ProgressEstimator.minAudioSeconds else { return nil }
        return HistoryRecord(provider: provider, audioSeconds: a,
                             prepareSec: stageSecs[.prepare] ?? 0,
                             uploadSec: stageSecs[.upload] ?? 0,
                             processSec: stageSecs[.process] ?? 0,
                             date: now)
    }
}

/// Stores the history in UserDefaults as JSON.
enum ProgressHistory {
    static let key = "progressHistory"

    static func load() -> [HistoryRecord] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([HistoryRecord].self, from: data)) ?? []
    }

    static func add(_ record: HistoryRecord) {
        let updated = ProgressEstimator.appending(record, to: load())
        if let data = try? JSONEncoder().encode(updated) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
