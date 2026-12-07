import XCTest
import Core
@testable import Providers

final class DeepgramProviderTests: XCTestCase {
    var dir: URL!
    var audio: PreparedAudio!

    override func setUpWithError() throws {
        pinAppLanguage(.ru)   // these tests assert the Russian error texts
        StubURLProtocol.reset()
        dir = try makeTempDir()
        audio = PreparedAudio(url: try makeAudioFile(in: dir), duration: 120, energy: [], energyStep: 0.1)
    }

    override func tearDown() {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: dir)
    }

    private func provider(sleeps: Locked<[TimeInterval]> = Locked([]), debugDir: URL? = nil) -> DeepgramProvider {
        var timing = DeepgramProvider.Timing()
        timing.retryBaseDelay = 0
        timing.sleep = { s in sleeps.with { $0.append(s) } }
        return DeepgramProvider(session: StubURLProtocol.makeSession(), baseURL: DeepgramProvider.euBaseURL,
                                timing: timing, debugDir: debugDir)
    }

    private func run(_ p: DeepgramProvider, options: TranscriptionOptions = TranscriptionOptions(),
                     phases: Locked<[ProviderPhase]> = Locked([])) async throws -> Transcript {
        try await p.transcribe(audio: audio, options: options, apiKey: "KEY", workDir: dir,
                               preparer: FakePreparer(chunks: [])) { phase in phases.with { $0.append(phase) } }
    }

    // MARK: Synthetic responses (real structure, made-up text)

    static func response(paragraphs: [(speaker: Int?, start: Double, end: Double, sentences: [String])],
                         transcript: String = "Полный текст.", detected: String? = nil, includeParagraphs: Bool = true) -> String {
        let paras = paragraphs.map { p -> String in
            let sentences = p.sentences.enumerated().map { i, t in
                #"{"text": "\#(t)", "start": \#(p.start + Double(i)), "end": \#(p.start + Double(i) + 0.9)}"#
            }.joined(separator: ",")
            let speaker = p.speaker.map { #""speaker": \#($0),"# } ?? ""
            return #"{"sentences": [\#(sentences)], \#(speaker) "num_words": 5, "start": \#(p.start), "end": \#(p.end)}"#
        }.joined(separator: ",")
        let paragraphsJSON = includeParagraphs ? #", "paragraphs": {"transcript": "x", "paragraphs": [\#(paras)]}"# : ""
        let lang = detected.map { #""detected_language": "\#($0)","# } ?? ""
        return #"""
        {"metadata": {"request_id": "req-1", "duration": 120.5, "channels": 1, "models": ["m"]},
         "results": {"channels": [{\#(lang) "alternatives": [{"transcript": "\#(transcript)", "confidence": 0.99,
           "words": [{"word": "полный", "punctuated_word": "Полный", "start": 1.0, "end": 1.5, "confidence": 0.9, "speaker": 0, "speaker_confidence": 0.8},
                     {"word": "текст", "punctuated_word": "текст.", "start": 1.6, "end": 2.2, "confidence": 0.9, "speaker": 0, "speaker_confidence": 0.8}]\#(paragraphsJSON)}]}]}}
        """#
    }

    private func query(_ req: RecordedRequest) -> [String] {
        (req.url.query ?? "").split(separator: "&").map(String.init)
    }

    // MARK: Request

    func testRequestShape() async throws {
        let body = Self.response(paragraphs: [(nil, 1, 5, ["Привет, это первый абзац.", "Вторая фраза."]), (nil, 6, 9, ["А это второй."])])
        StubURLProtocol.handler = { _ in .json(200, body) }
        let phases = Locked<[ProviderPhase]>([])
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, language: .russian), phases: phases)

        let req = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.url.host, "api.eu.deepgram.com")
        XCTAssertEqual(req.url.path, "/v1/listen")
        XCTAssertEqual(req.header("Authorization"), "Token KEY")
        XCTAssertEqual(req.header("Content-Type"), "audio/mp4")
        XCTAssertEqual(req.body.count, 2048)
        XCTAssertEqual(query(req), ["model=nova-3", "punctuate=true", "paragraphs=true", "numerals=false",
                                    "language=ru"])

        XCTAssertEqual(result.paragraphs, [
            TranscriptParagraph(start: 1, end: 5, text: "Привет, это первый абзац. Вторая фраза."),
            TranscriptParagraph(start: 6, end: 9, text: "А это второй."),
        ])
        XCTAssertEqual(result.language, "ru")
        XCTAssertTrue(phases.current.contains(.uploading(1)))
        XCTAssertEqual(phases.current.last, .processing(nil))
        XCTAssertEqual(phases.current.first, .uploading(0))
    }

    func testRequestTimeoutIsTwentyMinutes() {
        let url = DeepgramProvider.listenURL(baseURL: DeepgramProvider.usBaseURL, options: TranscriptionOptions())
        XCTAssertEqual(url.host, "api.deepgram.com")
        XCTAssertEqual(DeepgramProvider.requestTimeout, 1200)
        XCTAssertEqual(DeepgramProvider.euBaseURL.absoluteString, "https://api.eu.deepgram.com")
    }

    func testOptOutIsOffByDefaultAndCanBeSwitchedOn() async throws {
        let saved = DeepgramProvider.optOutOfModelImprovement
        defer { DeepgramProvider.optOutOfModelImprovement = saved }
        XCTAssertFalse(DeepgramProvider.optOutOfModelImprovement)
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [])) }
        _ = try await run(provider())
        XCTAssertFalse(StubURLProtocol.requests[0].url.absoluteString.contains("mip_opt_out"))

        DeepgramProvider.optOutOfModelImprovement = true
        _ = try await run(provider())
        XCTAssertTrue(query(StubURLProtocol.requests[1]).contains("mip_opt_out=true"))
        XCTAssertTrue(query(StubURLProtocol.requests[1]).contains("language=ru"))
    }

    func testAutoLanguageUsesDetection() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [(nil, 0, 2, ["Hello there."])], detected: "en")) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, language: .auto))
        let q = query(StubURLProtocol.requests[0])
        XCTAssertTrue(q.contains("detect_language=true"))
        XCTAssertFalse(q.contains { $0.hasPrefix("language=") })
        XCTAssertEqual(result.language, "en")
    }

    func testSpeakersUseDiarizeModelOnly() async throws {
        let body = Self.response(paragraphs: [(0, 1, 3, ["Привет."]), (1, 4, 6, ["Здравствуйте."]), (0, 7, 8, ["Как дела?"])])
        StubURLProtocol.handler = { _ in .json(200, body) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, speakers: true, expectedSpeakers: 2))
        let q = query(StubURLProtocol.requests[0])
        XCTAssertTrue(q.contains("diarize_model=v2"))
        XCTAssertFalse(q.contains { $0.hasPrefix("diarize=") })
        XCTAssertFalse(q.contains { $0.contains("speakers") || $0.contains("num_") })   // Deepgram has no speaker-count parameter
        XCTAssertEqual(result.paragraphs.map(\.speaker), ["A", "B", "A"])
        let text = TranscriptFormatter.render(result, options: TranscriptionOptions(provider: .deepgram, speakers: true), language: .ru)
        XCTAssertTrue(text.hasPrefix("Спикер A: Привет."))
        XCTAssertTrue(text.contains("Спикер B: Здравствуйте."))
    }

    func testNoDiarizationParamsAndNoLabelsWhenSpeakersOff() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [(0, 1, 3, ["Привет."])])) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, speakers: false))
        XCTAssertFalse(StubURLProtocol.requests[0].url.absoluteString.contains("diariz"))
        XCTAssertNil(result.paragraphs[0].speaker)
    }

    func testSpeakerLabels() {
        XCTAssertEqual(DeepgramProvider.speakerLabel(0), "A")
        XCTAssertEqual(DeepgramProvider.speakerLabel(1), "B")
        XCTAssertEqual(DeepgramProvider.speakerLabel(25), "Z")
        XCTAssertEqual(DeepgramProvider.speakerLabel(26), "A1")
    }

    func testKeytermsAreTrimmedEncodedAndLimited() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [])) }
        let terms = ["  Acme ", "", "AT&T", "Иван Петров", "   "]
        _ = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, keyterms: terms))
        let q = query(StubURLProtocol.requests[0]).filter { $0.hasPrefix("keyterm=") }
        XCTAssertEqual(q, ["keyterm=Acme", "keyterm=AT%26T",
                           "keyterm=%D0%98%D0%B2%D0%B0%D0%BD%20%D0%9F%D0%B5%D1%82%D1%80%D0%BE%D0%B2"])

        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [])) }
        let many = (0..<80).map { "term\($0)" }
        _ = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, keyterms: many))
        XCTAssertEqual(query(StubURLProtocol.requests[0]).filter { $0.hasPrefix("keyterm=") }.count, 50)
    }

    func testNoKeytermParamWhenEmpty() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [])) }
        _ = try await run(provider())
        XCTAssertFalse(StubURLProtocol.requests[0].url.absoluteString.contains("keyterm"))
    }

    // MARK: Response parsing

    func testHugeParagraphIsSplit() async throws {
        let sentence = (0..<9).map { _ in "слово" }.joined(separator: " ") + " слово."
        let sentences = Array(repeating: sentence, count: 60)   // ~3500 characters
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [(0, 10, 310, sentences)])) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, speakers: true))
        XCTAssertGreaterThanOrEqual(result.paragraphs.count, 3)
        XCTAssertTrue(result.paragraphs.allSatisfy { $0.text.count <= ParagraphSplitter.hardLength && $0.speaker == "A" })
        XCTAssertEqual(result.paragraphs.first?.start ?? -1, 10, accuracy: 1e-6)
        XCTAssertEqual(result.paragraphs.last?.end ?? -1, 310, accuracy: 1e-6)
    }

    func testMissingParagraphsFallBackToTranscript() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [], transcript: "Просто текст без абзацев.", includeParagraphs: false)) }
        let result = try await run(provider())
        XCTAssertEqual(result.paragraphs.count, 1)
        XCTAssertEqual(result.paragraphs[0].text, "Просто текст без абзацев.")
        XCTAssertEqual(result.paragraphs[0].start, 1.0, accuracy: 1e-9)
        XCTAssertEqual(result.paragraphs[0].end, 2.2, accuracy: 1e-9)
    }

    func testHugeFallbackTranscriptIsSplit() async throws {
        let text = (0..<500).map { ($0 + 1) % 10 == 0 ? "слово." : "слово" }.joined(separator: " ")
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [], transcript: text, includeParagraphs: false)) }
        let result = try await run(provider())
        XCTAssertGreaterThanOrEqual(result.paragraphs.count, 3)
        XCTAssertTrue(result.paragraphs.allSatisfy { $0.text.count <= ParagraphSplitter.hardLength })
    }

    func testEmptyResultGivesNoParagraphs() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [], transcript: "", includeParagraphs: false)) }
        let result = try await run(provider())
        XCTAssertTrue(result.paragraphs.isEmpty)
    }

    func testRussianCleanupApplied() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [(nil, 0, 5, ["Okay,, давайте  начнём .", "OK."])])) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, language: .russian))
        XCTAssertEqual(result.paragraphs[0].text, "Okay, давайте начнём. OK.")
    }

    func testCleanupNotAppliedForEnglish() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [(nil, 0, 5, ["Okay, let's go."])])) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, language: .english))
        XCTAssertEqual(result.paragraphs[0].text, "Okay, let's go.")
    }

    func testCleanupAppliedForAutoWhenDetectedRussian() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [(nil, 0, 5, ["Ну,, поехали."])], detected: "ru")) }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .deepgram, language: .auto))
        XCTAssertEqual(result.paragraphs[0].text, "Ну, поехали.")
    }

    // MARK: Errors

    private func failure(_ status: Int, _ body: String, file: StaticString = #filePath, line: UInt = #line) async -> TranscriberError? {
        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in .json(status, body) }
        do { _ = try await run(provider()); XCTFail("expected error", file: file, line: line); return nil }
        catch { return error as? TranscriberError }
    }

    func testAuthErrors() async {
        let e401 = await failure(401, #"{"err_code": "INVALID_AUTH", "err_msg": "Invalid credentials."}"#)
        XCTAssertEqual(e401, .invalidAPIKey(.deepgram))
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        let e403 = await failure(403, #"{"err_code": "INSUFFICIENT_PERMISSIONS", "err_msg": "Project does not have access."}"#)
        XCTAssertEqual(e403, .invalidAPIKey(.deepgram))
    }

    func testQuotaErrors() async {
        let e402 = await failure(402, #"{"err_msg": "Payment required"}"#)
        XCTAssertEqual(e402, .quotaExceeded(.deepgram, "закончились деньги на счёте Deepgram"))
        let e400 = await failure(400, #"{"err_code": "INSUFFICIENT_CREDITS", "err_msg": "Insufficient funds to process this request."}"#)
        XCTAssertEqual(e400, .quotaExceeded(.deepgram, "закончились деньги на счёте Deepgram"))
        let e403 = await failure(403, #"{"err_msg": "Your balance is too low: insufficient balance"}"#)
        XCTAssertEqual(e403, .quotaExceeded(.deepgram, "закончились деньги на счёте Deepgram"))
    }

    func testTooLargeAndBadRequest() async {
        let e413 = await failure(413, "Payload Too Large")
        XCTAssertEqual(e413, .server(.deepgram, "файл слишком большой"))
        let e400 = await failure(400, #"{"err_code": "Bad Request", "err_msg": "Bad Request: failed to process audio: corrupt or unsupported data"}"#)
        XCTAssertEqual(e400, .server(.deepgram, "Bad Request: failed to process audio: corrupt or unsupported data"))
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testRetriesServerErrorThenSucceeds() async throws {
        let calls = Locked(0)
        StubURLProtocol.handler = { _ in
            let n = calls.with { $0 += 1; return $0 }
            return n < 3 ? .json(503, #"{"err_msg": "unavailable"}"#) : .json(200, Self.response(paragraphs: [(nil, 0, 1, ["Готово."])]))
        }
        let sleeps = Locked<[TimeInterval]>([])
        let result = try await run(provider(sleeps: sleeps))
        XCTAssertEqual(result.paragraphs.map(\.text), ["Готово."])
        XCTAssertEqual(calls.current, 3)
        XCTAssertEqual(sleeps.current.count, 2)
    }

    func testRateLimitRetriesAndGivesUpAfterThree() async {
        StubURLProtocol.handler = { _ in .json(429, #"{"err_msg": "too many"}"#) }
        do { _ = try await run(provider()); XCTFail() }
        catch let error as TranscriberError {
            guard case .server(.deepgram, _) = error else { return XCTFail("got \(error)") }
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
    }

    func testNetworkErrorAfterRetries() async {
        StubURLProtocol.handler = { _ in .fail(.notConnectedToInternet) }
        do { _ = try await run(provider()); XCTFail() }
        catch let error as TranscriberError {
            guard case .network = error else { return XCTFail("got \(error)") }
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
    }

    func testCancellationMapsToCancelled() async {
        StubURLProtocol.handler = { _ in .fail(.networkConnectionLost) }
        var timing = DeepgramProvider.Timing()
        timing.sleep = { _ in try await Task.sleep(nanoseconds: 5_000_000_000) }
        let p = DeepgramProvider(session: StubURLProtocol.makeSession(), baseURL: DeepgramProvider.euBaseURL, timing: timing)
        let task = Task { try await self.run(p) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancel") }
        catch { XCTAssertEqual(error as? TranscriberError, .cancelled) }
    }

    // MARK: Debugging

    func testDebugDirReceivesRawResponse() async throws {
        let body = Self.response(paragraphs: [(nil, 0, 1, ["Привет."])])
        StubURLProtocol.handler = { _ in .json(200, body) }
        let debug = dir.appendingPathComponent("debug")
        _ = try await run(provider(debugDir: debug))
        let saved = try String(contentsOf: debug.appendingPathComponent("deepgram_response.json"), encoding: .utf8)
        XCTAssertEqual(saved, body)
    }

    func testNoDebugFilesWithoutDebugDir() async throws {
        StubURLProtocol.handler = { _ in .json(200, Self.response(paragraphs: [])) }
        _ = try await run(provider())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("debug").path))
    }

    // MARK: Balance

    func testBalanceSumsAmounts() async throws {
        StubURLProtocol.handler = { req in
            switch req.url.path {
            case "/v1/projects": return .json(200, #"{"projects": [{"project_id": "p-1", "name": "x"}, {"project_id": "p-2"}]}"#)
            case "/v1/projects/p-1/balances":
                return .json(200, #"{"balances": [{"balance_id": "b1", "amount": 150.25, "units": "usd", "purchase_order_id": "o"}, {"balance_id": "b2", "amount": 49.75, "units": "usd"}]}"#)
            default: return .json(404, "{}")
            }
        }
        let balance = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertEqual(balance?.amount ?? 0, 200, accuracy: 1e-9)
        XCTAssertEqual(balance?.units, "usd")
        XCTAssertEqual(balance?.provider, .deepgram)
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["GET", "GET"])
        XCTAssertEqual(StubURLProtocol.requests[0].header("Authorization"), "Token KEY")
        XCTAssertEqual(StubURLProtocol.requests[0].url.host, "api.deepgram.com")
    }

    func testBalanceReturnsNilWithoutBillingPermission() async throws {
        StubURLProtocol.handler = { req in
            switch req.url.path {
            case "/v1/projects": return .json(200, #"{"projects": [{"project_id": "p-1"}]}"#)
            default: return .json(403, #"{"category": "INSUFFICIENT_PERMISSIONS", "message": "Missing scope billing:read", "details": "x"}"#)
            }
        }
        let balance = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertNil(balance)
        // 403 at the first step also gives nil
        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in .json(403, #"{"category": "INSUFFICIENT_PERMISSIONS"}"#) }
        let again = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertNil(again)
    }

    func testBalanceInvalidKeyThrows() async {
        StubURLProtocol.handler = { _ in .json(401, #"{"err_msg": "bad"}"#) }
        do { _ = try await provider().checkBalance(apiKey: "KEY"); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .invalidAPIKey(.deepgram)) }
    }

    func testBalanceOtherFailuresGiveNil() async throws {
        StubURLProtocol.handler = { _ in .json(500, "oops") }
        let a = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertNil(a)
        StubURLProtocol.handler = { _ in .fail(.notConnectedToInternet) }
        let b = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertNil(b)
        StubURLProtocol.handler = { _ in .json(200, #"{"projects": []}"#) }
        let c = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertNil(c)
        StubURLProtocol.handler = { _ in .json(200, "not json") }
        let d = try await provider().checkBalance(apiKey: "KEY")
        XCTAssertNil(d)
    }
}
