import Foundation
import Core
import AudioPrep
import Providers

// Command-line harness for exercising the pipeline without the UI.
//
//   transcribe-cli prepare <input> <outdir> [--cancel-after <seconds>]
//   transcribe-cli split   <input> <outdir> [--max 600]
//   transcribe-cli extract <input> <outdir> <start> <end>
//   transcribe-cli transcribe <input> <out.txt> --provider deepgram|assemblyAI|groq [...]
//   transcribe-cli balance --provider deepgram|groq
//
// API keys come from a KEY=VALUE file (default ~/.config/transcriber/keys.env, override with
// `--keys-file <path>`) and, as a fallback, from environment variables.

func usage() -> Never {
    print("""
    Usage:
      transcribe-cli prepare <input> <outdir> [--cancel-after <seconds>]
      transcribe-cli split <input> <outdir> [--max 600]
      transcribe-cli extract <input> <outdir> <start> <end>
      transcribe-cli transcribe <input> <out.txt> --provider deepgram|assemblyAI|groq [--timestamps] [--speakers] [--speakers-count N]
                               [--keyterms "Acme,ChatGPT"] [--lang ru|en|auto] [--turbo]
      transcribe-cli balance --provider deepgram|groq

    Options:
      --keys-file <path>   File with DEEPGRAM_API_KEY=..., ASSEMBLYAI_API_KEY=..., GROQ_API_KEY=... lines
                           (default: ~/.config/transcriber/keys.env). Environment variables with the
                           same names are used when the file has no entry for the provider.
    """)
    exit(2)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func fileSize(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? -1
}

func fmt(_ x: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", x) }

/// Average energy of the 0.5 s around `time`.
func energyAround(_ audio: PreparedAudio, time: TimeInterval) -> Float {
    guard !audio.energy.isEmpty else { return 0 }
    let centre = Int(time / audio.energyStep)
    let lo = max(0, centre - 2), hi = min(audio.energy.count - 1, centre + 2)
    guard lo <= hi else { return 0 }
    return audio.energy[lo...hi].reduce(0, +) / Float(hi - lo + 1)
}

func runPrepare(_ args: [String]) async throws -> PreparedAudio {
    let input = URL(fileURLWithPath: args[0])
    let outDir = URL(fileURLWithPath: args[1])
    let preparer = AVAudioPreparer()
    let started = Date()

    let work = Task { () -> PreparedAudio in
        try await preparer.prepare(input: input, workDir: outDir) { p in
            // Progress goes to stderr, overwriting the same line.
            FileHandle.standardError.write(Data(String(format: "\rprogress %5.1f%%", p * 100).utf8))
        }
    }
    if let s = option("--cancel-after", in: args), let secs = Double(s) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(secs * 1e9))
            print("\n[cli] cancelling now")
            work.cancel()
        }
    }
    let audio = try await work.value
    FileHandle.standardError.write(Data("\n".utf8))
    print("output:    \(audio.url.path)")
    print("duration:  \(fmt(audio.duration, 3)) s")
    print("size:      \(fileSize(audio.url)) bytes")
    print("energy:    \(audio.energy.count) values, step \(audio.energyStep) s")
    print("prepare elapsed: \(fmt(Date().timeIntervalSince(started))) s")
    return audio
}

