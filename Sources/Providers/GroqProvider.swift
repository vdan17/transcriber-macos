import Foundation
import Core

/// Transcription via Groq (Whisper): the recording is cut into chunks of at most 10 minutes, up to 3 sent in parallel.
///
/// Docs: https://console.groq.com/docs/speech-to-text (endpoint, form fields),
/// https://console.groq.com/docs/rate-limits (429, retry-after / x-ratelimit-* headers).
public struct GroqProvider: TranscriptionProvider {

    // MARK: Tunable constants

    public static let transcriptionsURL = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    /// Maximum chunk length, seconds. 10 minutes is about 2.4 MB at 32 kbit/s, far below the 25 MB upload limit.
    public static let maxChunkDuration: TimeInterval = 600
    /// How many chunks are sent at the same time.
    public static let maxConcurrentChunks = 3
    /// A longer wait than this means the daily audio quota is exhausted, so waiting is pointless.
    public static let maxAutoWait: TimeInterval = 20 * 60
    /// Wait used when the server does not say how long.
    public static let defaultRateLimitWait: TimeInterval = 60
    /// Total time per job a rate-limit wait may take (while at least one chunk is blocked) before giving up.
    static let maxTotalRateLimitWait: TimeInterval = 30 * 60
    /// Sleep in slices no longer than this, then retry: a 429 costs nothing and the limit may free up earlier.
    static let rateLimitSleepSlice: TimeInterval = 45

    /// Whisper prompt (the `prompt` field) that nudges it to produce punctuation and capital letters.
    /// The prompt must be in the recording's language.
    /// Whisper only uses the last ~224 tokens of a prompt; ours is shorter.
    /// KNOWN RISK: over silence Whisper sometimes emits the prompt itself as text;
    /// WhisperCleanup.hallucinationRules filters such segments out.
    public static let punctuationPrompt = "Здравствуйте. Итак, давайте начнём: сегодня обсудим, как прошла неделя."
    /// Maximum prompt length in characters (including terms); Whisper reads only ~224 tokens anyway.
    public static let maxPromptLength = 600

    /// Prompt with terms: `punctuationPrompt + " " + terms joined by ", " + "."`. Terms that do not fit
    /// in `maxPromptLength` characters are dropped. Without terms it is just `punctuationPrompt`.
    public static func prompt(keyterms: [String]) -> String {
        guard let sentence = keytermsSentence(keyterms) else { return punctuationPrompt }
        return punctuationPrompt + " " + sentence
    }

    /// The terms sentence for the prompt ("Acme, ChatGPT.") or nil if there are no terms.
    /// The hallucination filter looks for it too: over silence Whisper sometimes emits the prompt as text.
    static func keytermsSentence(_ keyterms: [String]) -> String? {
        let budget = maxPromptLength - punctuationPrompt.count - 1   // the space between prompt and sentence
        var kept: [String] = []
        var length = 1   // trailing period
        for term in cleanedKeyterms(keyterms, limit: .max) {
            let added = term.count + (kept.isEmpty ? 0 : 2)
            if length + added > budget { break }
            kept.append(term)
            length += added
        }
        return kept.isEmpty ? nil : kept.joined(separator: ", ") + "."
    }

    /// Switch for the prompt. Only sent for Russian.
    nonisolated(unsafe) public static var usePunctuationPrompt = true

    /// Whether to repair "holes" (empty-text segments Groq sometimes returns where there is speech).
    nonisolated(unsafe) public static var repairEmptySegments = true
    /// At most this many re-submissions per job.
    public static let maxRepairClips = 40

    public var id: ProviderID { .groq }

    let session: URLSession
    let endpoint: URL
    let timing: Timing
    /// Where to write raw responses (TRANSCRIBER_DEBUG_DIR), or nil.
    let debugDir: URL?

    public init(session: URLSession = .shared) {
        self.init(session: session, endpoint: Self.transcriptionsURL, timing: .standard,
                  debugDir: DebugDump.directoryFromEnvironment)
    }

    init(session: URLSession, endpoint: URL, timing: Timing, debugDir: URL? = nil) {
        self.session = session
        self.endpoint = endpoint
        self.timing = timing
        self.debugDir = debugDir
    }

