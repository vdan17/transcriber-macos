import Foundation

// MARK: - Shared types and protocols (the contract between modules)

/// Which cloud service transcribes.
public enum ProviderID: String, CaseIterable, Codable, Sendable, Identifiable {
    // Declaration order is the UI order; the first case is the default.
    case deepgram
    case assemblyAI
    case groq

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deepgram: return "Deepgram"
        case .assemblyAI: return "AssemblyAI"
        case .groq: return "Groq"
        }
    }

    /// Can this provider label speakers ("Speaker A")?
    public var supportsSpeakers: Bool {
        switch self {
        case .deepgram: return true
        case .assemblyAI: return true
        case .groq: return false
        }
    }
}

/// Spoken language of the recording.
public enum SpokenLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case russian = "ru"
    case english = "en"
    case auto = "auto"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .russian: return "Русский"
        case .english: return "English"
        case .auto: return loc("Detect automatically", "Определить автоматически")
        }
    }

    /// ISO-639-1 code to send to the API, or nil for auto-detection.
    public var isoCode: String? { self == .auto ? nil : rawValue }
}

/// Groq Whisper model choice.
public enum GroqModel: String, CaseIterable, Codable, Sendable, Identifiable {
    case largeV3 = "whisper-large-v3"
    case largeV3Turbo = "whisper-large-v3-turbo"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .largeV3: return loc("Whisper large-v3 (more accurate)", "Whisper large-v3 (точнее)")
        case .largeV3Turbo: return loc("Whisper large-v3 turbo (faster)", "Whisper large-v3 turbo (быстрее)")
        }
    }
}

/// Per-file settings chosen when a file is added to the queue.
public struct TranscriptionOptions: Sendable, Codable, Equatable {
    public var provider: ProviderID
    public var language: SpokenLanguage
    /// Put "[01:02:03]" before each paragraph.
    public var timestamps: Bool
    /// Label speakers. Ignored by providers that do not support it.
    public var speakers: Bool
    /// Expected number of speakers, if known (nil = let the service decide).
    /// Only used when `speakers` is on; providers without such a setting ignore it.
    public var expectedSpeakers: Int?
    /// Words/names the service should recognise (brands, names, jargon). May be empty.
    public var keyterms: [String]
    public var groqModel: GroqModel

    public init(provider: ProviderID = .deepgram,
                language: SpokenLanguage = .russian,
                timestamps: Bool = false,
                speakers: Bool = false,
                expectedSpeakers: Int? = nil,
                keyterms: [String] = [],
                groqModel: GroqModel = .largeV3) {
        self.provider = provider
        self.language = language
        self.timestamps = timestamps
        self.speakers = speakers
        self.expectedSpeakers = expectedSpeakers
        self.keyterms = keyterms
        self.groqModel = groqModel
    }

    // Tolerant decoding: fields added later default instead of failing.
    private enum CodingKeys: String, CodingKey {
        case provider, language, timestamps, speakers, expectedSpeakers, keyterms, groqModel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = (try? c.decode(ProviderID.self, forKey: .provider)) ?? .deepgram
        language = (try? c.decode(SpokenLanguage.self, forKey: .language)) ?? .russian
        timestamps = (try? c.decode(Bool.self, forKey: .timestamps)) ?? false
        speakers = (try? c.decode(Bool.self, forKey: .speakers)) ?? false
        expectedSpeakers = try? c.decodeIfPresent(Int.self, forKey: .expectedSpeakers)
        keyterms = (try? c.decode([String].self, forKey: .keyterms)) ?? []
        groqModel = (try? c.decode(GroqModel.self, forKey: .groqModel)) ?? .largeV3
    }
}

// MARK: - Audio

/// The compressed speech audio produced from the input file.
public struct PreparedAudio: Sendable {
    /// Mono, 16 kHz, AAC ~32 kbit/s, .m4a. About 14 MB per hour.
    public let url: URL
    /// Seconds.
    public let duration: TimeInterval
    /// Loudness envelope used to find pauses for splitting: one RMS value (0...1)
    /// per `energyStep` seconds, covering the whole duration. May be empty.
    public let energy: [Float]
    public let energyStep: TimeInterval

    public init(url: URL, duration: TimeInterval, energy: [Float], energyStep: TimeInterval) {
        self.url = url
        self.duration = duration
        self.energy = energy
        self.energyStep = energyStep
    }
}

