import Foundation
import Core

/// Keys of the choices stored in UserDefaults (shared by @AppStorage in the views and by the queue).
enum SettingsKey {
    static let provider = "provider"
    static let language = "language"
    static let timestamps = "timestamps"
    static let speakers = "speakers"
    /// How many speakers the user expects: 0 = let the service decide.
    static let expectedSpeakers = "expectedSpeakers"
    /// Raw text of the "Frequent words and names" field as the user typed it.
    static let keyterms = "keytermsText"
    static let groqModel = "groqModel"
}

enum AppSettings {
    /// What the user has chosen right now. A job takes a snapshot of this when the file is added.
    static func currentOptions() -> TranscriptionOptions {
        let d = UserDefaults.standard
        let provider = d.string(forKey: SettingsKey.provider).flatMap(ProviderID.init(rawValue:)) ?? .deepgram
        let language = d.string(forKey: SettingsKey.language).flatMap(SpokenLanguage.init(rawValue:)) ?? .russian
        let model = d.string(forKey: SettingsKey.groqModel).flatMap(GroqModel.init(rawValue:)) ?? .largeV3
        let speakers = d.bool(forKey: SettingsKey.speakers) && provider.supportsSpeakers
        let count = d.integer(forKey: SettingsKey.expectedSpeakers)
        return TranscriptionOptions(
            provider: provider,
            language: language,
            timestamps: d.bool(forKey: SettingsKey.timestamps),
            speakers: speakers,
            expectedSpeakers: speakers && (2...10).contains(count) ? count : nil,
            keyterms: Keyterms.parse(d.string(forKey: SettingsKey.keyterms) ?? ""),
            groqModel: model)
    }
}

enum Keyterms {
    static let maxCount = 100

    /// Words separated by commas or line breaks: trimmed, without repeats (case-insensitive), at most `maxCount`.
    static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for piece in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline }) {
            let word = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { continue }
            result.append(word)
            if result.count == maxCount { break }
        }
        return result
    }

    /// How many distinct words the text holds, without the cap.
    static func totalCount(_ text: String) -> Int {
        var seen = Set<String>()
        for piece in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline }) {
            let word = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !word.isEmpty { seen.insert(word.lowercased()) }
        }
        return seen.count
    }
}
