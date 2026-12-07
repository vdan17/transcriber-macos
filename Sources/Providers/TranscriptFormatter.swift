import Foundation
import Core

/// Renders a `Transcript` as the contents of the output .txt file.
public enum TranscriptFormatter {

    /// Paragraphs are separated by a blank line; the text ends with a newline and has no header.
    /// - `[HH:MM:SS] ` precedes a paragraph when timestamps are on;
    /// - `Speaker A: ` (`Спикер A: ` in Russian) is added only when speakers are on, the provider supports them and the paragraph has a label.
    public static func render(_ t: Transcript, options: TranscriptionOptions,
                              language: AppLanguage = .current) -> String {
        let showSpeakers = options.speakers && options.provider.supportsSpeakers
        let lines: [String] = t.paragraphs.compactMap { p in
            let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var line = ""
            if options.timestamps { line += "[\(timestamp(p.start))] " }
            if showSpeakers, let speaker = p.speaker, !speaker.isEmpty { line += loc("Speaker", "Спикер", language) + " \(speaker): " }
            return line + text
        }
        guard !lines.isEmpty else { return "" }
        return lines.joined(separator: "\n\n") + "\n"
    }

    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