    struct Timing: Sendable {
        var retryBaseDelay: TimeInterval = 1
        /// Margin added to a rate-limit wait, seconds.
        var rateLimitMargin: TimeInterval = 1
        var maxConcurrency = GroqProvider.maxConcurrentChunks
        var rateLimitSlice = GroqProvider.rateLimitSleepSlice
        var maxTotalRateLimitWait = GroqProvider.maxTotalRateLimitWait
        var sleep: Sleeper = defaultSleeper
        var now: @Sendable () -> Date = { Date() }

        static let standard = Timing()
        var retry: RetryPolicy { RetryPolicy(maxRetries: 3, baseDelay: retryBaseDelay, sleep: sleep) }
    }

    // MARK: TranscriptionProvider

    public func transcribe(audio: PreparedAudio,
                           options: TranscriptionOptions,
                           apiKey: String,
                           workDir: URL,
                           preparer: AudioPreparing,
                           progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> Transcript {
        do {
            let chunks = try await preparer.split(audio, maxChunkDuration: Self.maxChunkDuration, workDir: workDir)
            guard !chunks.isEmpty else { return Transcript(paragraphs: [], language: options.language.isoCode) }

            // +1 reserves a step for the repair phase so the progress bar does not reach 100% early.
            let tracker = ChunkProgress(total: chunks.count + (Self.repairEmptySegments ? 1 : 0), report: progress, now: timing.now)
            tracker.reportProcessing()

            // Results keyed by chunk index to reassemble in order.
            var perChunk = [Int: [WhisperSegment]]()
            try await withThrowingTaskGroup(of: (Int, [WhisperSegment]).self) { group in
                var next = 0
                func launchNext() {
                    guard next < chunks.count else { return }
                    let index = next, chunk = chunks[next]
                    next += 1
                    group.addTask {
                        let segments = try await self.transcribeChunk(chunk, debugName: String(format: "chunk_%03d.json", index), options: options, apiKey: apiKey,
                                                                      tracker: tracker, progress: progress)
                        return (index, segments)
                    }
                }
                for _ in 0..<min(max(1, timing.maxConcurrency), chunks.count) { launchNext() }
                while let (index, segments) = try await group.next() {
                    perChunk[index] = segments
                    tracker.chunkFinished()
                    launchNext()
                }
            }

            var all = chunks.indices.flatMap { perChunk[$0] ?? [] }
            if Self.repairEmptySegments {
                all = try await repairHoles(in: all, audio: audio, options: options, apiKey: apiKey, workDir: workDir,
                                            preparer: preparer, tracker: tracker, progress: progress)
            }
            // Clean across the whole recording at once so repeats at chunk boundaries are collapsed too.
            return Transcript(paragraphs: WhisperCleanup.paragraphs(from: all, debugDir: debugDir, echoedPhrases: Self.echoPhrases(for: options)), language: options.language.isoCode)
        } catch {
            throw mapToTranscriberError(error, provider: .groq)
        }
    }

    /// Phrases Whisper may emit over silence as an "echo" of our prompt (only when the prompt was sent).
    /// A single-term phrase is not included: a term such as a brand name appears in real speech just as in an echo,
    /// so filtering it would erase genuine text. An echo of the full prompt is caught by the main rule.
    static func echoPhrases(for options: TranscriptionOptions) -> [String] {
        guard usePunctuationPrompt, options.language == .russian,
              let sentence = keytermsSentence(options.keyterms), sentence.contains(", ") else { return [] }
        return [sentence]
    }

    // MARK: Hole repair

    private enum RepairOutcome {
        case segments([WhisperSegment])
        case failed(String)
    }

    /// Finds holes, re-submits the cut-out clips and substitutes the results.
    /// Repair is optional: if a clip cannot be cut or the service returns an error, the hole is skipped.
    private func repairHoles(in segments: [WhisperSegment], audio: PreparedAudio, options: TranscriptionOptions,
                             apiKey: String, workDir: URL, preparer: AudioPreparing, tracker: ChunkProgress,
                             progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> [WhisperSegment] {
        let holes = RepairPlanner.limit(RepairPlanner.findHoles(in: segments), to: Self.maxRepairClips)
        tracker.adjustTotal(by: holes.count - 1)   // replace the reserved repair step with the actual clip count
        guard !holes.isEmpty else {
            tracker.reportProcessing()
            return segments
        }

        var outcomes = [Int: RepairOutcome]()
        try await withThrowingTaskGroup(of: (Int, RepairOutcome).self) { group in
            var next = 0
            func launchNext() {
                guard next < holes.count else { return }
                let index = next, hole = holes[next]
                next += 1
                group.addTask {
                    do {
                        let range = RepairPlanner.clipRange(for: hole, audioDuration: audio.duration)
                        let clip = try await preparer.extract(audio, start: range.start, end: range.end, workDir: workDir)
                        let raw = try await self.transcribeChunk(clip, debugName: String(format: "repair_%03d.json", index),
                                                                 options: options, apiKey: apiKey,
                                                                 tracker: tracker, progress: progress)
                        return (index, .segments(raw))
                    } catch {
                        let mapped = mapToTranscriberError(error, provider: .groq)
                        if mapped == .cancelled || Task.isCancelled { throw TranscriberError.cancelled }
                        return (index, .failed(mapped.errorDescription ?? "\(mapped)"))
                    }
                }
            }
            for _ in 0..<min(max(1, timing.maxConcurrency), holes.count) { launchNext() }
            while let (index, outcome) = try await group.next() {
                outcomes[index] = outcome
                tracker.chunkFinished()
                launchNext()
            }
        }

        var replacements: [[WhisperSegment]] = []
        var report = ["holes found: \(holes.count) (cap \(Self.maxRepairClips))", ""]
        for (i, hole) in holes.enumerated() {
            var recovered: [WhisperSegment] = []
            var note = ""
            switch outcomes[i] {
            case .segments(let raw)?:
                recovered = RepairPlanner.accept(raw, for: hole)
                let chars = recovered.reduce(0) { $0 + $1.text.trimmingCharacters(in: .whitespacesAndNewlines).count }
                note = "recovered \(chars) chars in \(recovered.count) segments"
            case .failed(let reason)?:
                note = "repair failed: \(reason)"
            case nil:
                note = "not attempted"
            }
            replacements.append(recovered)
            report.append(String(format: "hole %.2f-%.2f (%.1f s, %d segments) -> ", hole.start, hole.end, hole.duration,
                                 hole.segmentIndices.count) + note)
        }
        if let debugDir { DebugDump.write(Data((report.joined(separator: "\n") + "\n").utf8), name: "repairs.txt", in: debugDir) }
        return RepairPlanner.apply(holes: holes, replacements: replacements, to: segments)
    }

    // MARK: Single chunk

    private func transcribeChunk(_ chunk: AudioChunk, debugName: String, options: TranscriptionOptions, apiKey: String,
                                 tracker: ChunkProgress,
                                 progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> [WhisperSegment] {
        let fileData: Data
        do {
            fileData = try Data(contentsOf: chunk.url, options: .mappedIfSafe)
        } catch {
            throw TranscriberError.audioProcessingFailed(loc("could not read a piece of the recording", "не удалось прочитать кусок записи"))
        }
        let (request, body) = makeRequest(fileData: fileData, options: options, apiKey: apiKey)

        var isWaiting = false
        defer { if isWaiting { tracker.endWaiting() } }
        while true {
            try Task.checkCancellation()
            do {
                let data = try await performWithRetries(policy: timing.retry) {
                    let (data, response) = try await self.session.upload(for: request, from: body)
                    guard let http = response as? HTTPURLResponse else {
                        throw TransientFailure(underlying: .network(loc("empty response", "пустой ответ")))
                    }
                    // Rate-limit headers arrive with every response, including 429.
                    if let snapshot = Self.rateLimitSnapshot(from: http, now: self.timing.now()) {
                        progress(.usage(snapshot))
                    }
                    return try Self.checkStatus(http, data: data)
                }
                if let debugDir { DebugDump.write(data, name: debugName, in: debugDir) }
                return try Self.parseSegments(data, chunk: chunk)
            } catch let limited as RateLimited {
                // The server itself asked for more than 20 minutes: that is the daily quota, so waiting is pointless.
                if limited.explicit && limited.wait > Self.maxAutoWait {
                    throw TranscriberError.quotaExceeded(.groq, Self.dailyLimitMessage(wait: limited.wait))
                }
                let now = timing.now()
                if tracker.totalWaited(now: now) >= timing.maxTotalRateLimitWait {
                    throw TranscriberError.quotaExceeded(.groq, Self.waitBudgetMessage)
                }
                let estimate = limited.wait + timing.rateLimitMargin
                if !isWaiting { tracker.beginWaiting(); isWaiting = true }
                tracker.setWaitingUntil(now.addingTimeInterval(estimate))   // the real estimate, not the length of one sleep slice
                // Sleep one slice, then retry.
                try await timing.sleep(max(1, min(estimate, timing.rateLimitSlice)))
            }
        }
    }

    /// Builds the multipart request: headers and body separately (the body goes out via upload).
    func makeRequest(fileData: Data, options: TranscriptionOptions, apiKey: String) -> (URLRequest, Data) {
        var form = MultipartForm()
        // m4a is among Groq's supported formats (flac, mp3, mp4, mpeg, mpga, m4a, ogg, wav, webm).
        form.addFile("file", filename: "chunk.m4a", mimeType: "audio/mp4", data: fileData)
        form.addField("model", options.groqModel.rawValue)
        if let language = options.language.isoCode { form.addField("language", language) }
        form.addField("response_format", "verbose_json")
        form.addField("temperature", "0")
        form.addField("timestamp_granularities[]", "segment")
        if Self.usePunctuationPrompt, options.language == .russian {
            form.addField("prompt", Self.prompt(keyterms: options.keyterms))
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        return (request, form.finalized())
    }

    // MARK: Rate limits

    /// Parses Groq's rate-limit headers (audio window per hour, request window per day).
    /// Returns nil if none of the headers is present.
    static func rateLimitSnapshot(from http: HTTPURLResponse, now: Date) -> RateLimitSnapshot? {
        func int(_ name: String) -> Int? {
            guard let v = http.value(forHTTPHeaderField: name) else { return nil }
            return Int(v) ?? Double(v).map { Int($0) }
        }
        func resetDate(_ name: String) -> Date? {
            http.value(forHTTPHeaderField: name).flatMap(parseDuration).map { now.addingTimeInterval($0) }
        }
        let snapshot = RateLimitSnapshot(
            provider: .groq,
            audioSecondsLimit: int("x-ratelimit-limit-audio-seconds"),
            audioSecondsRemaining: int("x-ratelimit-remaining-audio-seconds"),
            audioSecondsResetAt: resetDate("x-ratelimit-reset-audio-seconds"),
            requestsLimit: int("x-ratelimit-limit-requests"),
            requestsRemaining: int("x-ratelimit-remaining-requests"),
            requestsResetAt: resetDate("x-ratelimit-reset-requests"),
            capturedAt: now)
        let empty = snapshot.audioSecondsLimit == nil && snapshot.audioSecondsRemaining == nil
            && snapshot.audioSecondsResetAt == nil && snapshot.requestsLimit == nil
            && snapshot.requestsRemaining == nil && snapshot.requestsResetAt == nil
        return empty ? nil : snapshot
    }

    /// Reads current limits: sends 1 second of silence to whisper-large-v3 (limits are per model) and reads the headers.
    /// Groq has no free request that returns them (GET /models does not carry rate-limit headers).
    /// COSTS about 10 billed audio seconds out of 7200 per hour (Groq bills a minimum of 10 s per request).
    public func checkUsage(apiKey: String) async throws -> RateLimitSnapshot? {
        do {
            var form = MultipartForm()
            form.addFile("file", filename: "silence.wav", mimeType: "audio/wav", data: Self.silentWAV())
            form.addField("model", Self.usageCheckModel)
            form.addField("response_format", "json")
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 60
            let body = form.finalized()

            return try await performWithRetries(policy: timing.retry) {
                let (data, response) = try await self.session.upload(for: request, from: body)
                guard let http = response as? HTTPURLResponse else {
                    throw TransientFailure(underlying: .network(loc("empty response", "пустой ответ")))
                }
                let snapshot = Self.rateLimitSnapshot(from: http, now: self.timing.now())
                if http.statusCode == 429, let snapshot { return snapshot }   // an exhausted limit is still a valid answer
                _ = try Self.checkStatus(http, data: data)
                return snapshot
            }
        } catch let limited as RateLimited {
            throw TranscriberError.server(.groq, loc("the service asks to wait \(Int(limited.wait)) s", "сервис просит подождать \(Int(limited.wait)) с"))
        } catch {
            throw mapToTranscriberError(error, provider: .groq)
        }
    }

    /// Model used for the limits check.
    /// Limits are per model, so check the model jobs use by default (large-v3), not turbo.
    public static let usageCheckModel = "whisper-large-v3"

    /// 1 second of silence: WAV, 16 kHz, mono, 16-bit (44-byte header + 32000 bytes of data), built in memory.
    static func silentWAV(seconds: Int = 1, sampleRate: Int = 16_000) -> Data {
        let dataSize = seconds * sampleRate * 2
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(Data("RIFF".utf8)); u32(36 + dataSize); d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(dataSize)
        d.append(Data(count: dataSize))
        return d
    }

    // MARK: Response

    /// 429: how long to wait before retrying.
    /// `explicit` means the wait came from the retry-after header (rather than being inferred from other headers).
    struct RateLimited: Error { let wait: TimeInterval; var explicit = false }

    static func checkStatus(_ http: HTTPURLResponse, data: Data) throws -> Data {
        let code = http.statusCode
        if (200..<300).contains(code) { return data }
        let message = extractErrorMessage(from: data)
        switch code {
        case 401:
            throw TranscriberError.invalidAPIKey(.groq)
        case 413:
            throw TranscriberError.server(.groq, loc("the file is too large", "файл слишком большой"))
        case 429:
            let explicit = http.value(forHTTPHeaderField: "retry-after").flatMap(parseDuration) != nil
            throw RateLimited(wait: rateLimitWait(http, body: data), explicit: explicit)
        case 500...599:
            throw TransientFailure(underlying: .server(.groq, message ?? loc("temporary server error (\(code))", "временная ошибка сервера (\(code))")))
        default:
            throw TranscriberError.server(.groq, message ?? loc("error \(code)", "ошибка \(code)"))
        }
    }

    /// Wait after a 429: retry-after, else the reset of the exhausted window (requests if none remain,
    /// otherwise audio-seconds), else the nearest x-ratelimit-reset-*, else "try again in ..." in the message, else 60 s.
    static func rateLimitWait(_ http: HTTPURLResponse, body: Data) -> TimeInterval {
        if let v = http.value(forHTTPHeaderField: "retry-after"), let s = parseDuration(v) { return max(0, s) }
        // Wait for the window that is actually exhausted. The smallest reset is wrong when the
        // audio-seconds window is the binding one: the request window resets in seconds, so the
        // countdown would keep jumping back. (Slices of up to 45 s still retry early if anything frees up.)
        func reset(_ name: String) -> TimeInterval? {
            http.value(forHTTPHeaderField: "x-ratelimit-reset-\(name)").flatMap(parseDuration)
        }
        func remaining(_ name: String) -> Int? {
            http.value(forHTTPHeaderField: "x-ratelimit-remaining-\(name)").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        if remaining("requests") == 0, let r = reset("requests") { return max(0, r) }
        if remaining("audio-seconds") != nil, let r = reset("audio-seconds") { return max(0, r) }
        let resets = ["audio-seconds", "requests", "tokens"].compactMap(reset)
        if let m = resets.min() { return max(0, m) }
        if let message = extractErrorMessage(from: body),
           let range = message.range(of: #"try again in ([0-9hms\.]+)"#, options: .regularExpression) {
            let value = message[range].replacingOccurrences(of: "try again in ", with: "")
            if let s = parseDuration(value) { return max(0, s) }
        }
        return defaultRateLimitWait
    }

    static var waitBudgetMessage: String { loc("the Groq limit did not clear within 30 minutes of waiting, try again in an hour", "лимит Groq не освободился за 30 минут ожидания, попробуйте через час") }

    static func dailyLimitMessage(wait: TimeInterval) -> String {
        let hours = max(1, Int((wait / 3600).rounded(.up)))
        return loc("the Groq free-tier daily limit is used up, try again in \(hours) h", "дневной лимит бесплатного тарифа Groq исчерпан, попробуйте через \(hours) ч")
    }

    private struct VerboseResponse: Decodable {
        let text: String?
        let segments: [Seg]?
        struct Seg: Decodable {
            let start: Double
            let end: Double
            let text: String
            let avgLogprob: Double?
            let noSpeechProb: Double?
            let compressionRatio: Double?
            enum CodingKeys: String, CodingKey {
                case start, end, text
                case avgLogprob = "avg_logprob"
                case noSpeechProb = "no_speech_prob"
                case compressionRatio = "compression_ratio"
            }
        }
    }

    /// Parses verbose_json; segment times are shifted by the chunk's start offset.
    static func parseSegments(_ data: Data, chunk: AudioChunk) throws -> [WhisperSegment] {
        let response = try JSONDecoder().decode(VerboseResponse.self, from: data)
        if let segments = response.segments, !segments.isEmpty {
            return segments.map {
                WhisperSegment(start: $0.start + chunk.start, end: $0.end + chunk.start, text: $0.text,
                               avgLogprob: $0.avgLogprob, noSpeechProb: $0.noSpeechProb,
                               compressionRatio: $0.compressionRatio)
            }
        }
        // No segments but there is text: use it as a single piece spanning the whole chunk.
        if let text = response.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return [WhisperSegment(start: chunk.start, end: chunk.start + chunk.duration, text: text)]
        }
        return []
    }
}

/// Counter of finished chunks for the progress indicator, plus rate-limit wait accounting. Called from multiple tasks.
final class ChunkProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var done = 0
    private var total: Int
    private let report: @Sendable (ProviderPhase) -> Void
    private let now: @Sendable () -> Date

    // Rate-limit waiting: how many chunks are waiting, until when, and the total time already waited.
    private var waitingCount = 0
    private var waitingUntil = Date.distantPast
    private var waitingSince = Date.distantPast
    private var accumulatedWait: TimeInterval = 0

    init(total: Int, report: @escaping @Sendable (ProviderPhase) -> Void, now: @escaping @Sendable () -> Date = { Date() }) {
        self.total = total
        self.report = report
        self.now = now
    }

    /// Adjusts the total number of steps (once it is known how many clips need repair).
    func adjustTotal(by delta: Int) {
        lock.lock(); total = max(1, total + delta); lock.unlock()
    }

    func chunkFinished() {
        lock.lock(); done += 1; lock.unlock()
        reportProcessing()
    }

    /// While any chunk is waiting on a rate limit, report "waiting" instead of "processing" (otherwise other chunks' reports overwrite it).
    func reportProcessing() {
        lock.lock()
        let d = done, t = total, waiting = waitingCount > 0, until = waitingUntil
        lock.unlock()
        report(waiting ? .waitingRateLimit(until: until) : .processing(min(1, Double(d) / Double(max(1, t)))))
    }

    func beginWaiting() {
        lock.lock()
        if waitingCount == 0 { waitingSince = now() }
        waitingCount += 1
        lock.unlock()
    }

    func setWaitingUntil(_ date: Date) {
        lock.lock(); waitingUntil = date; lock.unlock()
        reportProcessing()
    }

    func endWaiting() {
        lock.lock()
        waitingCount -= 1
        if waitingCount == 0 { accumulatedWait += max(0, now().timeIntervalSince(waitingSince)) }
        lock.unlock()
        reportProcessing()
    }

    /// Total time this job has waited on rate limits (wall-clock; chunks waiting concurrently count once).
    func totalWaited(now: Date) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return accumulatedWait + (waitingCount > 0 ? max(0, now.timeIntervalSince(waitingSince)) : 0)
    }
}