/// A piece of PreparedAudio, cut at a pause.
public struct AudioChunk: Sendable {
    public let url: URL
    /// Offset of this chunk inside the full recording, seconds.
    public let start: TimeInterval
    public let duration: TimeInterval

    public init(url: URL, start: TimeInterval, duration: TimeInterval) {
        self.url = url
        self.start = start
        self.duration = duration
    }
}

public protocol AudioPreparing: Sendable {
    /// Extract the first audio track of any audio/video file AVFoundation can read,
    /// downmix to mono 16 kHz and encode AAC ~32 kbit/s into `workDir`.
    /// `progress` is called with 0...1. Must honour Task cancellation.
    func prepare(input: URL, workDir: URL,
                 progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedAudio

    /// Split into pieces no longer than `maxChunkDuration`, cutting at the quietest
    /// moment near each boundary. Returns one chunk (the file itself) if short enough.
    func split(_ audio: PreparedAudio, maxChunkDuration: TimeInterval,
               workDir: URL) async throws -> [AudioChunk]

    /// Cut one piece [start, end) (seconds, clamped to the recording) into its own file in `workDir`.
    /// Used to re-send a short stretch the service failed to transcribe. Must honour cancellation.
    func extract(_ audio: PreparedAudio, start: TimeInterval, end: TimeInterval,
                 workDir: URL) async throws -> AudioChunk
}

// MARK: - Transcript

/// One paragraph (or speaker turn) of the result. Times are seconds from the start of the recording.
public struct TranscriptParagraph: Sendable, Codable, Equatable {
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    /// Provider's speaker label ("A", "B", …) or nil.
    public var speaker: String?

    public init(start: TimeInterval, end: TimeInterval, text: String, speaker: String? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
    }
}

public struct Transcript: Sendable, Codable, Equatable {
    public var paragraphs: [TranscriptParagraph]
    /// Detected or requested language code, if known.
    public var language: String?

    public init(paragraphs: [TranscriptParagraph], language: String? = nil) {
        self.paragraphs = paragraphs
        self.language = language
    }
}

/// What a provider is doing right now, for the progress UI.
public enum ProviderPhase: Sendable, Equatable {
    /// Sending audio, 0...1.
    case uploading(Double)
    /// Server is transcribing. Fraction 0...1 if known (e.g. chunks done / total).
    case processing(Double?)
    /// Hit the service's rate limit; will continue automatically at `until`.
    case waitingRateLimit(until: Date)
    /// Fresh limit/usage numbers reported by the service (e.g. Groq rate-limit headers).
    /// Not a progress step: UI should store it for the Settings "limits" display.
    case usage(RateLimitSnapshot)
}

/// Limits the service told us about in its last response. Any field may be nil if not reported.
public struct RateLimitSnapshot: Sendable, Codable, Equatable {
    public var provider: ProviderID
    /// Audio-seconds window (Groq: per hour).
    public var audioSecondsLimit: Int?
    public var audioSecondsRemaining: Int?
    public var audioSecondsResetAt: Date?
    /// Request-count window (Groq: per day).
    public var requestsLimit: Int?
    public var requestsRemaining: Int?
    public var requestsResetAt: Date?
    /// When the response carrying these numbers arrived.
    public var capturedAt: Date

    public init(provider: ProviderID,
                audioSecondsLimit: Int? = nil, audioSecondsRemaining: Int? = nil, audioSecondsResetAt: Date? = nil,
                requestsLimit: Int? = nil, requestsRemaining: Int? = nil, requestsResetAt: Date? = nil,
                capturedAt: Date = Date()) {
        self.provider = provider
        self.audioSecondsLimit = audioSecondsLimit
        self.audioSecondsRemaining = audioSecondsRemaining
        self.audioSecondsResetAt = audioSecondsResetAt
        self.requestsLimit = requestsLimit
        self.requestsRemaining = requestsRemaining
        self.requestsResetAt = requestsResetAt
        self.capturedAt = capturedAt
    }
}

public protocol TranscriptionProvider: Sendable {
    var id: ProviderID { get }

