import Foundation
import Core

/// What AssemblyAI would charge (approximately). There is no balance API, so we count locally.
struct AssemblyLedger: Codable, Equatable {
    /// All audio transcribed through this app, seconds.
    var seconds: Double = 0
    /// The part of it that was transcribed with speaker labels, seconds.
    var speakerSeconds: Double = 0
    /// The part of it that was transcribed with "frequent words" (keyterms), seconds.
    var keytermSeconds: Double = 0

    // Prices for the assemblyai-stt-3-7 model, USD.
    static let pricePerHour = 0.21
    static let speakersExtraPerHour = 0.02
    static let keytermsExtraPerHour = 0.05
    static let startingCredit = 50.0

    init(seconds: Double = 0, speakerSeconds: Double = 0, keytermSeconds: Double = 0) {
        self.seconds = seconds
        self.speakerSeconds = speakerSeconds
        self.keytermSeconds = keytermSeconds
    }

    // Tolerant decoding: ledgers saved by older versions have no `keytermSeconds`.
    private enum CodingKeys: String, CodingKey { case seconds, speakerSeconds, keytermSeconds }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seconds = (try? c.decode(Double.self, forKey: .seconds)) ?? 0
        speakerSeconds = (try? c.decode(Double.self, forKey: .speakerSeconds)) ?? 0
        keytermSeconds = (try? c.decode(Double.self, forKey: .keytermSeconds)) ?? 0
    }

    var costUSD: Double {
        seconds / 3600 * Self.pricePerHour
            + speakerSeconds / 3600 * Self.speakersExtraPerHour
            + keytermSeconds / 3600 * Self.keytermsExtraPerHour
    }
}

/// What Deepgram would charge (approximately), counted locally for keys that cannot read the balance.
struct DeepgramLedger: Codable, Equatable {
    /// All audio transcribed through this app, seconds.
    var seconds: Double = 0
    /// The part of it that was transcribed with "frequent words" (keyterms), seconds.
    var keytermSeconds: Double = 0

    static let pricePerHour = 0.26
    static let keytermsExtraPerHour = 0.078
    static let startingCredit = 200.0

    init(seconds: Double = 0, keytermSeconds: Double = 0) {
        self.seconds = seconds
        self.keytermSeconds = keytermSeconds
    }

    // Tolerant decoding: ledgers saved by older versions have no `keytermSeconds`.
    private enum CodingKeys: String, CodingKey { case seconds, keytermSeconds }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seconds = (try? c.decode(Double.self, forKey: .seconds)) ?? 0
        keytermSeconds = (try? c.decode(Double.self, forKey: .keytermSeconds)) ?? 0
    }

    var costUSD: Double {
        seconds / 3600 * Self.pricePerHour + keytermSeconds / 3600 * Self.keytermsExtraPerHour
    }
}

/// Limits reported by Groq, the Deepgram balance and the local ledgers; all persisted in UserDefaults.
@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()

    private static let groqKey = "groqUsageSnapshot"
    private static let ledgerKey = "assemblyLedger"
    private static let deepgramLedgerKey = "deepgramLedger"
    private static let deepgramBalanceKey = "deepgramBalance"

    @Published private(set) var groq: RateLimitSnapshot?
    @Published private(set) var assembly = AssemblyLedger()
    @Published private(set) var deepgram = DeepgramLedger()
    /// Exact balance, only when the key may read it. nil = use the local ledger.
    @Published private(set) var deepgramBalance: AccountBalance?
    @Published private(set) var isChecking = false
    @Published private(set) var isCheckingDeepgram = false
    @Published var checkError: String?
    @Published private(set) var deepgramError: String?

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: Self.groqKey) { groq = try? JSONDecoder().decode(RateLimitSnapshot.self, from: data) }
        if let data = d.data(forKey: Self.ledgerKey), let l = try? JSONDecoder().decode(AssemblyLedger.self, from: data) { assembly = l }
        if let data = d.data(forKey: Self.deepgramLedgerKey), let l = try? JSONDecoder().decode(DeepgramLedger.self, from: data) { deepgram = l }
        if let data = d.data(forKey: Self.deepgramBalanceKey) { deepgramBalance = try? JSONDecoder().decode(AccountBalance.self, from: data) }
    }

    func update(_ snapshot: RateLimitSnapshot) {
        guard snapshot.provider == .groq else { return }
        groq = snapshot
        if let data = try? JSONEncoder().encode(snapshot) { UserDefaults.standard.set(data, forKey: Self.groqKey) }
    }

    func addAssemblyJob(audioSeconds: Double, speakers: Bool, keyterms: Bool) {
        guard audioSeconds > 0 else { return }
        assembly.seconds += audioSeconds
        if speakers { assembly.speakerSeconds += audioSeconds }
        if keyterms { assembly.keytermSeconds += audioSeconds }
        if let data = try? JSONEncoder().encode(assembly) { UserDefaults.standard.set(data, forKey: Self.ledgerKey) }
    }

    func addDeepgramJob(audioSeconds: Double, keyterms: Bool) {
        guard audioSeconds > 0 else { return }
        deepgram.seconds += audioSeconds
        if keyterms { deepgram.keytermSeconds += audioSeconds }
        if let data = try? JSONEncoder().encode(deepgram) { UserDefaults.standard.set(data, forKey: Self.deepgramLedgerKey) }
    }

    private func storeDeepgramBalance(_ balance: AccountBalance?) {
        deepgramBalance = balance
        let d = UserDefaults.standard
        if let balance, let data = try? JSONEncoder().encode(balance) {
            d.set(data, forKey: Self.deepgramBalanceKey)
        } else {
            d.removeObject(forKey: Self.deepgramBalanceKey)
        }
    }

    /// Asks Deepgram for the exact balance. Most keys may not read it: then the answer is nil
    /// and the screens fall back to the local ledger. Quiet when there is no key.
    func refreshDeepgram(deps: AppDependencies) async {
        guard !isCheckingDeepgram, let provider = deps.providers[.deepgram] else { return }
        guard KeychainStore.exists(.deepgram) else {
            storeDeepgramBalance(nil)
            deepgramError = nil
            return
        }
        isCheckingDeepgram = true
        defer { isCheckingDeepgram = false }
        let read = await Task.detached { KeychainStore.read(.deepgram) }.value
        guard case .found(let key) = read else {
            if read != .notFound { deepgramError = KeychainAccessError(result: read).errorDescription }
            return
        }
        do {
            storeDeepgramBalance(try await provider.checkBalance(apiKey: key))
            deepgramError = nil
        } catch is CancellationError {
            // Settings closed: nothing to report.
        } catch {
            deepgramError = loc("Could not update the balance. Check your internet connection.", "Не удалось обновить баланс. Проверьте интернет.")
        }
    }

    /// The "Refresh" button: asks the service for fresh numbers.
    func refreshGroq(deps: AppDependencies) async {
        guard !isChecking else { return }
        checkError = nil
        guard let provider = deps.providers[.groq] else { return }
        isChecking = true
        defer { isChecking = false }
        let read = await Task.detached { KeychainStore.read(.groq) }.value
        let key: String
        switch read {
        case .found(let k): key = k
        case .notFound:
            checkError = loc("Save your Groq key first.", "Сначала сохраните ключ Groq.")
            return
        default:
            checkError = KeychainAccessError(result: read).errorDescription
            return
        }
        do {
            if let snapshot = try await provider.checkUsage(apiKey: key) {
                update(snapshot)
            } else {
                checkError = loc("The service did not report its limits.", "Сервис не сообщил свои лимиты.")
            }
        } catch let e as TranscriberError {
            checkError = e.errorDescription
        } catch {
            checkError = loc("Could not get the limits. Try again later.", "Не удалось узнать лимиты. Попробуйте позже.")
        }
    }

}

