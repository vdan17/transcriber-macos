import Foundation
import Core

/// A word (or text fragment) with start/end times in seconds.
struct TimedWord: Equatable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

/// Splits a long single-speaker turn into readable paragraphs.
enum ParagraphSplitter {
    /// Minimum paragraph length (characters) before a sentence end may close it.
    static let softLength = 600
    /// A pause between words that may break a paragraph...
    static let pauseGap: TimeInterval = 1.5
    /// ...provided the paragraph already has at least this many characters.
    static let pauseMinLength = 200
    /// Hard paragraph length limit (breaks at a word boundary).
    static let hardLength = 1500

    /// Builds paragraphs from words. Each paragraph keeps the speaker label; start/end come from its own words.
    static func split(_ words: [TimedWord], speaker: String?) -> [TranscriptParagraph] {
        var result: [TranscriptParagraph] = []
        var parts: [String] = []
        var length = 0
        var start: TimeInterval = 0
        var end: TimeInterval = 0
        var previousEndsSentence = false

        func flush() {
            guard !parts.isEmpty else { return }
            result.append(TranscriptParagraph(start: start, end: end, text: parts.joined(separator: " "), speaker: speaker))
            parts = []
            length = 0
        }

        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if !parts.isEmpty {
                let gap = word.start - end
                if length + 1 + text.count > hardLength
                    || (gap >= pauseGap && length >= pauseMinLength)
                    || (previousEndsSentence && length >= softLength) {
                    flush()
                }
            }
            if parts.isEmpty {
                start = word.start
                length = text.count
            } else {
                length += 1 + text.count
            }
            parts.append(text)
            end = word.end
            previousEndsSentence = endsSentence(text)
        }
        flush()
        return result
    }

    /// Fallback when no word timings exist: split the text into words and spread the time proportionally to character count.
    static func words(fromText text: String, start: TimeInterval, end: TimeInterval) -> [TimedWord] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let total = Double(tokens.reduce(0) { $0 + $1.count + 1 })
        guard total > 0 else { return [] }
        var offset = 0.0
        var out: [TimedWord] = []
        for token in tokens {
            let s = start + (end - start) * offset / total
            offset += Double(token.count + 1)
            let e = start + (end - start) * min(offset - 1, total) / total
            out.append(TimedWord(text: token, start: s, end: e))
        }
        if !out.isEmpty { out[out.count - 1].end = end }
        return out
    }

    /// Whether the word ends a sentence: . ? ! … (trailing quotes and brackets are ignored).
    static func endsSentence(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'»”)]"))
        guard let last = trimmed.last else { return false }
        return ".?!…".contains(last)
    }
}
