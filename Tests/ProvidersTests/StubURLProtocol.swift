import Foundation
import XCTest
import Core

/// A request as seen by the stub "server".
struct RecordedRequest {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.lowercased() == name.lowercased() }?.value
    }
    var bodyString: String { String(decoding: body, as: UTF8.self) }
    var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
}

enum StubReply {
    case http(Int, [String: String], Data)
    case fail(URLError.Code)

    static func json(_ status: Int = 200, _ text: String, headers: [String: String] = [:]) -> StubReply {
        .http(status, headers.merging(["Content-Type": "application/json"]) { a, _ in a }, Data(text.utf8))
    }
}

/// Replaces the network: every request goes to `handler`; nothing leaves the process.
final class StubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: ((RecordedRequest) -> StubReply)?
    nonisolated(unsafe) private static var _requests: [RecordedRequest] = []

    static var handler: ((RecordedRequest) -> StubReply)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }
    static var requests: [RecordedRequest] {
        lock.lock(); defer { lock.unlock() }; return _requests
    }
    static func reset() { lock.lock(); _handler = nil; _requests = []; lock.unlock() }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        let recorded = RecordedRequest(url: request.url!, method: request.httpMethod ?? "GET",
                                       headers: request.allHTTPHeaderFields ?? [:], body: body)
        Self.lock.lock()
        Self._requests.append(recorded)
        let handler = Self._handler
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        switch handler(recorded) {
        case .http(let status, let headers, let data):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {}
}

/// Thread-safe counter/list for use in test closures.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
    var current: T { with { $0 } }
}

/// Fake AudioPreparing: returns preset chunks; extract writes a placeholder file "CLIP-<start>-<end>".
struct FakePreparer: AudioPreparing {
    var chunks: [AudioChunk]
    /// Ranges requested through extract, as (start, end).
    let extracted = Locked<[(TimeInterval, TimeInterval)]>([])
    /// If set, extract throws this error.
    var extractError: Error?

    init(chunks: [AudioChunk], extractError: Error? = nil) {
        self.chunks = chunks
        self.extractError = extractError
    }

    func prepare(input: URL, workDir: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedAudio {
        fatalError("not used")
    }
    func split(_ audio: PreparedAudio, maxChunkDuration: TimeInterval, workDir: URL) async throws -> [AudioChunk] {
        chunks
    }
    func extract(_ audio: PreparedAudio, start: TimeInterval, end: TimeInterval, workDir: URL) async throws -> AudioChunk {
        if let extractError { throw extractError }
        let s = max(0, start), e = min(audio.duration, end)
        extracted.with { $0.append((s, e)) }
        let url = workDir.appendingPathComponent("clip-\(s)-\(e).m4a")
        try Data("CLIP-\(s)-\(e)".utf8).write(to: url)
        return AudioChunk(url: url, start: s, duration: e - s)
    }
}

func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ProvidersTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func makeAudioFile(in dir: URL, name: String = "audio.m4a", bytes: Int = 2048) throws -> URL {
    let url = dir.appendingPathComponent(name)
    try Data(repeating: 0x41, count: bytes).write(to: url)
    return url
}