// MARK: - Text

enum UsageText {
    static func minutes(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        return loc("\(m) min", "\(m) мин")
    }

    /// "41 min", "1 h 19 min", "2 h"
    static func hoursMinutes(_ seconds: Double) -> String {
        let total = max(0, Int((seconds / 60).rounded()))
        let h = total / 60, m = total % 60
        if h == 0 { return loc("\(m) min", "\(m) мин") }
        return m == 0 ? loc("\(h) h", "\(h) ч") : loc("\(h) h \(m) min", "\(h) ч \(m) мин")
    }

    static func usd(_ value: Double) -> String {
        let f = NumberFormatter()
        f.locale = AppLanguage.current.locale
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return "$" + (f.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value))
    }

    static func usdWhole(_ value: Double) -> String { "$\(Int(value))" }

    /// Groq hourly audio window as numbers: used / limit seconds, and whether it has already reset.
    struct GroqHour {
        var used: Double
        var limit: Double
        var restored: Bool
        var minutesToReset: Int?
    }

    static func groqHour(_ s: RateLimitSnapshot, now: Date = Date()) -> GroqHour? {
        guard let limit = s.audioSecondsLimit, let remaining = s.audioSecondsRemaining else { return nil }
        let restored = s.audioSecondsResetAt.map { $0 <= now } ?? false
        let used = restored ? 0 : Double(max(0, limit - remaining))
        let toReset = s.audioSecondsResetAt.map { max(1, Int(ceil($0.timeIntervalSince(now) / 60))) }
        return GroqHour(used: used, limit: Double(limit), restored: restored, minutesToReset: restored ? nil : toReset)
    }

    /// One line for the main window, or nil if there is nothing worth saying.
    static func hint(for provider: ProviderID, groq: RateLimitSnapshot?, ledger: AssemblyLedger,
                     deepgram: DeepgramLedger = DeepgramLedger(), balance: AccountBalance? = nil,
                     now: Date = Date()) -> String? {
        switch provider {
        case .deepgram:
            if let balance { return loc("Deepgram: \(usd(balance.amount)) left", "Deepgram: остаток \(usd(balance.amount))") }
            guard deepgram.seconds > 0 else { return nil }
            let left = max(0, DeepgramLedger.startingCredit - deepgram.costUSD)
            return loc("Deepgram: ≈ \(usd(left)) of \(usdWhole(DeepgramLedger.startingCredit))", "Deepgram: ≈ \(usd(left)) из \(usdWhole(DeepgramLedger.startingCredit))")
        case .groq:
            guard let s = groq, let h = groqHour(s, now: now) else { return nil }
            if h.restored { return loc("Groq: hourly limit restored", "Groq: лимит часа восстановлен") }
            return loc("Groq: \(hoursMinutes(h.limit - h.used)) left this hour", "Groq: осталось \(hoursMinutes(h.limit - h.used)) в этом часе")
        case .assemblyAI:
            guard ledger.seconds > 0 else { return nil }
            let left = max(0, AssemblyLedger.startingCredit - ledger.costUSD)
            return loc("AssemblyAI: ≈ \(usd(left)) of \(usdWhole(AssemblyLedger.startingCredit))", "AssemblyAI: ≈ \(usd(left)) из \(usdWhole(AssemblyLedger.startingCredit))")
        }
    }
}
