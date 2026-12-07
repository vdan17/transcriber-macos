import Foundation
import Core

/// Transcription via AssemblyAI: upload the whole file -> create a job -> poll -> paragraphs / utterances.
///
/// API reference: https://www.assemblyai.com/docs
///   POST /v2/upload (body = file bytes) -> {"upload_url": "..."}
///   POST /v2/transcript -> {"id": "...", "status": "queued"}
///   GET  /v2/transcript/{id} -> status: queued | processing | completed | error
///   GET  /v2/transcript/{id}/paragraphs -> {"paragraphs": [{"text","start","end"}]}
///   Authorization header: `Authorization: <key>` (no "Bearer" prefix).
public struct AssemblyAIProvider: TranscriptionProvider {

    // MARK: Tunable constants

    /// Primary (US) API endpoint.
    public static let usBaseURL = URL(string: "https://api.assemblyai.com")!
    /// Speech models in priority order. `assemblyai-stt-3-7` supports Russian, `speakers_expected` and `keyterms_prompt`;
    /// `universal-2` (99 languages) is the fallback. The retired `universal-3-5-pro` is no longer requested.
    public static let speechModels = ["assemblyai-stt-3-7", "universal-2"]
    /// Maximum number of keyterms_prompt entries sent.
    public static let maxKeyterms = 100
    /// Whether to delete the transcript from AssemblyAI's servers after fetching it (privacy).
    nonisolated(unsafe) public static var deleteAfterFetch = true

    public var id: ProviderID { .assemblyAI }

    let session: URLSession
    let baseURL: URL
    let timing: Timing
    /// Where to write the final JSON (TRANSCRIBER_DEBUG_DIR), or nil.
    let debugDir: URL?

    public init(session: URLSession = .shared, baseURL: URL = AssemblyAIProvider.usBaseURL) {
        self.init(session: session, baseURL: baseURL, timing: .standard, debugDir: DebugDump.directoryFromEnvironment)
    }

    init(session: URLSession, baseURL: URL, timing: Timing, debugDir: URL? = nil) {
        self.session = session
        self.baseURL = baseURL
        self.timing = timing
        self.debugDir = debugDir
    }

    /// All delays and timeouts in one place (replaced in tests).
    struct Timing: Sendable {
        var fastPollInterval: TimeInterval = 3
        var fastPollWindow: TimeInterval = 60
        var slowPollInterval: TimeInterval = 5
        var minTimeout: TimeInterval = 30 * 60
        var timeoutFactor: Double = 2
        var retryBaseDelay: TimeInterval = 1
        /// How long a service outage is tolerated while polling (a paid job is not abandoned over a brief outage).
        var pollOutageTolerance: TimeInterval = 10 * 60
        var pollOutageInterval: TimeInterval = 7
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
            progress(.uploading(0))
            let uploadURL = try await upload(file: audio.url, apiKey: apiKey, progress: progress)
            progress(.uploading(1))

