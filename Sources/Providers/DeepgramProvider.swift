import Foundation
import Core

/// Transcription via Deepgram (model nova-3): a single request whose response arrives synchronously.
///
/// API reference: https://developers.deepgram.com/docs
///   POST /v1/listen?<params>  (body = .m4a bytes, `Content-Type: audio/mp4`) -> results.channels[0].alternatives[0]
///   GET  /v1/projects -> {"projects": [{"project_id": ...}]}
///   GET  /v1/projects/{id}/balances -> {"balances": [{"amount": ..., "units": "usd"}]}
///   Authorization header: `Authorization: Token <key>`.
public struct DeepgramProvider: TranscriptionProvider {

    // MARK: Tunable constants

    /// EU endpoint (data is processed in the EU). Used by default; the same key works on both hosts.
    public static let euBaseURL = URL(string: "https://api.eu.deepgram.com")!
    /// US endpoint.
    public static let usBaseURL = URL(string: "https://api.deepgram.com")!
    public static let model = "nova-3"
    /// Opt out of Deepgram using the audio to improve its models (mip_opt_out=true).
    /// Off by default (the parameter is not sent) because the option may carry a surcharge.
    nonisolated(unsafe) public static var optOutOfModelImprovement = false
    /// Maximum number of keyterm hints sent.
    public static let maxKeyterms = 50
    /// Request timeout: an hour of audio takes about thirty seconds to process, so this leaves a wide margin.
    public static let requestTimeout: TimeInterval = 20 * 60

    public var id: ProviderID { .deepgram }

    let session: URLSession
    let baseURL: URL
    let timing: Timing
    /// Where to write the raw response (TRANSCRIBER_DEBUG_DIR), or nil.
    let debugDir: URL?

    public init(session: URLSession = .shared, baseURL: URL = DeepgramProvider.euBaseURL) {
        self.init(session: session, baseURL: baseURL, timing: .standard, debugDir: DebugDump.directoryFromEnvironment)
    }

    init(session: URLSession, baseURL: URL, timing: Timing, debugDir: URL? = nil) {
        self.session = session
        self.baseURL = baseURL
        self.timing = timing
        self.debugDir = debugDir
    }