func runSplit(_ args: [String]) async throws {
    let maxChunk = option("--max", in: args).flatMap(Double.init) ?? 600
    let audio = try await runPrepare(args)
    let started = Date()
    let chunks = try await AVAudioPreparer().split(audio, maxChunkDuration: maxChunk,
                                                   workDir: URL(fileURLWithPath: args[1]))
    let elapsed = Date().timeIntervalSince(started)

    let sorted = audio.energy.sorted()
    let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    print("\nchunks (max \(fmt(maxChunk, 0)) s):")
    for (i, c) in chunks.enumerated() {
        var line = "  #\(i) start \(fmt(c.start)) dur \(fmt(c.duration)) size \(fileSize(c.url)) \(c.url.lastPathComponent)"
        if i > 0 {
            line += "  | energy at cut \(fmt(Double(energyAround(audio, time: c.start)), 5)) vs median \(fmt(Double(median), 5))"
        }
        print(line)
    }
    let total = chunks.reduce(0) { $0 + $1.duration }
    print("sum of durations: \(fmt(total)) s (audio \(fmt(audio.duration)) s), longest \(fmt(chunks.map(\.duration).max() ?? 0)) s")
    print("split elapsed: \(fmt(elapsed)) s")
}

/// Default location of the keys file.
let defaultKeysFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/transcriber/keys.env")

/// Keys file from `--keys-file <path>`, or the default location.
let keysFile: URL = option("--keys-file", in: CommandLine.arguments)
    .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? defaultKeysFile

/// Reads KEY=VALUE lines from the keys file, falling back to environment variables.
/// Never prints key values.
func apiKey(for provider: ProviderID) -> String? {
    let name: String
    switch provider {
    case .deepgram: name = "DEEPGRAM_API_KEY"
    case .assemblyAI: name = "ASSEMBLYAI_API_KEY"
    case .groq: name = "GROQ_API_KEY"
    }
    if let text = try? String(contentsOf: keysFile, encoding: .utf8) {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == name, !parts[1].isEmpty { return parts[1] }
        }
    }
    if let v = ProcessInfo.processInfo.environment[name], !v.isEmpty { return v }
    return nil
}

func makeProvider(_ id: ProviderID) -> TranscriptionProvider {
    switch id {
    case .deepgram: return DeepgramProvider()
    case .assemblyAI: return AssemblyAIProvider()
    case .groq: return GroqProvider()
    }
}

/// `balance --provider deepgram|groq`: Deepgram prints the remaining balance, Groq prints rate limits
/// (the Groq check sends a ~10 s silent clip, which counts against the audio quota).
func runBalance(_ args: [String]) async throws {
    guard let p = option("--provider", in: args), let providerID = ProviderID(rawValue: p) else { usage() }
    guard let key = apiKey(for: providerID) else { throw TranscriberError.missingAPIKey(providerID) }
    let provider = makeProvider(providerID)
    switch providerID {
    case .deepgram:
        if let b = try await provider.checkBalance(apiKey: key) {
            print("Deepgram balance: \(fmt(b.amount)) \(b.units)")
        } else {
            print("Deepgram balance: unavailable (the key probably lacks the billing:read permission)")
        }
    case .groq:
        if let u = try await provider.checkUsage(apiKey: key) {
            func v(_ x: Int?) -> String { x.map(String.init) ?? "-" }
            func d(_ x: Date?) -> String { x.map { "\($0)" } ?? "-" }
            print("Groq audio seconds: \(v(u.audioSecondsRemaining)) of \(v(u.audioSecondsLimit)) left, resets \(d(u.audioSecondsResetAt))")
            print("Groq requests: \(v(u.requestsRemaining)) of \(v(u.requestsLimit)) left, resets \(d(u.requestsResetAt))")
        } else {
            print("Groq usage: unavailable")
        }
    case .assemblyAI:
        print("balance is not supported for \(providerID.displayName); use deepgram or groq")
        exit(2)
    }
}

