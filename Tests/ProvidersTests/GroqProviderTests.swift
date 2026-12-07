import XCTest
import Core
@testable import Providers

final class GroqProviderTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        pinAppLanguage(.ru)   // these tests assert the Russian error texts
        StubURLProtocol.reset()
        dir = try makeTempDir()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: dir)
    }

    private func provider(sleeps: Locked<[TimeInterval]> = Locked([])) -> GroqProvider {
        var timing = GroqProvider.Timing()
        timing.retryBaseDelay = 0
        timing.rateLimitMargin = 0
        timing.sleep = { s in sleeps.with { $0.append(s) } }
        return GroqProvider(session: StubURLProtocol.makeSession(), endpoint: GroqProvider.transcriptionsURL, timing: timing)
    }

    /// A chunk backed by its own file containing its name, so the stub "server" can tell which chunk it received.
    private func makeChunks(_ specs: [(start: TimeInterval, duration: TimeInterval)]) throws -> [AudioChunk] {
        try specs.enumerated().map { i, spec in
            let url = dir.appendingPathComponent("chunk\(i).m4a")
            try Data("CHUNK-\(i)-BYTES".utf8).write(to: url)
            return AudioChunk(url: url, start: spec.start, duration: spec.duration)
        }
    }

    private func run(_ p: GroqProvider, chunks: [AudioChunk], options: TranscriptionOptions = TranscriptionOptions(provider: .groq),
                     phases: Locked<[ProviderPhase]> = Locked([]), preparer: FakePreparer? = nil) async throws -> Transcript {
        let audio = PreparedAudio(url: dir.appendingPathComponent("whole.m4a"),
                                  duration: chunks.map { $0.start + $0.duration }.max() ?? 0, energy: [], energyStep: 0.1)
        return try await p.transcribe(audio: audio, options: options, apiKey: "gsk_test", workDir: dir,
                                      preparer: preparer ?? FakePreparer(chunks: chunks)) { ph in phases.with { $0.append(ph) } }
    }

    private static func verbose(_ segments: [(Double, Double, String, Double, Double, Double)]) -> String {
        let items = segments.enumerated().map { i, s in
            #"{"id": \#(i), "seek": 0, "start": \#(s.0), "end": \#(s.1), "text": "\#(s.2)", "tokens": [50364, 2425], "temperature": 0.0, "avg_logprob": \#(s.3), "compression_ratio": \#(s.5), "no_speech_prob": \#(s.4)}"#
        }.joined(separator: ",")
        return #"{"task": "transcribe", "language": "Russian", "duration": 600.0, "text": "x", "segments": [\#(items)]}"#
    }

    // MARK: Multipart

    func testMultipartBody() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([(0, 3, " Привет, мир.", -0.2, 0.01, 1.2)])) }
        let chunks = try makeChunks([(0, 10)])
        _ = try await run(provider(), chunks: chunks, options: TranscriptionOptions(provider: .groq, language: .russian, groqModel: .largeV3Turbo))

        let req = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.url.absoluteString, "https://api.groq.com/openai/v1/audio/transcriptions")
        XCTAssertEqual(req.header("Authorization"), "Bearer gsk_test")
        let contentType = try XCTUnwrap(req.header("Content-Type"))
        XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))
        let body = req.bodyString
        XCTAssertTrue(body.hasPrefix("--\(boundary)\r\n"))
        XCTAssertTrue(body.hasSuffix("--\(boundary)--\r\n"))
        XCTAssertTrue(body.contains("Content-Disposition: form-data; name=\"file\"; filename=\"chunk.m4a\"\r\nContent-Type: audio/mp4\r\n\r\nCHUNK-0-BYTES\r\n"))
        func field(_ name: String, _ value: String) {
            XCTAssertTrue(body.contains("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"), "нет поля \(name)=\(value)")
        }
        field("model", "whisper-large-v3-turbo")
        field("language", "ru")
        field("response_format", "verbose_json")
        field("temperature", "0")
        field("timestamp_granularities[]", "segment")
    }

    func testAutoLanguageOmitsLanguageField() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([(0, 3, "Hi.", -0.2, 0.01, 1.2)])) }
        _ = try await run(provider(), chunks: try makeChunks([(0, 10)]), options: TranscriptionOptions(provider: .groq, language: .auto))
        XCTAssertFalse(StubURLProtocol.requests[0].bodyString.contains("name=\"language\""))
    }

    // MARK: Chunk offsets and ordering

    func testSegmentsAreOffsetByChunkStartAndOrdered() async throws {
        StubURLProtocol.handler = { req in
            if req.bodyString.contains("CHUNK-0-BYTES") {
                return .json(200, Self.verbose([(0.5, 4.0, " Первый кусок.", -0.2, 0.01, 1.2)]))
            }
            if req.bodyString.contains("CHUNK-1-BYTES") {
                return .json(200, Self.verbose([(1.0, 5.0, " Второй кусок.", -0.2, 0.01, 1.2)]))
            }
            return .json(200, Self.verbose([(2.0, 6.0, " Третий кусок.", -0.2, 0.01, 1.2)]))
        }
        let chunks = try makeChunks([(0, 600), (598.5, 600), (1200, 300)])
        let phases = Locked<[ProviderPhase]>([])
        let result = try await run(provider(), chunks: chunks, phases: phases)

        XCTAssertEqual(result.paragraphs.map(\.text), ["Первый кусок.", "Второй кусок.", "Третий кусок."])
        XCTAssertEqual(result.paragraphs.map(\.start), [0.5, 599.5, 1202.0])
        XCTAssertEqual(result.paragraphs.map(\.end), [4.0, 603.5, 1206.0])
        // Progress ends at 3/3.
        XCTAssertEqual(phases.current.last, .processing(1.0))
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
    }

    // MARK: Rate limiting (429)

    func testRateLimitThenSuccess() async throws {
        let calls = Locked(0)
        StubURLProtocol.handler = { _ in
            let n = calls.with { $0 += 1; return $0 }
            if n == 1 {
                return .json(429, #"{"error": {"message": "Rate limit reached for model `whisper-large-v3` in organization `org_x` service tier `on_demand` on seconds of audio per hour (ASH): Limit 7200, Used 7200, Requested 600. Please try again in 7.5s.", "type": "seconds", "code": "rate_limit_exceeded"}}"#,
                             headers: ["retry-after": "7"])
            }
            return .json(200, Self.verbose([(0, 3, " После ожидания.", -0.2, 0.01, 1.2)]))
        }
        let sleeps = Locked<[TimeInterval]>([])
        let phases = Locked<[ProviderPhase]>([])
        let result = try await run(provider(sleeps: sleeps), chunks: try makeChunks([(0, 10)]), phases: phases)

        XCTAssertEqual(result.paragraphs.map(\.text), ["После ожидания."])
        XCTAssertEqual(calls.current, 2)
        XCTAssertEqual(sleeps.current, [7])
        XCTAssertTrue(phases.current.contains { if case .waitingRateLimit = $0 { return true } else { return false } })
    }

    func testRateLimitWaitFallbacks() {
        func response(_ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: GroqProvider.transcriptionsURL, statusCode: 429, httpVersion: nil, headerFields: headers)!
        }
        XCTAssertEqual(GroqProvider.rateLimitWait(response(["Retry-After": "12"]), body: Data()), 12)
        // Without retry-after, use the nearest of the reset headers.
        XCTAssertEqual(GroqProvider.rateLimitWait(response(["x-ratelimit-reset-requests": "2m59.56s", "x-ratelimit-reset-tokens": "7.66s"]), body: Data()), 7.66, accuracy: 0.001)
        XCTAssertEqual(GroqProvider.rateLimitWait(response(["x-ratelimit-reset-audio-seconds": "20m32.5s", "x-ratelimit-reset-requests": "43.2s"]), body: Data()), 43.2, accuracy: 0.001)
        // retry-after takes precedence over everything else.
        XCTAssertEqual(GroqProvider.rateLimitWait(response(["retry-after": "30", "x-ratelimit-reset-requests": "1s"]), body: Data()), 30)
        XCTAssertEqual(GroqProvider.rateLimitWait(response([:]), body: Data(#"{"error": {"message": "Please try again in 1h2m3s."}}"#.utf8)), 3723)
        XCTAssertEqual(GroqProvider.rateLimitWait(response([:]), body: Data()), 60)
    }

    func testHugeRetryAfterMeansDailyQuota() async throws {
        let sleeps = Locked<[TimeInterval]>([])
        StubURLProtocol.handler = { _ in .json(429, #"{"error": {"message": "limit"}}"#, headers: ["retry-after": "7200"]) }
        do {
            _ = try await run(provider(sleeps: sleeps), chunks: try makeChunks([(0, 10)]))
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? TranscriberError,
                           .quotaExceeded(.groq, "дневной лимит бесплатного тарифа Groq исчерпан, попробуйте через 2 ч"))
        }
        XCTAssertTrue(sleeps.current.isEmpty)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    // MARK: Errors

    func test401And413() async throws {
        StubURLProtocol.handler = { _ in .json(401, #"{"error": {"message": "Invalid API Key", "type": "invalid_request_error", "code": "invalid_api_key"}}"#) }
        do { _ = try await run(provider(), chunks: try makeChunks([(0, 10)])); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .invalidAPIKey(.groq)) }

        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in .json(413, #"{"error": {"message": "Request Entity Too Large"}}"#) }
        do { _ = try await run(provider(), chunks: try makeChunks([(0, 10)])); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .server(.groq, "файл слишком большой")) }
    }

    func testServerErrorsAreRetriedThenGiveUp() async throws {
        StubURLProtocol.handler = { _ in .json(503, #"{"error": {"message": "Service Unavailable"}}"#) }
        do { _ = try await run(provider(), chunks: try makeChunks([(0, 10)])); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .server(.groq, "Service Unavailable")) }
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
    }

    func testNetworkErrorRetriedThenSucceeds() async throws {
        let calls = Locked(0)
        StubURLProtocol.handler = { _ in
            calls.with { $0 += 1; return $0 } < 3 ? .fail(.networkConnectionLost) : .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)]))
        }
        let result = try await run(provider(), chunks: try makeChunks([(0, 10)]))
        XCTAssertEqual(result.paragraphs.map(\.text), ["Ок."])
        XCTAssertEqual(calls.current, 3)
    }

    // MARK: Cleanup end to end

    func testHallucinationsFilteredEndToEnd() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([
            (0, 3, " Нормальная речь.", -0.2, 0.02, 1.3),
            (3, 6, " Субтитры сделал DimaTorzok", -0.9, 0.1, 1.0),
            (6, 9, " Это тишина, которую выдумали.", -1.4, 0.8, 1.0),
            (9, 12, " И снова речь.", -0.3, 0.01, 1.2),
        ])) }
        let result = try await run(provider(), chunks: try makeChunks([(0, 12)]))
        // Dropped segments leave a gap > 2 s, hence two paragraphs.
        XCTAssertEqual(result.paragraphs.map(\.text), ["Нормальная речь.", "И снова речь."])
        XCTAssertEqual(result.paragraphs.map(\.start), [0, 9])
    }

    // MARK: Prompt

    func testPromptContainsKeyterms() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)])) }
        let chunks = try makeChunks([(0, 10)])
        let options = TranscriptionOptions(provider: .groq, language: .russian, keyterms: ["  Acme ", "", "ChatGPT"])
        _ = try await run(provider(), chunks: chunks, options: options)
        let expected = GroqProvider.punctuationPrompt + " Acme, ChatGPT."
        XCTAssertTrue(StubURLProtocol.requests.last!.bodyString.contains("name=\"prompt\"\r\n\r\n\(expected)\r\n"))

        // No prompt is sent for English, even with key terms.
        let en = TranscriptionOptions(provider: .groq, language: .english, keyterms: ["Acme"])
        _ = try await run(provider(), chunks: chunks, options: en)
        XCTAssertFalse(StubURLProtocol.requests.last!.bodyString.contains("name=\"prompt\""))
    }

    func testPromptWithoutKeytermsIsUnchanged() {
        XCTAssertEqual(GroqProvider.prompt(keyterms: []), GroqProvider.punctuationPrompt)
        XCTAssertEqual(GroqProvider.prompt(keyterms: ["", "  "]), GroqProvider.punctuationPrompt)
    }

    func testPromptWithManyKeytermsStaysUnderLimitAndDropsExtras() {
        let terms = (0..<200).map { "Термин\($0)" }
        let prompt = GroqProvider.prompt(keyterms: terms)
        XCTAssertLessThanOrEqual(prompt.count, GroqProvider.maxPromptLength)
        XCTAssertGreaterThan(prompt.count, GroqProvider.maxPromptLength - 30)   // filled up to the limit
        XCTAssertTrue(prompt.hasPrefix(GroqProvider.punctuationPrompt + " Термин0, Термин1, "))
        XCTAssertTrue(prompt.hasSuffix("."))
        XCTAssertFalse(prompt.contains("Термин199"))
        // Whole terms only, none cut mid-word.
        let sent = String(prompt.dropFirst(GroqProvider.punctuationPrompt.count + 1).dropLast())
        for t in sent.components(separatedBy: ", ") { XCTAssertTrue(terms.contains(t), t) }
    }

    func testKeytermsEchoIsFilteredFromResult() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([
            (0, 4, " Нормальная речь.", -0.2, 0.01, 1.2),
            (5, 8, " Acme, ChatGPT.", -0.9, 0.2, 1.0),     // prompt echo
            (9, 12, " И снова речь.", -0.3, 0.01, 1.2),
        ])) }
        let options = TranscriptionOptions(provider: .groq, language: .russian, keyterms: ["Acme", "ChatGPT"])
        let result = try await run(provider(), chunks: try makeChunks([(0, 12)]), options: options)
        XCTAssertEqual(result.paragraphs.map(\.text), ["Нормальная речь.", "И снова речь."])
    }

    func testSingleKeytermIsNotTreatedAsEcho() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([
            (0, 4, " Мы работаем с Acme.", -0.2, 0.01, 1.2),
        ])) }
        let options = TranscriptionOptions(provider: .groq, language: .russian, keyterms: ["Acme"])
        let result = try await run(provider(), chunks: try makeChunks([(0, 12)]), options: options)
        XCTAssertEqual(result.paragraphs.map(\.text), ["Мы работаем с Acme."])
    }

    func testEchoPhrasesOnlyWhenPromptIsSent() {
        let terms = ["Acme", "ChatGPT"]
        XCTAssertEqual(GroqProvider.echoPhrases(for: TranscriptionOptions(provider: .groq, language: .russian, keyterms: terms)), ["Acme, ChatGPT."])
        XCTAssertEqual(GroqProvider.echoPhrases(for: TranscriptionOptions(provider: .groq, language: .english, keyterms: terms)), [])
        XCTAssertEqual(GroqProvider.echoPhrases(for: TranscriptionOptions(provider: .groq, language: .russian)), [])
    }

    func testPromptSentOnlyForRussianAndWhenEnabled() async throws {
        let saved = GroqProvider.usePunctuationPrompt
        defer { GroqProvider.usePunctuationPrompt = saved }
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)])) }
        let chunks = try makeChunks([(0, 10)])
        let promptField = "name=\"prompt\"\r\n\r\n\(GroqProvider.punctuationPrompt)\r\n"

        GroqProvider.usePunctuationPrompt = true
        _ = try await run(provider(), chunks: chunks, options: TranscriptionOptions(provider: .groq, language: .russian))
        XCTAssertTrue(StubURLProtocol.requests.last!.bodyString.contains(promptField))

        _ = try await run(provider(), chunks: chunks, options: TranscriptionOptions(provider: .groq, language: .english))
        XCTAssertFalse(StubURLProtocol.requests.last!.bodyString.contains("name=\"prompt\""))
        _ = try await run(provider(), chunks: chunks, options: TranscriptionOptions(provider: .groq, language: .auto))
        XCTAssertFalse(StubURLProtocol.requests.last!.bodyString.contains("name=\"prompt\""))

        GroqProvider.usePunctuationPrompt = false
        _ = try await run(provider(), chunks: chunks, options: TranscriptionOptions(provider: .groq, language: .russian))
        XCTAssertFalse(StubURLProtocol.requests.last!.bodyString.contains("name=\"prompt\""))
    }

    func testEchoedPromptIsDropped() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([
            (0, 3, " Нормальная речь.", -0.2, 0.02, 1.3),
            (3, 6, " Здравствуйте. Итак, давайте начнём: сегодня обсудим, как прошла неделя.", -0.4, 0.5, 1.0),
            (6, 8, " Итак, давайте начнем сегодня обсудим как прошла неделя", -0.4, 0.5, 1.0),
            (8, 10, " Здравствуйте.", -0.3, 0.01, 1.0),
        ])) }
        let result = try await run(provider(), chunks: try makeChunks([(0, 10)]))
        // The prompt is dropped both whole and as a trailing echo; a lone greeting is real speech and stays.
        XCTAssertEqual(result.paragraphs.map(\.text), ["Нормальная речь.", "Здравствуйте."])
    }

    // MARK: Diagnostics

    func testDebugDirGetsRawChunksAndDropReport() async throws {
        let json0 = Self.verbose([(0, 3, " Нормальная речь.", -0.2, 0.02, 1.3),
                                  (3, 6, " Субтитры сделал DimaTorzok", -0.9, 0.1, 1.0)])
        let json1 = Self.verbose([(1, 4, " Это тишина.", -1.4, 0.8, 1.0)])
        StubURLProtocol.handler = { req in .json(200, req.bodyString.contains("CHUNK-0-BYTES") ? json0 : json1) }
        let debug = dir.appendingPathComponent("debug")
        var timing = GroqProvider.Timing()
        timing.sleep = { _ in }
        let p = GroqProvider(session: StubURLProtocol.makeSession(), endpoint: GroqProvider.transcriptionsURL,
                             timing: timing, debugDir: debug)
        _ = try await run(p, chunks: try makeChunks([(0, 600), (600, 600)]))

        XCTAssertEqual(try String(contentsOf: debug.appendingPathComponent("chunk_000.json"), encoding: .utf8), json0)
        XCTAssertEqual(try String(contentsOf: debug.appendingPathComponent("chunk_001.json"), encoding: .utf8), json1)
        let report = try String(contentsOf: debug.appendingPathComponent("dropped_segments.txt"), encoding: .utf8)
        XCTAssertTrue(report.contains("segments from Groq: 3; kept: 1; removed or collapsed: 2"))
        XCTAssertTrue(report.contains("[known hallucination phrase] 3.00-6.00 no_speech_prob=0.100 avg_logprob=-0.900 compression_ratio=1.000 | Субтитры сделал DimaTorzok"))
        XCTAssertTrue(report.contains("[no_speech_prob > 0.6 and avg_logprob < -1.0] 601.00-604.00"))
    }

    func testNoDebugFilesWithoutDebugDir() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)])) }
        _ = try await run(provider(), chunks: try makeChunks([(0, 10)]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("debug").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("dropped_segments.txt").path))
    }

    // MARK: Usage limits

    /// Rate-limit headers in the format Groq returns.
    static let usageHeaders = [
        "x-ratelimit-limit-audio-seconds": "7200",
        "x-ratelimit-remaining-audio-seconds": "4735",
        "x-ratelimit-reset-audio-seconds": "20m32.5s",
        "x-ratelimit-limit-requests": "2000",
        "x-ratelimit-remaining-requests": "1999",
        "x-ratelimit-reset-requests": "43.2s",
    ]

    func testSnapshotParsing() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let http = HTTPURLResponse(url: GroqProvider.transcriptionsURL, statusCode: 200, httpVersion: nil, headerFields: Self.usageHeaders)!
        let snap = GroqProvider.rateLimitSnapshot(from: http, now: now)
        XCTAssertEqual(snap, RateLimitSnapshot(provider: .groq,
                                               audioSecondsLimit: 7200, audioSecondsRemaining: 4735,
                                               audioSecondsResetAt: now.addingTimeInterval(1232.5),
                                               requestsLimit: 2000, requestsRemaining: 1999,
                                               requestsResetAt: now.addingTimeInterval(43.2), capturedAt: now))
        let bare = HTTPURLResponse(url: GroqProvider.transcriptionsURL, statusCode: 200, httpVersion: nil, headerFields: [:])!
        XCTAssertNil(GroqProvider.rateLimitSnapshot(from: bare, now: now))
    }

    func testUsageReportedAfterEveryResponseIncluding429() async throws {
        let calls = Locked(0)
        StubURLProtocol.handler = { _ in
            let n = calls.with { $0 += 1; return $0 }
            if n == 1 {
                var h = Self.usageHeaders
                h["x-ratelimit-remaining-audio-seconds"] = "0"; h["retry-after"] = "3"
                return .json(429, #"{"error": {"message": "limit"}}"#, headers: h)
            }
            return .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)]), headers: Self.usageHeaders)
        }
        let phases = Locked<[ProviderPhase]>([])
        _ = try await run(provider(), chunks: try makeChunks([(0, 10)]), phases: phases)
        let snapshots = phases.current.compactMap { phase -> RateLimitSnapshot? in
            if case .usage(let s) = phase { return s } else { return nil }
        }
        XCTAssertEqual(snapshots.map(\.audioSecondsRemaining), [0, 4735])
        XCTAssertTrue(snapshots.allSatisfy { $0.provider == .groq && $0.audioSecondsLimit == 7200 })
    }

    func testCheckUsageSendsSilentWAVAndReturnsSnapshot() async throws {
        StubURLProtocol.handler = { _ in .json(200, #"{"text": ""}"#, headers: Self.usageHeaders) }
        let snap = try await provider().checkUsage(apiKey: "gsk_test")
        XCTAssertEqual(snap?.audioSecondsRemaining, 4735)
        XCTAssertEqual(snap?.requestsRemaining, 1999)

        let req = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(req.header("Authorization"), "Bearer gsk_test")
        let body = req.bodyString
        XCTAssertTrue(body.contains("name=\"model\"\r\n\r\nwhisper-large-v3\r\n"))
        XCTAssertTrue(body.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        XCTAssertTrue(body.contains("filename=\"silence.wav\""))
        // WAV inside the body: RIFF/WAVE, 44-byte header + 32000 bytes of silence.
        let data = req.body
        let riff = try XCTUnwrap(data.range(of: Data("RIFF".utf8)))
        let wav = data[riff.lowerBound...]
        XCTAssertEqual(String(decoding: wav.dropFirst(8).prefix(4), as: UTF8.self), "WAVE")
        func le32(_ offset: Int) -> Int {
            wav.dropFirst(offset).prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        }
        XCTAssertEqual(le32(4), 36 + 32000)
        XCTAssertEqual(le32(24), 16000)               // sample rate
        XCTAssertEqual(String(decoding: wav.dropFirst(36).prefix(4), as: UTF8.self), "data")
        XCTAssertEqual(le32(40), 32000)
        XCTAssertTrue(wav.dropFirst(44).prefix(32000).allSatisfy { $0 == 0 })
        XCTAssertEqual(GroqProvider.silentWAV().count, 32044)
    }

    func testCheckUsage401() async {
        StubURLProtocol.handler = { _ in .json(401, #"{"error": {"message": "Invalid API Key"}}"#) }
        do { _ = try await provider().checkUsage(apiKey: "bad"); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .invalidAPIKey(.groq)) }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testCheckUsageOn429ReturnsSnapshot() async throws {
        var h = Self.usageHeaders; h["x-ratelimit-remaining-audio-seconds"] = "0"
        StubURLProtocol.handler = { _ in .json(429, #"{"error": {"message": "limit"}}"#, headers: h) }
        let snap = try await provider().checkUsage(apiKey: "k")
        XCTAssertEqual(snap?.audioSecondsRemaining, 0)
    }

    func testAssemblyAIHasNoUsageCheck() async throws {
        let p = AssemblyAIProvider(session: StubURLProtocol.makeSession())
        let snap = try await p.checkUsage(apiKey: "k")
        XCTAssertNil(snap)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    // MARK: Hole repair

    /// Fixture: one 0-600 s chunk with a hole at 5-25 s (empty text). A repair request is recognised by "CLIP-" in its body.
    private func holeFixture(repair: @escaping @Sendable () -> String) throws -> [AudioChunk] {
        let main = Self.verbose([(0, 5, " Начало.", -0.2, 0.01, 1.3), (5, 25, "", -0.3, 0.02, 0.5), (25, 30, " Конец.", -0.2, 0.01, 1.3)])
        StubURLProtocol.handler = { req in .json(200, req.bodyString.contains("CLIP-") ? repair() : main) }
        return try makeChunks([(0, 600)])
    }

    func testHoleIsRepairedWithMidpointRule() async throws {
        // Clip = [4, 26]. The first and last segments are margin that neighbours already cover: their midpoints fall outside the hole.
        let chunks = try holeFixture { Self.verbose([
            (0.0, 0.8, " Начало.", -0.2, 0.01, 1.3),                 // 4.0-4.8, midpoint 4.4 < 4.5: not taken
            (1.0, 10.0, " Восстановлено раз.", -0.2, 0.01, 1.3),
            (10.5, 20.5, " Восстановлено два.", -0.2, 0.01, 1.3),
            (21.2, 22.0, " Конец.", -0.2, 0.01, 1.3),                // 25.2-26.0, midpoint 25.6 > 25.5: not taken
        ]) }
        let preparer = FakePreparer(chunks: chunks)
        let phases = Locked<[ProviderPhase]>([])
        let result = try await run(provider(), chunks: chunks, phases: phases, preparer: preparer)

        XCTAssertEqual(preparer.extracted.current.count, 1)
        XCTAssertEqual(preparer.extracted.current[0].0, 4)
        XCTAssertEqual(preparer.extracted.current[0].1, 26)
        // "Начало." and "Конец." are not duplicated; the hole text sits between them. No gaps > 2 s, so one paragraph.
        XCTAssertEqual(result.paragraphs.map(\.text), ["Начало. Восстановлено раз. Восстановлено два. Конец."])
        // Progress: 1 chunk + 1 clip; reaches 100% only at the very end and never decreases.
        let fractions = phases.current.compactMap { p -> Double? in if case .processing(let f) = p { return f } else { return nil } }
        XCTAssertEqual(fractions.last, 1.0)
        XCTAssertEqual(fractions.filter { $0 >= 1.0 }.count, 1)
        XCTAssertEqual(fractions, fractions.sorted())
        // The repair request uses the same settings.
        let repairReq = StubURLProtocol.requests.last!.bodyString
        XCTAssertTrue(repairReq.contains("name=\"model\"\r\n\r\nwhisper-large-v3\r\n"))
        XCTAssertTrue(repairReq.contains("name=\"prompt\""))
    }

    func testHoleWithEmptyRepairIsDropped() async throws {
        let chunks = try holeFixture { Self.verbose([(1.0, 10.0, "", -0.2, 0.01, 1.3)]) }
        let result = try await run(provider(), chunks: chunks)
        // The hole is dropped; the resulting 20 s gap yields two paragraphs.
        XCTAssertEqual(result.paragraphs.map(\.text), ["Начало.", "Конец."])
    }

    func testRepairFailureIsNotFatal() async throws {
        let chunks = try holeFixture { "" }
        let result = try await run(provider(), chunks: chunks, preparer: FakePreparer(chunks: chunks, extractError: TranscriberError.audioProcessingFailed("нет")))
        XCTAssertEqual(result.paragraphs.map(\.text), ["Начало.", "Конец."])
    }

    func testRepairDisabledByFlag() async throws {
        let saved = GroqProvider.repairEmptySegments
        defer { GroqProvider.repairEmptySegments = saved }
        GroqProvider.repairEmptySegments = false
        let chunks = try holeFixture { XCTFail("repair must not be requested"); return "" }
        let preparer = FakePreparer(chunks: chunks)
        _ = try await run(provider(), chunks: chunks, preparer: preparer)
        XCTAssertTrue(preparer.extracted.current.isEmpty)
    }

    func testNoHolesMeansNoRepairAndProgressReachesOne() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)])) }
        let chunks = try makeChunks([(0, 10), (10, 10)])
        let preparer = FakePreparer(chunks: chunks)
        let phases = Locked<[ProviderPhase]>([])
        _ = try await run(provider(), chunks: chunks, phases: phases, preparer: preparer)
        XCTAssertTrue(preparer.extracted.current.isEmpty)
        let fractions = phases.current.compactMap { p -> Double? in if case .processing(let f) = p { return f } else { return nil } }
        XCTAssertEqual(fractions.last, 1.0)
        XCTAssertEqual(fractions.filter { $0 >= 1.0 }.count, 1)
    }

    func testRepairDebugFiles() async throws {
        let repairJSON = Self.verbose([(1.0, 10.0, " Восстановлено.", -0.2, 0.01, 1.3)])
        let chunks = try holeFixture { repairJSON }
        let debug = dir.appendingPathComponent("debug")
        var timing = GroqProvider.Timing()
        timing.sleep = { _ in }
        let p = GroqProvider(session: StubURLProtocol.makeSession(), endpoint: GroqProvider.transcriptionsURL, timing: timing, debugDir: debug)
        _ = try await run(p, chunks: chunks)
        XCTAssertEqual(try String(contentsOf: debug.appendingPathComponent("repair_000.json"), encoding: .utf8), repairJSON)
        let report = try String(contentsOf: debug.appendingPathComponent("repairs.txt"), encoding: .utf8)
        XCTAssertTrue(report.contains("hole 5.00-25.00 (20.0 s, 1 segments) -> recovered 14 chars in 1 segments"), report)
    }

    // MARK: Rate-limit waiting: sleep slices, total budget, indicator

    func testSleepsInSlicesAndRetries() async throws {
        let calls = Locked(0)
        StubURLProtocol.handler = { _ in
            let n = calls.with { $0 += 1; return $0 }
            // No retry-after; the nearest reset is 100 s, while the audio header reports 1 h until full recovery.
            if n <= 2 { return .json(429, #"{"error": {"message": "limit"}}"#, headers: ["x-ratelimit-reset-audio-seconds": "1h", "x-ratelimit-reset-requests": "100s"]) }
            return .json(200, Self.verbose([(0, 3, " Ок.", -0.2, 0.01, 1.2)]))
        }
        let sleeps = Locked<[TimeInterval]>([])
        let phases = Locked<[ProviderPhase]>([])
        let result = try await run(provider(sleeps: sleeps), chunks: try makeChunks([(0, 10)]), phases: phases)
        XCTAssertEqual(result.paragraphs.map(\.text), ["Ок."])
        XCTAssertEqual(sleeps.current, [45, 45])    // in 45 s slices rather than one 100 s sleep
        // The indicator shows an accurate estimate: ~100 s left, not 45.
        let untils = phases.current.compactMap { p -> Date? in if case .waitingRateLimit(let u) = p { return u } else { return nil } }
        XCTAssertFalse(untils.isEmpty)
        XCTAssertEqual(untils[0].timeIntervalSinceNow, 100, accuracy: 5)
        XCTAssertEqual(phases.current.last, .processing(1.0))   // back to "processing" after the wait
    }

    func testTotalWaitBudgetThenQuotaError() async throws {
        let clock = Locked(Date(timeIntervalSince1970: 0))
        let sleeps = Locked<[TimeInterval]>([])
        StubURLProtocol.handler = { _ in .json(429, #"{"error": {"message": "limit"}}"#, headers: ["x-ratelimit-reset-audio-seconds": "40m"]) }
        var timing = GroqProvider.Timing()
        timing.retryBaseDelay = 0
        timing.rateLimitMargin = 0
        timing.now = { clock.current }
        timing.sleep = { s in sleeps.with { $0.append(s) }; clock.with { $0 = $0.addingTimeInterval(s) } }
        let p = GroqProvider(session: StubURLProtocol.makeSession(), endpoint: GroqProvider.transcriptionsURL, timing: timing)
        do { _ = try await run(p, chunks: try makeChunks([(0, 10)])); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .quotaExceeded(.groq, GroqProvider.waitBudgetMessage)) }
        XCTAssertEqual(sleeps.current.count, 40)   // 40 x 45 s = 30 minutes
        XCTAssertEqual(sleeps.current.reduce(0, +), 1800)
    }

    func testWaitBudgetIsSharedWallClockNotPerChunk() {
        let clock = Locked(Date(timeIntervalSince1970: 1000))
        let tracker = ChunkProgress(total: 3, report: { _ in }, now: { clock.current })
        tracker.beginWaiting(); tracker.beginWaiting()           // two chunks wait at the same time
        clock.with { $0 = $0.addingTimeInterval(60) }
        XCTAssertEqual(tracker.totalWaited(now: clock.current), 60, accuracy: 1e-9)   // not 120
        tracker.endWaiting()
        clock.with { $0 = $0.addingTimeInterval(30) }
        XCTAssertEqual(tracker.totalWaited(now: clock.current), 90, accuracy: 1e-9)
        tracker.endWaiting()
        clock.with { $0 = $0.addingTimeInterval(500) }            // nobody is waiting, so time does not accumulate
        XCTAssertEqual(tracker.totalWaited(now: clock.current), 90, accuracy: 1e-9)
    }

    func testWaitingStatusIsNotHiddenByOtherChunksProgress() {
        let phases = Locked<[ProviderPhase]>([])
        let tracker = ChunkProgress(total: 4, report: { p in phases.with { $0.append(p) } })
        tracker.beginWaiting()
        let until = Date(timeIntervalSince1970: 5000)
        tracker.setWaitingUntil(until)
        tracker.chunkFinished()                 // another chunk finished while this one is waiting
        tracker.reportProcessing()
        XCTAssertEqual(phases.current.last, .waitingRateLimit(until: until))
        XCTAssertFalse(phases.current.contains { if case .processing = $0 { return true } else { return false } })
        tracker.endWaiting()                    // nobody waiting: back to "processing"
        XCTAssertEqual(phases.current.last, .processing(0.25))
    }
}