            let transcriptID = try await createTranscript(audioURL: uploadURL, options: options, apiKey: apiKey)
            let done = try await waitForCompletion(id: transcriptID, audioDuration: audio.duration,
                                                   apiKey: apiKey, progress: progress)
            let transcript = try await buildTranscript(done, id: transcriptID, options: options, apiKey: apiKey)
            if Self.deleteAfterFetch { await deleteTranscript(id: transcriptID, apiKey: apiKey) }
            return transcript
        } catch {
            throw mapToTranscriberError(error, provider: .assemblyAI)
        }
    }

    // MARK: Steps

    private func upload(file: URL, apiKey: String,
                        progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> String {
        var request = URLRequest(url: baseURL.appendingPathComponent("v2/upload"))
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600

        let delegate = UploadProgressDelegate { progress(.uploading($0)) }
        let data = try await call {
            try await self.session.upload(for: request, fromFile: file, delegate: delegate)
        }
        return try JSONDecoder().decode(UploadResponse.self, from: data).uploadURL
    }

    private func createTranscript(audioURL: String, options: TranscriptionOptions, apiKey: String) async throws -> String {
        func makeBody(models: [String]?) -> CreateRequest {
            CreateRequest(audioURL: audioURL,
                          languageCode: options.language.isoCode,
                          languageDetection: options.language == .auto ? true : nil,
                          speakerLabels: options.speakers,
                          punctuate: true,
                          formatText: true,
                          disfluencies: false,
                          speakersExpected: Self.speakersExpected(for: options),
                          keytermsPrompt: Self.keyterms(for: options),
                          speechModels: models)
        }
        func makeRequest(_ body: CreateRequest) throws -> URLRequest {
            var r = URLRequest(url: baseURL.appendingPathComponent("v2/transcript"))
            r.httpMethod = "POST"
            r.setValue(apiKey, forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONEncoder().encode(body)
            return r
        }

        let first = try makeRequest(makeBody(models: Self.speechModels))
        let data: Data
        do {
            data = try await call { try await self.session.data(for: first) }
        } catch TranscriberError.server(.assemblyAI, let message) where message.lowercased().contains("speech_model") {
            // Safety net: if the service rejects the model list, retry without it and let it choose.
            let retry = try makeRequest(makeBody(models: nil))
            data = try await call { try await self.session.data(for: retry) }
        }
        return try JSONDecoder.snake.decode(TranscriptResponse.self, from: data).id
    }

    /// Expected number of speakers: only when speaker labels are on and the count is known (> 0).
    static func speakersExpected(for options: TranscriptionOptions) -> Int? {
        guard options.speakers, let n = options.expectedSpeakers, n > 0 else { return nil }
        return n
    }

    /// Keyterms: trimmed, no empty entries, at most `maxKeyterms`; empty -> nil (the field is omitted).
    static func keyterms(for options: TranscriptionOptions) -> [String]? {
        let terms = cleanedKeyterms(options.keyterms, limit: maxKeyterms)
        return terms.isEmpty ? nil : terms
    }

    /// Asks AssemblyAI to delete the transcript from its servers. A single request without retries; errors are ignored.
    private func deleteTranscript(id: String, apiKey: String) async {
        var request = URLRequest(url: baseURL.appendingPathComponent("v2/transcript/\(id)"))
        request.httpMethod = "DELETE"
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        _ = try? await session.data(for: request)
    }

    private func waitForCompletion(id: String, audioDuration: TimeInterval, apiKey: String,
                                   progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> TranscriptResponse {
        let timeout = max(timing.minTimeout, timing.timeoutFactor * audioDuration)
        let started = timing.now()
        var outageSince: Date?
        while true {
            try Task.checkCancellation()
            let response: TranscriptResponse
            let raw: Data
            do {
                (response, raw) = try await pollOnce(path: "v2/transcript/\(id)", apiKey: apiKey)
                outageSince = nil
            } catch let failure as TransientFailure {
                // Brief connection loss or 5xx: keep polling until the outage tolerance is exceeded.
                let since = outageSince ?? timing.now()
                outageSince = since
                let now = timing.now()
                if now.timeIntervalSince(since) > timing.pollOutageTolerance {
                    throw Self.withTranscriptID(failure.underlying, id: id)
                }
                if now.timeIntervalSince(started) > timeout { throw Self.timeoutError(id: id) }
                progress(.processing(nil))
                try await timing.sleep(timing.pollOutageInterval)
                continue
            }
            switch response.status {
            case "completed":
                if let debugDir { DebugDump.write(raw, name: "assemblyai_transcript.json", in: debugDir) }
                return response
            case "error":
                let text = response.error ?? loc("unknown error", "неизвестная ошибка")
                if Self.looksLikeQuotaProblem(text) {
                    throw TranscriberError.quotaExceeded(.assemblyAI, loc("your AssemblyAI account has insufficient funds. Top up the balance on the service's website.", "на счёте AssemblyAI не хватает средств. Пополните баланс на сайте сервиса."))
                }
                throw TranscriberError.server(.assemblyAI, text)
            default:
                progress(.processing(nil))
            }
            let elapsed = timing.now().timeIntervalSince(started)
            if elapsed > timeout { throw Self.timeoutError(id: id) }
            // Poll more often during the first minute, less often afterwards.
            try await timing.sleep(elapsed < timing.fastPollWindow ? timing.fastPollInterval : timing.slowPollInterval)
        }
    }

    static func timeoutError(id: String) -> TranscriberError {
        .server(.assemblyAI, loc("transcription is taking too long, try again later (AssemblyAI job ID: \(id))", "расшифровка идёт слишком долго, попробуйте ещё раз позже (номер задания в AssemblyAI: \(id))"))
    }

    /// Appends the job id: the job is already paid for and its result can be fetched from the AssemblyAI site.
    static func withTranscriptID(_ error: TranscriberError, id: String) -> TranscriberError {
        switch error {
        case .network(let d): return .network(loc("\(d); the job was already started in AssemblyAI, its ID: \(id)", "\(d); задание уже запущено в AssemblyAI, его номер: \(id)"))
        case .server(let p, let d): return .server(p, loc("\(d); the job was already started in AssemblyAI, its ID: \(id)", "\(d); задание уже запущено в AssemblyAI, его номер: \(id)"))
        default: return error
        }
    }

    /// One status poll without retries: network failures and 5xx become TransientFailure for the polling loop.
    private func pollOnce(path: String, apiKey: String) async throws -> (TranscriptResponse, Data) {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        let data: Data
        do {
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TransientFailure(underlying: .network(loc("empty response", "пустой ответ")))
            }
            data = try Self.checkStatus(http, data: body)
        } catch let urlError as URLError where isTransientURLError(urlError) {
            throw TransientFailure(underlying: .network(urlError.localizedDescription))
        }
        return (try JSONDecoder.snake.decode(TranscriptResponse.self, from: data), data)
    }

    private func buildTranscript(_ done: TranscriptResponse, id: String,
                                 options: TranscriptionOptions, apiKey: String) async throws -> Transcript {
        let language = done.languageCode ?? options.language.isoCode

        // With speaker labels a paragraph is one speaker's utterance. A long monologue (one utterance spanning half an hour)
        // is split into readable paragraphs by words; each paragraph keeps the speaker label.
        if options.speakers, let utterances = done.utterances, !utterances.isEmpty {
            let paragraphs = utterances.flatMap { u in
                ParagraphSplitter.split(Self.timedWords(words: u.words, text: u.text, start: u.start, end: u.end),
                                        speaker: u.speaker)
            }
            return Transcript(paragraphs: paragraphs, language: language)
        }

        let response = try await getParagraphs(id: id, apiKey: apiKey)
        let paragraphs = response.paragraphs.flatMap { item -> [TranscriptParagraph] in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Normal paragraphs stay as they are; only extremely long ones are split.
            if text.count <= ParagraphSplitter.hardLength {
                return [TranscriptParagraph(start: item.start / 1000, end: item.end / 1000, text: text)]
            }
            return ParagraphSplitter.split(Self.timedWords(words: item.words, text: text, start: item.start, end: item.end),
                                           speaker: nil)
        }
        return Transcript(paragraphs: paragraphs, language: language)
    }

    /// Words with times in seconds: from the `words` array (milliseconds), or, if absent, derived from the text proportionally.
    static func timedWords(words: [Word]?, text: String, start: Double, end: Double) -> [TimedWord] {
        if let words, !words.isEmpty {
            return words.map { TimedWord(text: $0.text, start: $0.start / 1000, end: $0.end / 1000) }
        }
        return ParagraphSplitter.words(fromText: text, start: start / 1000, end: end / 1000)
    }

    // MARK: HTTP

    private func getParagraphs(id: String, apiKey: String) async throws -> ParagraphsResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("v2/transcript/\(id)/paragraphs"))
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        let data = try await call { try await self.session.data(for: request) }
        return try JSONDecoder.snake.decode(ParagraphsResponse.self, from: data)
    }

    /// One HTTP call with retries; returns the body of a successful response.
    private func call(_ send: () async throws -> (Data, URLResponse)) async throws -> Data {
        try await performWithRetries(policy: timing.retry) {
            let (data, response) = try await send()
            guard let http = response as? HTTPURLResponse else {
                throw TransientFailure(underlying: .network(loc("empty response", "пустой ответ")))
            }
            return try Self.checkStatus(http, data: data)
        }
    }

    static func looksLikeQuotaProblem(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["insufficient", "balance", "credit", "billing", "payment", "out of funds"].contains { t.contains($0) }
    }

    static func checkStatus(_ http: HTTPURLResponse, data: Data) throws -> Data {
        let code = http.statusCode
        if (200..<300).contains(code) { return data }
        let message = extractErrorMessage(from: data)
        switch code {
        case 401, 403:
            throw TranscriberError.invalidAPIKey(.assemblyAI)
        case 402:
            throw TranscriberError.quotaExceeded(.assemblyAI, loc("your AssemblyAI account has insufficient funds. Top up the balance on the service's website.", "на счёте AssemblyAI не хватает средств. Пополните баланс на сайте сервиса."))
        case 429:
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(parseDuration)
            throw TransientFailure(underlying: .server(.assemblyAI, loc("too many requests, try again later", "слишком много запросов, попробуйте позже")), retryAfter: wait)
        case 500...599:
            throw TransientFailure(underlying: .server(.assemblyAI, message ?? loc("temporary server error (\(code))", "временная ошибка сервера (\(code))")))
        default:
            if let message, looksLikeQuotaProblem(message) {
                throw TranscriberError.quotaExceeded(.assemblyAI, loc("your AssemblyAI account has insufficient funds. Top up the balance on the service's website.", "на счёте AssemblyAI не хватает средств. Пополните баланс на сайте сервиса."))
            }
            throw TranscriberError.server(.assemblyAI, message ?? loc("error \(code)", "ошибка \(code)"))
        }
    }

    // MARK: JSON

    private struct CreateRequest: Encodable {
        var audioURL: String
        var languageCode: String?
        var languageDetection: Bool?
        var speakerLabels: Bool
        var punctuate: Bool
        var formatText: Bool
        var disfluencies: Bool
        var speakersExpected: Int?
        var keytermsPrompt: [String]?
        var speechModels: [String]?

        enum CodingKeys: String, CodingKey {
            case audioURL = "audio_url"
            case languageCode = "language_code"
            case languageDetection = "language_detection"
            case speakerLabels = "speaker_labels"
            case punctuate
            case formatText = "format_text"
            case disfluencies
            case speakersExpected = "speakers_expected"
            case keytermsPrompt = "keyterms_prompt"
            case speechModels = "speech_models"
        }
    }

    private struct UploadResponse: Decodable {
        let uploadURL: String
        enum CodingKeys: String, CodingKey { case uploadURL = "upload_url" }
    }

    struct TranscriptResponse: Decodable {
        let id: String
        let status: String
        let error: String?
        let languageCode: String?
        let utterances: [Utterance]?
    }

    struct Utterance: Decodable {
        let speaker: String?
        let text: String
        let start: Double   // milliseconds
        let end: Double
        let words: [Word]?
    }

    struct Word: Decodable {
        let text: String
        let start: Double   // milliseconds
        let end: Double
        let speaker: String?
    }

    struct ParagraphsResponse: Decodable {
        let paragraphs: [Item]
        struct Item: Decodable {
            let text: String
            let start: Double   // milliseconds
            let end: Double
            let words: [Word]?
        }
    }
}

private extension JSONDecoder {
    static var snake: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
}

/// Reports file upload progress.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    init(onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}
