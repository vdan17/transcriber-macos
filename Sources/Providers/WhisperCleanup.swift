import Foundation
import Core

/// One segment of a Whisper response (verbose_json); times are already on the full-recording timeline.
struct WhisperSegment: Equatable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    var avgLogprob: Double?
    var noSpeechProb: Double?
    var compressionRatio: Double?
}

/// Removes Whisper "hallucinations" and merges segments into paragraphs. Pure functions, no network.
enum WhisperCleanup {

    // MARK: Known hallucinations

    enum Match {
        /// The normalised segment text contains the phrase (on word boundaries).
        case contains
        /// The segment is essentially just this phrase (punctuation ignored).
        /// `minNoSpeechProb`: if set, drop only when no_speech_prob exceeds the threshold.
        case whole(minNoSpeechProb: Double?)
    }

    struct Rule {
        let phrase: String
        let match: Match
    }

    /// Known Russian (and a couple of English) phrases Whisper invents over silence and credits. Extend as needed.
    static let hallucinationRules: [Rule] = [
        Rule(phrase: "субтитры сделал", match: .contains),
        Rule(phrase: "субтитры делал", match: .contains),
        Rule(phrase: "субтитры создавал", match: .contains),
        Rule(phrase: "субтитры подогнал", match: .contains),
        Rule(phrase: "субтитры добавил", match: .contains),
        Rule(phrase: "редактор субтитров", match: .contains),
        Rule(phrase: "корректор а.", match: .contains),
        Rule(phrase: "dimatorzok", match: .contains),
        Rule(phrase: "спасибо за субтитры", match: .contains),
        Rule(phrase: "продолжение следует", match: .whole(minNoSpeechProb: nil)),
        Rule(phrase: "thank you for watching", match: .whole(minNoSpeechProb: 0.3)),
        Rule(phrase: "спасибо за просмотр", match: .whole(minNoSpeechProb: 0.3)),
        // Whisper sometimes emits our own prompt (GroqProvider.punctuationPrompt) instead of silence, whole or as a tail.
        Rule(phrase: GroqProvider.punctuationPrompt, match: .contains),
        Rule(phrase: "давайте начнём: сегодня обсудим, как прошла неделя", match: .contains),
    ]

    static let maxNoSpeechProb = 0.6
    static let minAvgLogprob = -1.0
    static let loopCompressionRatio = 2.6
    static let loopMinRepeats = 4
    /// A pair of identical segments shorter than this (in characters) is not collapsed.
    static let shortPhraseLength = 12

    // MARK: Paragraph grouping

    static let paragraphGap: TimeInterval = 2.0
    static let softParagraphLength = 700
    static let hardParagraphLength = 1500

    // MARK: Entry point

    /// What was dropped and why (for diagnostics).
    struct Drop {
        let reason: String
        let segment: WhisperSegment
    }

    /// Clean + collapse + group into paragraphs. If `debugDir` is set, also writes dropped_segments.txt there.
    /// `echoedPhrases` are extra prompt phrases (e.g. the term list) that count as an echo when they appear in output.
    static func paragraphs(from segments: [WhisperSegment], debugDir: URL? = nil,
                           echoedPhrases: [String] = []) -> [TranscriptParagraph] {
        var drops: [Drop] = []
        let cleaned = clean(segments, extraPhrases: echoedPhrases, dropped: &drops)
        let collapsed = collapseRepeats(cleaned, dropped: &drops)
        if let debugDir {
            writeDropReport(total: segments.count, kept: collapsed.count, drops: drops, to: debugDir)
        }
        return group(collapsed)
    }

    static func clean(_ segments: [WhisperSegment]) -> [WhisperSegment] {
        var drops: [Drop] = []
        return clean(segments, dropped: &drops)
    }