    /// All delays in one place (replaced in tests).
    struct Timing: Sendable {
        var retryBaseDelay: TimeInterval = 2
        var sleep: Sleeper = defaultSleeper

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
            let data = try await listen(file: audio.url, options: options, apiKey: apiKey, progress: progress)
            if let debugDir { DebugDump.write(data, name: "deepgram_response.json", in: debugDir) }
            let response = try JSONDecoder.snake.decode(ListenResponse.self, from: data)
            return Self.buildTranscript(response, options: options, duration: audio.duration)
        } catch {
            throw mapToTranscriberError(error, provider: .deepgram)
        }
    }

    /// Account balance. Needs a key with the `billing:read` scope; on 403 and on any other failure this returns nil.
    /// Only an invalid key (401) is an error.
    public func checkBalance(apiKey: String) async throws -> AccountBalance? {
        do {
            let projects = try await getJSON("v1/projects", apiKey: apiKey, as: ProjectsResponse.self)
            guard let projectId = projects.projects.first?.projectId, !projectId.isEmpty else { return nil }
            let balances = try await getJSON("v1/projects/\(projectId)/balances", apiKey: apiKey, as: BalancesResponse.self)
            guard let first = balances.balances.first else { return nil }
            let total = balances.balances.reduce(0) { $0 + $1.amount }
            return AccountBalance(provider: .deepgram, amount: total, units: first.units ?? "usd")
        } catch TranscriberError.invalidAPIKey {
            throw TranscriberError.invalidAPIKey(.deepgram)
        } catch is CancellationError {
            throw TranscriberError.cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw TranscriberError.cancelled
        } catch {
            return nil
        }
    }

    // MARK: Transcription request

    /// Query parameters in the order they are sent (not URL-encoded).
    static func queryItems(for options: TranscriptionOptions) -> [(name: String, value: String)] {
        var items: [(String, String)] = [
            ("model", model),
            ("punctuate", "true"),
            ("paragraphs", "true"),
            // smart_format is off: it writes digits instead of words ("1" rather than "one").
            ("numerals", "false"),
        ]
        if optOutOfModelImprovement { items.append(("mip_opt_out", "true")) }
        if let code = options.language.isoCode {
            items.append(("language", code))
        } else {
            items.append(("detect_language", "true"))
        }
        // diarize=true is deprecated and errors out together with diarize_model, so only diarize_model is sent.
        // Deepgram has no "number of speakers" parameter, so expectedSpeakers is ignored.
        if options.speakers { items.append(("diarize_model", "v2")) }
        for term in cleanedKeyterms(options.keyterms, limit: maxKeyterms) {
            items.append(("keyterm", term))
        }
        return items
    }

    static func listenURL(baseURL: URL, options: TranscriptionOptions) -> URL {
        // Encode by hand: URLComponents leaves "&", "+" and "=" in values as they are, so a keyterm like "AT&T" would break the request.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        let query = queryItems(for: options).map { "\(enc($0.name))=\(enc($0.value))" }.joined(separator: "&")
        var components = URLComponents(url: baseURL.appendingPathComponent("v1/listen"), resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = query
        return components.url!
    }

    private func listen(file: URL, options: TranscriptionOptions, apiKey: String,
                        progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> Data {
        var request = URLRequest(url: Self.listenURL(baseURL: baseURL, options: options))
        request.httpMethod = "POST"
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Self.requestTimeout

        return try await performWithRetries(policy: timing.retry) {
            try Task.checkCancellation()
            // Once the whole file is sent, switch to "processing" (Deepgram answers only when everything is done).
            let uploadDone = Flag()
            let finishUpload: @Sendable () -> Void = {
                guard uploadDone.setOnce() else { return }
                progress(.uploading(1))
                progress(.processing(nil))
            }
            let delegate = UploadProgressDelegate { fraction in
                if fraction >= 1 { finishUpload() } else { progress(.uploading(fraction)) }
            }
            let (data, response) = try await session.upload(for: request, fromFile: file, delegate: delegate)
            guard let http = response as? HTTPURLResponse else {
                throw TransientFailure(underlying: .network(loc("empty response", "пустой ответ")))
            }
            let body = try Self.checkStatus(http, data: data)
            finishUpload()
            return body
        }
    }

    // MARK: Errors

    static var quotaMessage: String { loc("your Deepgram account is out of credit", "закончились деньги на счёте Deepgram") }

    static func looksLikeQuotaProblem(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["insufficient fund", "insufficient credit", "insufficient balance", "not enough credit",
                "out of credit", "out of funds", "no credits"].contains { t.contains($0) }
    }

    /// Deepgram error text: {"err_code": "...", "err_msg": "..."} or {"category": "...", "message": "..."}.
    static func errorMessage(from data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        for key in ["err_msg", "message", "error", "reason"] {
            if let s = obj[key] as? String, !s.isEmpty { return s }
        }
        return extractErrorMessage(from: data)
    }

    static func checkStatus(_ http: HTTPURLResponse, data: Data) throws -> Data {
        let code = http.statusCode
        if (200..<300).contains(code) { return data }
        let message = errorMessage(from: data)
        let bodyText = String(decoding: data.prefix(2000), as: UTF8.self)
        switch code {
        case 429:
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(parseDuration)
            throw TransientFailure(underlying: .server(.deepgram, loc("too many requests, try again later", "слишком много запросов, попробуйте позже")), retryAfter: wait)
        case 500...599:
            throw TransientFailure(underlying: .server(.deepgram, message ?? loc("temporary server error (\(code))", "временная ошибка сервера (\(code))")))
        default:
            break
        }
        if code == 402 || looksLikeQuotaProblem(message ?? bodyText) {
            throw TranscriberError.quotaExceeded(.deepgram, quotaMessage)
        }
        switch code {
        case 401, 403: throw TranscriberError.invalidAPIKey(.deepgram)
        case 413: throw TranscriberError.server(.deepgram, loc("the file is too large", "файл слишком большой"))
        default: throw TranscriberError.server(.deepgram, message ?? loc("error \(code)", "ошибка \(code)"))
        }
    }

    // MARK: Balance

    private func getJSON<T: Decodable>(_ path: String, apiKey: String, as type: T.Type) async throws -> T {
        // The management API (projects, balances) is only served on the global host;
        // the EU host returns 404. Transcription itself stays on the EU host.
        let managementBase = baseURL == Self.euBaseURL ? Self.usBaseURL : baseURL
        var request = URLRequest(url: managementBase.appendingPathComponent(path))
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranscriberError.server(.deepgram, loc("empty response", "пустой ответ")) }
        if http.statusCode == 401 { throw TranscriberError.invalidAPIKey(.deepgram) }
        guard (200..<300).contains(http.statusCode) else { throw TranscriberError.server(.deepgram, loc("error \(http.statusCode)", "ошибка \(http.statusCode)")) }
        return try JSONDecoder.snake.decode(T.self, from: data)
    }

    // MARK: Building the result

    static func buildTranscript(_ response: ListenResponse, options: TranscriptionOptions,
                                duration: TimeInterval) -> Transcript {
        let channel = response.results?.channels.first
        let alternative = channel?.alternatives.first
        let language = channel?.detectedLanguage ?? options.language.isoCode
        let clean = (language ?? "").lowercased().hasPrefix("ru")
        func prepare(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean ? DeepgramCleanup.clean(trimmed) : trimmed
        }

        var paragraphs: [TranscriptParagraph] = []
        for item in alternative?.paragraphs?.paragraphs ?? [] {
            let text = prepare((item.sentences ?? []).map(\.text).joined(separator: " "))
            guard !text.isEmpty else { continue }
            let speaker = options.speakers ? item.speaker.map(speakerLabel) : nil
            paragraphs.append(contentsOf: split(text: text, start: item.start, end: item.end, speaker: speaker))
        }

        if paragraphs.isEmpty {
            // No paragraphs: take the whole text as one piece and split it ourselves.
            let text = prepare(alternative?.transcript ?? "")
            if !text.isEmpty {
                let words = alternative?.words ?? []
                let start = words.first?.start ?? 0
                let end = words.last?.end ?? (response.metadata?.duration ?? duration)
                paragraphs = split(text: text, start: start, end: max(end, start), speaker: nil)
            }
        }
        return Transcript(paragraphs: paragraphs, language: language)
    }

    /// A normal paragraph is kept as is; an extremely long one is split at sentence boundaries.
    private static func split(text: String, start: TimeInterval, end: TimeInterval, speaker: String?) -> [TranscriptParagraph] {
        if text.count <= ParagraphSplitter.hardLength {
            return [TranscriptParagraph(start: start, end: end, text: text, speaker: speaker)]
        }
        return ParagraphSplitter.split(ParagraphSplitter.words(fromText: text, start: start, end: end), speaker: speaker)
    }

    /// 0 -> "A", 1 -> "B", ... 25 -> "Z", then "A1", "B1", ...
    static func speakerLabel(_ index: Int) -> String {
        let n = max(0, index)
        let letter = String(UnicodeScalar(UInt8(65 + n % 26)))
        return n < 26 ? letter : letter + String(n / 26)
    }

    // MARK: JSON

    struct ListenResponse: Decodable {
        let metadata: Metadata?
        let results: Results?
    }
    struct Metadata: Decodable {
        let duration: Double?
        let requestId: String?
    }
    struct Results: Decodable {
        let channels: [Channel]
    }
    struct Channel: Decodable {
        let detectedLanguage: String?
        let alternatives: [Alternative]
    }
    struct Alternative: Decodable {
        let transcript: String?
        let words: [Word]?
        let paragraphs: Paragraphs?
    }
    struct Word: Decodable {
        let word: String?
        let punctuatedWord: String?
        let start: Double
        let end: Double
        let speaker: Int?
    }
    struct Paragraphs: Decodable {
        let paragraphs: [Paragraph]?
    }
    struct Paragraph: Decodable {
        let sentences: [Sentence]?
        let speaker: Int?
        let start: Double
        let end: Double
        let numWords: Int?
    }
    struct Sentence: Decodable {
        let text: String
        let start: Double?
        let end: Double?
    }

    private struct ProjectsResponse: Decodable {
        let projects: [Project]
        struct Project: Decodable { let projectId: String? }
    }
    private struct BalancesResponse: Decodable {
        let balances: [Balance]
        struct Balance: Decodable {
            let amount: Double
            let units: String?
        }
    }
}

/// One-shot flag for closures.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    /// True only on the first call.
    func setOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if isSet { return false }
        isSet = true
        return true
    }
}

private extension JSONDecoder {
    static var snake: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
}
