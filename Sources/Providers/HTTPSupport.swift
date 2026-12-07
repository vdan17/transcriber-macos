import Foundation
import Core

// Shared helpers for all providers: request retries, error mapping, multipart bodies.

typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

/// Plain sleep. `Task.sleep` throws CancellationError if the task is cancelled.
let defaultSleeper: Sleeper = { seconds in
    try Task.checkCancellation()
    guard seconds > 0 else { return }
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

/// A transient error: the request is worth retrying (network, 5xx, 429).
struct TransientFailure: Error {
    /// What to show if retries run out.
    let underlying: TranscriberError
    /// How long the server asked us to wait (Retry-After header), seconds.
    var retryAfter: TimeInterval?
}

struct RetryPolicy: Sendable {
    /// Number of retries after the first failure.
    var maxRetries = 3
    /// Delay before the first retry; doubles afterwards (1, 2, 4 s).
    var baseDelay: TimeInterval = 1
    var maxDelay: TimeInterval = 30
    var sleep: Sleeper = defaultSleeper
}

/// Runs `operation`, retrying with a pause on `TransientFailure` and network `URLError`s.
/// Other errors pass through unchanged; the caller maps them to `TranscriberError`.
func performWithRetries<T>(policy: RetryPolicy,
                           operation: () async throws -> T) async throws -> T {
    var attempt = 0
    while true {
        let failure: TransientFailure
        do {
            return try await operation()
        } catch let transient as TransientFailure {
            failure = transient
        } catch let urlError as URLError where isTransientURLError(urlError) {
            failure = TransientFailure(underlying: .network(urlError.localizedDescription))
        }
        if attempt >= policy.maxRetries { throw failure.underlying }
        let delay = min(failure.retryAfter ?? policy.baseDelay * pow(2, Double(attempt)), policy.maxDelay)
        try await policy.sleep(delay)
        attempt += 1
    }
}

func isTransientURLError(_ error: URLError) -> Bool {
    switch error.code {
    case .cancelled, .badURL, .unsupportedURL: return false
    default: return true
    }
}

/// Maps any error to a `TranscriberError` (cancellation, network, unexpected).
func mapToTranscriberError(_ error: Error, provider: ProviderID) -> TranscriberError {
    if let e = error as? TranscriberError { return e }
    if error is CancellationError { return .cancelled }
    if let u = error as? URLError {
        return u.code == .cancelled ? .cancelled : .network(u.localizedDescription)
    }
    if error is DecodingError {
        return .server(provider, loc("the service returned an unexpected response", "сервис вернул непонятный ответ"))
    }
    return .server(provider, error.localizedDescription)
}

/// Parses durations such as "2m59.56s", "14h12m", "250ms" or "7.5" (plain seconds).
func parseDuration(_ text: String) -> TimeInterval? {
    let s = text.trimmingCharacters(in: .whitespaces).lowercased()
    if s.isEmpty { return nil }
    if let plain = Double(s) { return plain }
    guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)(ms|h|m|s)"#) else { return nil }
    let ns = s as NSString
    var total: TimeInterval = 0
    var found = false
    for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
        guard let value = Double(ns.substring(with: m.range(at: 1))) else { continue }
        found = true
        switch ns.substring(with: m.range(at: 2)) {
        case "h": total += value * 3600
        case "m": total += value * 60
        case "s": total += value
        case "ms": total += value / 1000
        default: break
        }
    }
    return found ? total : nil
}

/// Builds a multipart/form-data body.
struct MultipartForm {
    let boundary = "TranscriberBoundary-" + UUID().uuidString
    private var body = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func addField(_ name: String, _ value: String) {
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
    }

    mutating func addFile(_ name: String, filename: String, mimeType: String, data: Data) {
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(mimeType)\r\n\r\n")
        body.append(data)
        append("\r\n")
    }

    func finalized() -> Data {
        var out = body
        out.append(Data("--\(boundary)--\r\n".utf8))
        return out
    }

    private mutating func append(_ s: String) { body.append(Data(s.utf8)) }
}

/// Extracts the error text from JSON shaped like {"error": "..."} (AssemblyAI) or {"error": {"message": "..."}} (Groq).
func extractErrorMessage(from data: Data) -> String? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    if let s = obj["error"] as? String { return s }
    if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
    if let m = obj["message"] as? String { return m }
    return nil
}

/// Cleans a list of hint words for the service: trims whitespace, drops empty entries and duplicates, keeps at most `limit`.
func cleanedKeyterms(_ terms: [String], limit: Int) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in terms {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
        out.append(t)
        if out.count >= limit { break }
    }
    return out
}