    /// Drops junk segments (silence, hallucinations, repetition loops).
    static func clean(_ segments: [WhisperSegment], extraPhrases: [String] = [], dropped: inout [Drop]) -> [WhisperSegment] {
        var kept: [WhisperSegment] = []
        for seg in segments {
            if seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dropped.append(Drop(reason: "empty text", segment: seg))
            } else if isSilenceGuess(seg) {
                dropped.append(Drop(reason: "no_speech_prob > 0.6 and avg_logprob < -1.0", segment: seg))
            } else if isKnownHallucination(seg, extraPhrases: extraPhrases) {
                dropped.append(Drop(reason: "known hallucination phrase", segment: seg))
            } else if isRepetitionLoop(seg) {
                dropped.append(Drop(reason: "repetition loop (compression_ratio > 2.6)", segment: seg))
            } else {
                kept.append(seg)
            }
        }
        return kept
    }

    /// Text report: totals first, then each dropped segment.
    static func writeDropReport(total: Int, kept: Int, drops: [Drop], to dir: URL) {
        func num(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "-" }
        var lines = ["segments from Groq: \(total); kept: \(kept); removed or collapsed: \(drops.count)", ""]
        for d in drops {
            let s = d.segment
            lines.append("[\(d.reason)] \(String(format: "%.2f", s.start))-\(String(format: "%.2f", s.end))"
                         + " no_speech_prob=\(num(s.noSpeechProb)) avg_logprob=\(num(s.avgLogprob))"
                         + " compression_ratio=\(num(s.compressionRatio)) | \(s.text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        DebugDump.write(Data((lines.joined(separator: "\n") + "\n").utf8), name: "dropped_segments.txt", in: dir)
    }

    /// The model itself doubts there is speech and dislikes the text.
    static func isSilenceGuess(_ seg: WhisperSegment) -> Bool {
        guard let nsp = seg.noSpeechProb, let lp = seg.avgLogprob else { return false }
        return nsp > maxNoSpeechProb && lp < minAvgLogprob
    }

    static func isKnownHallucination(_ seg: WhisperSegment, extraPhrases: [String] = []) -> Bool {
        let normalized = normalize(seg.text)
        let padded = " " + normalized + " "
        // This job's prompt phrases (terms): a segment containing one is an echo.
        for phrase in extraPhrases {
            let p = normalize(phrase)
            if !p.isEmpty, padded.contains(" " + p + " ") { return true }
        }
        for rule in hallucinationRules {
            let phrase = normalize(rule.phrase)
            switch rule.match {
            case .contains:
                if padded.contains(" " + phrase + " ") { return true }
            case .whole(let minNoSpeech):
                guard normalized == phrase else { continue }
                if let minNoSpeech {
                    if let nsp = seg.noSpeechProb, nsp > minNoSpeech { return true }
                } else {
                    return true
                }
            }
        }
        return false
    }

    /// Repetition loop: high compression ratio and the same phrase repeated 4+ times in a row.
    static func isRepetitionLoop(_ seg: WhisperSegment) -> Bool {
        guard let cr = seg.compressionRatio, cr > loopCompressionRatio else { return false }
        let words = normalize(seg.text).split(separator: " ").map(String.init)
        let n = words.count
        guard n >= loopMinRepeats else { return false }
        // Look for a period p (phrase length in words): a run of >= (4-1)*p matches words[j] == words[j+p].
        for p in 1...max(1, n / loopMinRepeats) {
            var run = 0
            var j = 0
            while j + p < n {
                if words[j] == words[j + p] {
                    run += 1
                    if run >= (loopMinRepeats - 1) * p { return true }
                } else {
                    run = 0
                }
                j += 1
            }
        }
        return false
    }

    static func collapseRepeats(_ segments: [WhisperSegment]) -> [WhisperSegment] {
        var drops: [Drop] = []
        return collapseRepeats(segments, dropped: &drops)
    }

    /// Consecutive identical segments collapse into one (from the start of the first to the end of the last).
    /// Exception: a pair of short identical replies ("Да." "Да.") is genuine speech and is kept.
    static func collapseRepeats(_ segments: [WhisperSegment], dropped: inout [Drop]) -> [WhisperSegment] {
        var result: [WhisperSegment] = []
        var i = 0
        while i < segments.count {
            let key = normalize(segments[i].text)
            var j = i + 1
            while j < segments.count && normalize(segments[j].text) == key { j += 1 }
            let runLength = j - i
            if runLength >= 3 || (runLength == 2 && key.count >= shortPhraseLength) {
                var merged = segments[i]
                merged.end = max(merged.end, segments[j - 1].end)
                result.append(merged)
                for dup in segments[(i + 1)..<j] {
                    dropped.append(Drop(reason: "collapsed: identical to previous segment", segment: dup))
                }
            } else {
                result.append(contentsOf: segments[i..<j])
            }
            i = j
        }
        return result
    }

    // MARK: Paragraphs

    static func group(_ segments: [WhisperSegment]) -> [TranscriptParagraph] {
        var paragraphs: [TranscriptParagraph] = []
        var current: TranscriptParagraph?
        var previous: WhisperSegment?

        for seg in segments {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if var cur = current, let prev = previous {
                let gap = seg.start - prev.end
                let endsSentence = ".?!…".contains(prev.text.trimmingCharacters(in: .whitespacesAndNewlines).last ?? " ")
                let startNew = gap >= paragraphGap
                    || (cur.text.count >= softParagraphLength && endsSentence)
                    || cur.text.count + 1 + text.count > hardParagraphLength
                if startNew {
                    paragraphs.append(cur)
                    current = TranscriptParagraph(start: seg.start, end: seg.end, text: text)
                } else {
                    cur.text += " " + text
                    cur.end = seg.end
                    current = cur
                }
            } else {
                current = TranscriptParagraph(start: seg.start, end: seg.end, text: text)
            }
            previous = seg
        }
        if let current { paragraphs.append(current) }
        return paragraphs
    }

    // MARK: Helpers

    /// Lowercase, ё→е, everything except letters and digits becomes a space, spaces collapsed.
    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "ё", with: "е")
        var out = ""
        var lastWasSpace = true
        for ch in lowered {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        if out.hasSuffix(" ") { out.removeLast() }
        return out
    }
}
