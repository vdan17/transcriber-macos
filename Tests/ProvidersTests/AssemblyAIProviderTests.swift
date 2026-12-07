import XCTest
import Core
@testable import Providers

final class AssemblyAIProviderTests: XCTestCase {
    var dir: URL!
    var audio: PreparedAudio!

    override func setUpWithError() throws {
        StubURLProtocol.reset()
        dir = try makeTempDir()
        audio = PreparedAudio(url: try makeAudioFile(in: dir), duration: 120, energy: [], energyStep: 0.1)
    }

    override func tearDown() {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: dir)
    }

    private func provider(now: @escaping @Sendable () -> Date = { Date() }) -> AssemblyAIProvider {
        var timing = AssemblyAIProvider.Timing()
        timing.sleep = { _ in }
        timing.retryBaseDelay = 0
        timing.now = now
        return AssemblyAIProvider(session: StubURLProtocol.makeSession(),
                                  baseURL: URL(string: "https://api.assemblyai.com")!, timing: timing)
    }

    private func run(_ p: AssemblyAIProvider, options: TranscriptionOptions,
                     phases: Locked<[ProviderPhase]> = Locked([])) async throws -> Transcript {
        try await p.transcribe(audio: audio, options: options, apiKey: "KEY", workDir: dir,
                               preparer: FakePreparer(chunks: [])) { phase in phases.with { $0.append(phase) } }
    }

    // Representative responses, abbreviated from the AssemblyAI documentation.
    static let uploadJSON = #"{"upload_url": "https://cdn.assemblyai.com/upload/abc-123"}"#
    static let queuedJSON = #"{"id": "tr_1", "status": "queued", "language_code": "ru", "audio_url": "https://cdn.assemblyai.com/upload/abc-123"}"#
    static let processingJSON = #"{"id": "tr_1", "status": "processing", "language_code": "ru"}"#
    static let completedJSON = #"""
    {"id": "tr_1", "status": "completed", "language_code": "ru", "text": "Привет. Как дела?",
     "audio_duration": 120, "error": null,
     "utterances": [
       {"speaker": "A", "text": "Привет.", "start": 1000, "end": 2500, "confidence": 0.95, "words": []},
       {"speaker": "B", "text": "Как дела?", "start": 3000, "end": 61000, "confidence": 0.93, "words": []}
     ]}
    """#
    static let completedNoUtterancesJSON = #"{"id": "tr_1", "status": "completed", "language_code": "ru", "text": "Привет. Как дела?", "utterances": null}"#
    static let paragraphsJSON = #"""
    {"id": "tr_1", "confidence": 0.94, "audio_duration": 120,
     "paragraphs": [
       {"text": "Привет, это первый абзац.", "start": 500, "end": 4200, "confidence": 0.95, "words": []},
       {"text": "А это второй.", "start": 5000, "end": 9000, "confidence": 0.93, "words": []}
     ]}
    """#

    func testFullFlowWithParagraphs() async throws {
        let polls = Locked(0)
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"):
                let n = polls.with { $0 += 1; return $0 }
                return .json(200, n == 1 ? Self.queuedJSON : n == 2 ? Self.processingJSON : Self.completedNoUtterancesJSON)
            case ("GET", "/v2/transcript/tr_1/paragraphs"): return .json(200, Self.paragraphsJSON)
            default: return .json(404, #"{"error": "not found"}"#)
            }
        }
        let phases = Locked<[ProviderPhase]>([])
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, language: .russian, speakers: false), phases: phases)

        XCTAssertEqual(result.paragraphs.count, 2)
        XCTAssertEqual(result.paragraphs[0], TranscriptParagraph(start: 0.5, end: 4.2, text: "Привет, это первый абзац."))
        XCTAssertEqual(result.paragraphs[1].start, 5.0)
        XCTAssertEqual(result.language, "ru")
        XCTAssertEqual(polls.current, 3)

        let reqs = StubURLProtocol.requests
        XCTAssertEqual(reqs[0].url.path, "/v2/upload")
        XCTAssertEqual(reqs[0].header("Authorization"), "KEY")
        XCTAssertEqual(reqs[0].body.count, 2048)

        let create = try XCTUnwrap(reqs[1].json)
        XCTAssertEqual(create["audio_url"] as? String, "https://cdn.assemblyai.com/upload/abc-123")
        XCTAssertEqual(create["language_code"] as? String, "ru")
        XCTAssertEqual(create["speaker_labels"] as? Bool, false)
        XCTAssertEqual(create["punctuate"] as? Bool, true)
        XCTAssertEqual(create["format_text"] as? Bool, true)
        XCTAssertEqual(create["speech_models"] as? [String], ["assemblyai-stt-3-7", "universal-2"])
        XCTAssertEqual(AssemblyAIProvider.speechModels, ["assemblyai-stt-3-7", "universal-2"])
        XCTAssertEqual(create["disfluencies"] as? Bool, false)
        XCTAssertNil(create["keyterms_prompt"])
        XCTAssertNil(create["speakers_expected"])
        XCTAssertNil(create["language_detection"])

        XCTAssertTrue(phases.current.contains(.uploading(1)))
        XCTAssertTrue(phases.current.contains(.processing(nil)))
    }

    func testSpeakersPathUsesUtterances() async throws {
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, Self.completedJSON)
            default: return .json(404, #"{"error": "should not be called"}"#)
            }
        }
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, language: .russian, speakers: true))
        XCTAssertEqual(result.paragraphs, [
            TranscriptParagraph(start: 1.0, end: 2.5, text: "Привет.", speaker: "A"),
            TranscriptParagraph(start: 3.0, end: 61.0, text: "Как дела?", speaker: "B"),
        ])
        let create = try XCTUnwrap(StubURLProtocol.requests[1].json)
        XCTAssertEqual(create["speaker_labels"] as? Bool, true)
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url.path.hasSuffix("/paragraphs") })
    }

    // MARK: keyterms, speakers_expected, DELETE

    private func stubFullFlow(deleteStatus: Int = 200) {
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, Self.completedJSON)
            case ("GET", "/v2/transcript/tr_1/paragraphs"): return .json(200, Self.paragraphsJSON)
            case ("DELETE", "/v2/transcript/tr_1"): return .json(deleteStatus, #"{"id": "tr_1", "status": "completed"}"#)
            default: return .json(404, #"{"error": "not found"}"#)
            }
        }
    }

    func testKeytermsAndExpectedSpeakersAreSent() async throws {
        stubFullFlow()
        let terms = ["  Acme ", "", "ChatGPT", "   "]
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true, expectedSpeakers: 3, keyterms: terms))
        let create = try XCTUnwrap(StubURLProtocol.requests.first { $0.url.path == "/v2/transcript" && $0.method == "POST" }?.json)
        XCTAssertEqual(create["keyterms_prompt"] as? [String], ["Acme", "ChatGPT"])
        XCTAssertEqual(create["speakers_expected"] as? Int, 3)
        XCTAssertEqual(create["speaker_labels"] as? Bool, true)
    }

    func testExpectedSpeakersIgnoredWhenSpeakersOffOrCountMissing() async throws {
        stubFullFlow()
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: false, expectedSpeakers: 3))
        var create = try XCTUnwrap(StubURLProtocol.requests.first { $0.url.path == "/v2/transcript" && $0.method == "POST" }?.json)
        XCTAssertNil(create["speakers_expected"])

        StubURLProtocol.reset()
        stubFullFlow()
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true, expectedSpeakers: nil))
        create = try XCTUnwrap(StubURLProtocol.requests.first { $0.url.path == "/v2/transcript" && $0.method == "POST" }?.json)
        XCTAssertNil(create["speakers_expected"])
        XCTAssertEqual(create["speaker_labels"] as? Bool, true)
    }

    func testKeytermsLimitedTo100() async throws {
        stubFullFlow()
        let many = (0..<150).map { "term\($0)" }
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, keyterms: many))
        let create = try XCTUnwrap(StubURLProtocol.requests.first { $0.url.path == "/v2/transcript" && $0.method == "POST" }?.json)
        XCTAssertEqual((create["keyterms_prompt"] as? [String])?.count, 100)
    }

    func testTranscriptDeletedAfterFetch() async throws {
        stubFullFlow()
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true))
        XCTAssertEqual(result.paragraphs.count, 2)
        let last = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(last.method, "DELETE")
        XCTAssertEqual(last.url.path, "/v2/transcript/tr_1")
        XCTAssertEqual(last.header("Authorization"), "KEY")
        XCTAssertEqual(StubURLProtocol.requests.filter { $0.method == "DELETE" }.count, 1)
    }

    func testDeleteAfterParagraphsFetchToo() async throws {
        let order = Locked<[String]>([])
        StubURLProtocol.handler = { req in
            order.with { $0.append("\(req.method) \(req.url.path)") }
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, Self.completedNoUtterancesJSON)
            case ("GET", "/v2/transcript/tr_1/paragraphs"): return .json(200, Self.paragraphsJSON)
            default: return .json(200, "{}")
            }
        }
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI))
        XCTAssertEqual(order.current.last, "DELETE /v2/transcript/tr_1")
        XCTAssertLessThan(order.current.firstIndex(of: "GET /v2/transcript/tr_1/paragraphs")!, order.current.firstIndex(of: "DELETE /v2/transcript/tr_1")!)
    }

    func testDeleteFailureDoesNotFailJob() async throws {
        stubFullFlow(deleteStatus: 500)
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true))
        XCTAssertEqual(result.paragraphs.count, 2)
        XCTAssertEqual(StubURLProtocol.requests.filter { $0.method == "DELETE" }.count, 1)   // no retries

        StubURLProtocol.reset()
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, Self.completedJSON)
            default: return .fail(.networkConnectionLost)
            }
        }
        let again = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true))
        XCTAssertEqual(again.paragraphs.count, 2)
    }

    func testDeleteSkippedWhenFlagOff() async throws {
        let saved = AssemblyAIProvider.deleteAfterFetch
        defer { AssemblyAIProvider.deleteAfterFetch = saved }
        AssemblyAIProvider.deleteAfterFetch = false
        stubFullFlow()
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true))
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.method == "DELETE" })
    }

    func testNoDeleteWhenJobFails() async {
        StubURLProtocol.handler = { req in
            switch req.url.path {
            case "/v2/upload": return .json(200, Self.uploadJSON)
            case "/v2/transcript": return .json(200, Self.queuedJSON)
            default: return .json(200, #"{"id": "tr_1", "status": "error", "error": "Audio file is corrupt"}"#)
            }
        }
        _ = try? await run(provider(), options: TranscriptionOptions())
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.method == "DELETE" })
    }

    func testAutoLanguageUsesDetection() async throws {
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, Self.completedNoUtterancesJSON)
            default: return .json(200, Self.paragraphsJSON)
            }
        }
        _ = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, language: .auto))
        let create = try XCTUnwrap(StubURLProtocol.requests[1].json)
        XCTAssertEqual(create["language_detection"] as? Bool, true)
        XCTAssertNil(create["language_code"])
    }

    func testErrorStatusMapsToServerError() async {
        StubURLProtocol.handler = { req in
            switch req.url.path {
            case "/v2/upload": return .json(200, Self.uploadJSON)
            case "/v2/transcript": return .json(200, Self.queuedJSON)
            default: return .json(200, #"{"id": "tr_1", "status": "error", "error": "Audio file is corrupt"}"#)
            }
        }
        do {
            _ = try await run(provider(), options: TranscriptionOptions())
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? TranscriberError, .server(.assemblyAI, "Audio file is corrupt"))
        }
    }

    func testInsufficientBalanceMapsToQuota() async {
        StubURLProtocol.handler = { req in
            req.url.path == "/v2/upload"
                ? .json(200, Self.uploadJSON)
                : .json(400, #"{"error": "Your account balance is insufficient. Please add credits."}"#)
        }
        do {
            _ = try await run(provider(), options: TranscriptionOptions())
            XCTFail("expected error")
        } catch let error as TranscriberError {
            guard case .quotaExceeded(.assemblyAI, _) = error else { return XCTFail("got \(error)") }
        } catch { XCTFail("\(error)") }
    }

    func test401MapsToInvalidKeyWithoutRetries() async {
        StubURLProtocol.handler = { _ in .json(401, #"{"error": "Authentication error, API token missing/invalid"}"#) }
        do {
            _ = try await run(provider(), options: TranscriptionOptions())
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? TranscriberError, .invalidAPIKey(.assemblyAI))
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testRetriesServerErrorThenSucceeds() async throws {
        let uploads = Locked(0)
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"):
                let n = uploads.with { $0 += 1; return $0 }
                return n < 3 ? .json(503, #"{"error": "unavailable"}"#) : .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, Self.completedNoUtterancesJSON)
            default: return .json(200, Self.paragraphsJSON)
            }
        }
        let result = try await run(provider(), options: TranscriptionOptions())
        XCTAssertEqual(result.paragraphs.count, 2)
        XCTAssertEqual(uploads.current, 3)
    }

    func testNetworkErrorAfterRetries() async {
        StubURLProtocol.handler = { _ in .fail(.notConnectedToInternet) }
        do {
            _ = try await run(provider(), options: TranscriptionOptions())
            XCTFail("expected error")
        } catch let error as TranscriberError {
            guard case .network = error else { return XCTFail("got \(error)") }
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(StubURLProtocol.requests.count, 4) // first attempt + 3 retries
    }

    func testPollingTimeout() async {
        let clock = Locked(Date(timeIntervalSince1970: 0))
        StubURLProtocol.handler = { req in
            req.url.path == "/v2/upload" ? .json(200, Self.uploadJSON)
                : req.method == "POST" ? .json(200, Self.queuedJSON)
                : .json(200, Self.processingJSON)
        }
        var timing = AssemblyAIProvider.Timing()
        timing.retryBaseDelay = 0
        timing.now = { clock.current }
        // The fake sleep advances the clock by 10 minutes.
        timing.sleep = { _ in clock.with { $0 = $0.addingTimeInterval(600) } }
        let p = AssemblyAIProvider(session: StubURLProtocol.makeSession(), baseURL: AssemblyAIProvider.usBaseURL, timing: timing)
        do {
            _ = try await run(p, options: TranscriptionOptions())
            XCTFail("expected timeout")
        } catch let error as TranscriberError {
            guard case .server(.assemblyAI, _) = error else { return XCTFail("got \(error)") }
        } catch { XCTFail("\(error)") }
    }

    func testCancellationMapsToCancelled() async {
        StubURLProtocol.handler = { req in
            req.url.path == "/v2/upload" ? .json(200, Self.uploadJSON)
                : req.method == "POST" ? .json(200, Self.queuedJSON)
                : .json(200, Self.processingJSON)
        }
        var timing = AssemblyAIProvider.Timing()
        timing.sleep = { _ in try await Task.sleep(nanoseconds: 5_000_000_000) } // real sleep; cancellation interrupts it
        let p = AssemblyAIProvider(session: StubURLProtocol.makeSession(), baseURL: AssemblyAIProvider.usBaseURL, timing: timing)
        let task = Task { try await self.run(p, options: TranscriptionOptions()) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancel")
        } catch {
            XCTAssertEqual(error as? TranscriberError, .cancelled)
        }
    }

    // MARK: Long utterances

    /// JSON of a completed job with one long utterance from speaker A and word-level timings.
    private func monologueJSON(words count: Int, withWords: Bool) -> String {
        let step = 400, base = 4000
        let words = (0..<count).map { i -> String in
            let text = (i + 1) % 10 == 0 ? "слово." : "слово"
            return #"{"text": "\#(text)", "start": \#(base + i * step), "end": \#(base + i * step + 350), "confidence": 0.9, "speaker": "A"}"#
        }
        let text = (0..<count).map { ($0 + 1) % 10 == 0 ? "слово." : "слово" }.joined(separator: " ")
        let end = base + (count - 1) * step + 350
        return #"{"id": "tr_1", "status": "completed", "language_code": "ru", "utterances": [{"speaker": "A", "text": "\#(text)", "start": \#(base), "end": \#(end), "confidence": 0.9, "words": [\#(withWords ? words.joined(separator: ",") : "")]}]}"#
    }

    private func stubTranscript(_ completed: String, paragraphs: String = AssemblyAIProviderTests.paragraphsJSON) {
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"): return .json(200, completed)
            default: return .json(200, paragraphs)
            }
        }
    }

    func testLongUtteranceSplitIntoParagraphsUsingWords() async throws {
        stubTranscript(monologueJSON(words: 1000, withWords: true))
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true))
        XCTAssertEqual(result.paragraphs.count, 10)
        XCTAssertTrue(result.paragraphs.allSatisfy { $0.speaker == "A" && $0.text.count <= 1500 })
        XCTAssertEqual(result.paragraphs.first?.start, 4.0)
        XCTAssertEqual(result.paragraphs[1].start, 4.0 + 100 * 0.4, accuracy: 1e-9)   // 10 sentences of 10 words
        XCTAssertEqual(result.paragraphs.last?.end ?? 0, 4.0 + 999 * 0.4 + 0.35, accuracy: 1e-9)
    }

    func testLongUtteranceWithoutWordsSplitByText() async throws {
        stubTranscript(monologueJSON(words: 1000, withWords: false))
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: true))
        XCTAssertEqual(result.paragraphs.count, 10)
        XCTAssertTrue(result.paragraphs.allSatisfy { $0.speaker == "A" && $0.text.count <= 1500 })
        XCTAssertEqual(result.paragraphs.first?.start, 4.0)
        XCTAssertEqual(result.paragraphs.last?.end ?? 0, 4.0 + 999 * 0.4 + 0.35, accuracy: 1e-6)
        for (a, b) in zip(result.paragraphs, result.paragraphs.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start + 1e-9) }
    }

    func testHugeParagraphFromParagraphsEndpointIsSplit() async throws {
        let huge = (0..<500).map { ($0 + 1) % 10 == 0 ? "слово." : "слово" }.joined(separator: " ")   // ~3000 characters
        let json = #"{"id": "tr_1", "paragraphs": [{"text": "Короткий абзац.", "start": 0, "end": 1000}, {"text": "\#(huge)", "start": 2000, "end": 202000}]}"#
        stubTranscript(Self.completedNoUtterancesJSON, paragraphs: json)
        let result = try await run(provider(), options: TranscriptionOptions(provider: .assemblyAI, speakers: false))
        XCTAssertEqual(result.paragraphs[0].text, "Короткий абзац.")
        XCTAssertGreaterThanOrEqual(result.paragraphs.count, 3)
        XCTAssertTrue(result.paragraphs.allSatisfy { $0.text.count <= 1500 })
        XCTAssertEqual(result.paragraphs[1].start, 2.0)
        XCTAssertEqual(result.paragraphs.last?.end ?? 0, 202.0, accuracy: 1e-6)
    }

    func testDebugDirReceivesTranscriptJSON() async throws {
        stubTranscript(Self.completedNoUtterancesJSON)
        let debug = dir.appendingPathComponent("debug")
        var timing = AssemblyAIProvider.Timing()
        timing.sleep = { _ in }
        let p = AssemblyAIProvider(session: StubURLProtocol.makeSession(), baseURL: AssemblyAIProvider.usBaseURL,
                                   timing: timing, debugDir: debug)
        _ = try await run(p, options: TranscriptionOptions())
        let saved = try String(contentsOf: debug.appendingPathComponent("assemblyai_transcript.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains("\"status\": \"completed\""))
    }

    func testNoDebugFilesWithoutDebugDir() async throws {
        stubTranscript(Self.completedNoUtterancesJSON)
        _ = try await run(provider(), options: TranscriptionOptions())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("debug").path))
    }

    // MARK: Connection drops while polling

    /// Provider with a virtual clock: every sleep advances the time.
    private func clockedProvider(sleeps: Locked<[TimeInterval]> = Locked([])) -> AssemblyAIProvider {
        let clock = Locked(Date(timeIntervalSince1970: 0))
        var timing = AssemblyAIProvider.Timing()
        timing.retryBaseDelay = 0
        timing.now = { clock.current }
        timing.sleep = { s in sleeps.with { $0.append(s) }; clock.with { $0 = $0.addingTimeInterval(s) } }
        return AssemblyAIProvider(session: StubURLProtocol.makeSession(), baseURL: AssemblyAIProvider.usBaseURL, timing: timing)
    }

    func testPollSurvivesLongOutage() async throws {
        let polls = Locked(0)
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            case ("GET", "/v2/transcript/tr_1"):
                let n = polls.with { $0 += 1; return $0 }
                if n <= 20 { return n % 2 == 0 ? .fail(.notConnectedToInternet) : .json(503, #"{"error": "down"}"#) }   // 20 failures (~2.5 min)
                return .json(200, Self.completedNoUtterancesJSON)
            default: return .json(200, Self.paragraphsJSON)
            }
        }
        let sleeps = Locked<[TimeInterval]>([])
        let result = try await run(clockedProvider(sleeps: sleeps), options: TranscriptionOptions())
        XCTAssertEqual(result.paragraphs.count, 2)
        XCTAssertEqual(polls.current, 21)
        XCTAssertEqual(sleeps.current.filter { $0 == 7 }.count, 20)   // 7 s pause between attempts
    }

    func testPollGivesUpAfterTenMinutesOfOutageAndMentionsTranscriptID() async {
        let polls = Locked(0)
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            default: polls.with { $0 += 1 }; return .fail(.networkConnectionLost)
            }
        }
        do { _ = try await run(clockedProvider(), options: TranscriptionOptions()); XCTFail() }
        catch let error as TranscriberError {
            guard case .network(let detail) = error else { return XCTFail("got \(error)") }
            XCTAssertTrue(detail.contains("tr_1"), detail)
        } catch { XCTFail("\(error)") }
        // ~10 minutes at 7 s each is ~86 polls, not 4 attempts.
        XCTAssertGreaterThan(polls.current, 80)
        XCTAssertLessThan(polls.current, 100)
    }

    func testPollDoesNotTolerateAuthErrors() async {
        StubURLProtocol.handler = { req in
            switch (req.method, req.url.path) {
            case ("POST", "/v2/upload"): return .json(200, Self.uploadJSON)
            case ("POST", "/v2/transcript"): return .json(200, Self.queuedJSON)
            default: return .json(401, #"{"error": "bad key"}"#)
            }
        }
        do { _ = try await run(clockedProvider(), options: TranscriptionOptions()); XCTFail() }
        catch { XCTAssertEqual(error as? TranscriberError, .invalidAPIKey(.assemblyAI)) }
    }
}