func runTranscribe(_ args: [String]) async throws {
    let input = URL(fileURLWithPath: args[0])
    let output = URL(fileURLWithPath: args[1])
    guard let p = option("--provider", in: args), let providerID = ProviderID(rawValue: p) else { usage() }
    var options = TranscriptionOptions(provider: providerID)
    options.timestamps = args.contains("--timestamps")
    options.speakers = args.contains("--speakers")
    if let n = option("--speakers-count", in: args) {
        guard let count = Int(n), count > 0 else { usage() }
        options.expectedSpeakers = count
    }
    if let k = option("--keyterms", in: args) {
        options.keyterms = k.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    if let l = option("--lang", in: args), let lang = SpokenLanguage(rawValue: l) { options.language = lang }
    if args.contains("--turbo") { options.groqModel = .largeV3Turbo }
    guard let key = apiKey(for: providerID) else { throw TranscriberError.missingAPIKey(providerID) }

    let work = FileManager.default.temporaryDirectory.appendingPathComponent("transcribe-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let preparer = AVAudioPreparer()
    let t0 = Date()
    let audio = try await preparer.prepare(input: input, workDir: work) { _ in }
    let t1 = Date()
    print("prepared: \(fmt(audio.duration / 60, 1)) min, \(fileSize(audio.url)) bytes in \(fmt(t1.timeIntervalSince(t0))) s")

    let provider = makeProvider(providerID)
    let lastPhase = LastPhase()
    let transcript = try await provider.transcribe(audio: audio, options: options, apiKey: key,
                                                   workDir: work, preparer: preparer) { phase in
        if lastPhase.changed(phase) {
            print(String(format: "[%6.1fs] ", Date().timeIntervalSince(t1)) + "\(phase)")
        }
    }
    let t2 = Date()
    let text = TranscriptFormatter.render(transcript, options: options)
    try text.write(to: output, atomically: true, encoding: .utf8)
    print("transcribed in \(fmt(t2.timeIntervalSince(t1))) s; total \(fmt(t2.timeIntervalSince(t0))) s")
    print("paragraphs: \(transcript.paragraphs.count), chars: \(text.count), language: \(transcript.language ?? "-")")
    print("saved: \(output.path)")
}

/// Prints a phase only when its coarse description changes (avoids flooding with upload %).
final class LastPhase: @unchecked Sendable {
    private var last = ""
    private let lock = NSLock()
    func changed(_ phase: ProviderPhase) -> Bool {
        let key: String
        switch phase {
        case .uploading(let f): key = "up\(Int(f * 4))"
        case .processing(let f): key = "proc\(f.map { String(format: "%.2f", $0) } ?? "-")"
        case .waitingRateLimit(let d): key = "wait\(d)"
        case .usage(let u): key = "usage\(u.audioSecondsRemaining ?? -1)"
        }
        lock.lock(); defer { lock.unlock() }
        if key == last { return false }
        last = key
        return true
    }
}

func runExtract(_ args: [String], start: Double, end: Double) async throws {
    let audio = try await runPrepare(args)
    let started = Date()
    let clip = try await AVAudioPreparer().extract(audio, start: start, end: end,
                                                   workDir: URL(fileURLWithPath: args[1]))
    print("\nclip: \(clip.url.path)")
    print("start \(fmt(clip.start, 3)) dur \(fmt(clip.duration, 3)) size \(fileSize(clip.url))")
    print("extract elapsed: \(fmt(Date().timeIntervalSince(started))) s")
}

// MARK: - Entry point

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 1 else { usage() }

do {
    switch args[0] {
    case "prepare":
        guard args.count >= 3 else { usage() }
        _ = try await runPrepare(Array(args.dropFirst()))
    case "split":
        guard args.count >= 3 else { usage() }
        try await runSplit(Array(args.dropFirst()))
    case "extract":
        guard args.count >= 5, let start = Double(args[3]), let end = Double(args[4]) else { usage() }
        try await runExtract(Array(args.dropFirst()), start: start, end: end)
    case "transcribe":
        guard args.count >= 3 else { usage() }
        try await runTranscribe(Array(args.dropFirst()))
    case "balance":
        try await runBalance(Array(args.dropFirst()))
    default:
        usage()
    }
} catch let error as TranscriberError {
    print("TranscriberError: \(error)")
    print("message: \(error.errorDescription ?? "-")")
    exit(1)
} catch {
    print("Error: \(error)")
    exit(1)
}