    /// Transcribe the whole recording. Providers that need small files (Groq) call
    /// `preparer.split` themselves. Must honour Task cancellation, retry transient
    /// network/5xx errors a few times, and wait out rate limits (reporting
    /// `.waitingRateLimit`). Throws TranscriberError.
    func transcribe(audio: PreparedAudio,
                    options: TranscriptionOptions,
                    apiKey: String,
                    workDir: URL,
                    preparer: AudioPreparing,
                    progress: @escaping @Sendable (ProviderPhase) -> Void) async throws -> Transcript

    /// Ask the service for current limits without transcribing real audio (Groq: sends a tiny
    /// silent clip and reads the rate-limit headers). Returns nil if the service exposes nothing.
    func checkUsage(apiKey: String) async throws -> RateLimitSnapshot?

    /// Account balance, if the service exposes it to this key (Deepgram: needs the
    /// key to have the `billing:read` scope). Returns nil if unavailable or not permitted.
    func checkBalance(apiKey: String) async throws -> AccountBalance?
}

public extension TranscriptionProvider {
    func checkUsage(apiKey: String) async throws -> RateLimitSnapshot? { nil }
    func checkBalance(apiKey: String) async throws -> AccountBalance? { nil }
}

/// Remaining money on the account, as reported by the service.
public struct AccountBalance: Sendable, Codable, Equatable {
    public var provider: ProviderID
    public var amount: Double
    /// Currency/units as reported, e.g. "usd".
    public var units: String
    public var capturedAt: Date

    public init(provider: ProviderID, amount: Double, units: String, capturedAt: Date = Date()) {
        self.provider = provider
        self.amount = amount
        self.units = units
        self.capturedAt = capturedAt
    }
}

// MARK: - Errors (user-facing messages follow the interface language)

/// Formats named in "can't open this file" messages. Keep in sync with what AudioPrep really decodes.
public enum SupportedFormats {
    public static let list = "mp3, m4a, wav, flac, ogg/opus, mp4, mov"
}

public enum TranscriberError: LocalizedError, Sendable, Equatable {
    case unsupportedFormat(String)        // file extension or detail
    case noAudioTrack
    case audioProcessingFailed(String)
    case missingAPIKey(ProviderID)
    case invalidAPIKey(ProviderID)
    case quotaExceeded(ProviderID, String) // out of credit / daily limit that won't clear soon
    case network(String)
    case server(ProviderID, String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            return loc("This file format is not supported (\(ext)). Convert it to one of the supported formats: \(SupportedFormats.list).",
                       "Этот формат файла не поддерживается (\(ext)). Переведите его в один из поддерживаемых форматов: \(SupportedFormats.list).")
        case .noAudioTrack:
            return loc("The file has no audio track.", "В файле нет звуковой дорожки.")
        case .audioProcessingFailed(let detail):
            return loc("Could not prepare the audio: \(detail)", "Не удалось подготовить звук: \(detail)")
        case .missingAPIKey(let p):
            return loc("No \(p.displayName) API key. Open Settings (⌘,) and paste the key.",
                       "Не указан ключ \(p.displayName). Откройте Настройки (⌘,) и вставьте ключ.")
        case .invalidAPIKey(let p):
            return loc("The \(p.displayName) API key was rejected. Check it in Settings (⌘,).",
                       "Ключ \(p.displayName) не подходит. Проверьте его в Настройках (⌘,).")
        case .quotaExceeded(let p, let detail):
            return loc("\(p.displayName) limit reached: \(detail)", "Закончился лимит \(p.displayName): \(detail)")
        case .network(let detail):
            return loc("Could not reach the service. Check your internet connection. (\(detail))",
                       "Нет связи с сервисом. Проверьте интернет. (\(detail))")
        case .server(let p, let detail):
            return loc("\(p.displayName) service error: \(detail)", "Ошибка сервиса \(p.displayName): \(detail)")
        case .cancelled:
            return loc("Cancelled.", "Отменено.")
        }
    }
}

// MARK: - Dependencies handed to the UI by the executable

public struct AppDependencies: Sendable {
    public let preparer: AudioPreparing
    public let providers: [ProviderID: TranscriptionProvider]
    /// Render a transcript as the final .txt contents.
    public let format: @Sendable (Transcript, TranscriptionOptions) -> String

    public init(preparer: AudioPreparing,
                providers: [ProviderID: TranscriptionProvider],
                format: @escaping @Sendable (Transcript, TranscriptionOptions) -> String) {
        self.preparer = preparer
        self.providers = providers
        self.format = format
    }
}
