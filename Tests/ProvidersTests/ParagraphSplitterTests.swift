import XCTest
import Core
@testable import Providers

final class ParagraphSplitterTests: XCTestCase {
    /// `count` words, 0.4 s apart; every `sentence`-th word ends a sentence.
    private func monologue(count: Int, sentence: Int = 10, step: Double = 0.4, startAt: Double = 100) -> [TimedWord] {
        (0..<count).map { i in
            let t = startAt + Double(i) * step
            return TimedWord(text: (i + 1) % sentence == 0 ? "слово." : "слово", start: t, end: t + 0.35)
        }
    }

    func testMonologueSplitsAtSentenceEndsAfterSoftLength() {
        let words = monologue(count: 1000)
        let out = ParagraphSplitter.split(words, speaker: "A")
        XCTAssertEqual(out.count, 10)   // 10 paragraphs of 10 sentences each (100 words, ~609 characters)
        for p in out.dropLast() {
            XCTAssertGreaterThanOrEqual(p.text.count, 600)
            XCTAssertLessThan(p.text.count, 700)
            XCTAssertTrue(p.text.hasSuffix("."))
        }
        XCTAssertTrue(out.allSatisfy { $0.speaker == "A" })
        XCTAssertEqual(out.first?.start, 100)
        XCTAssertEqual(out.last?.end ?? 0, 100 + 999 * 0.4 + 0.35, accuracy: 1e-9)
        // No words are lost.
        XCTAssertEqual(out.map(\.text).joined(separator: " ").split(separator: " ").count, 1000)
        // Paragraph times are sequential and do not overlap.
        for (a, b) in zip(out, out.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
    }

    func testPauseSplitsOnlyWhenParagraphLongEnough() {
        var words = monologue(count: 50, sentence: 1000)       // ~300 characters, no sentence ends
        // 2 s pause after the 50th word
        words += monologue(count: 5, sentence: 1000, startAt: words.last!.end + 2.0)
        let out = ParagraphSplitter.split(words, speaker: nil)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].text.split(separator: " ").count, 50)

        // A short paragraph (< 200 characters) is not split at a pause.
        var short = monologue(count: 10, sentence: 1000)
        short += monologue(count: 5, sentence: 1000, startAt: short.last!.end + 3.0)
        XCTAssertEqual(ParagraphSplitter.split(short, speaker: nil).count, 1)
    }

    func testHardLimitWithoutSentenceEnds() {
        let words = monologue(count: 1000, sentence: 100_000)   // no sentence ends
        let out = ParagraphSplitter.split(words, speaker: "B")
        XCTAssertTrue(out.allSatisfy { $0.text.count <= 1500 })
        XCTAssertGreaterThan(out.count, 3)
        XCTAssertEqual(out.map(\.text).joined(separator: " ").split(separator: " ").count, 1000)
        XCTAssertTrue(out.allSatisfy { !$0.text.hasPrefix(" ") && !$0.text.hasSuffix(" ") })
    }

    func testTextFallbackSpreadsTimeProportionally() {
        let sentence = Array(repeating: "слово", count: 9).joined(separator: " ") + "."
        let text = Array(repeating: sentence, count: 30).joined(separator: " ")   // ~1800 characters
        let words = ParagraphSplitter.words(fromText: text, start: 10, end: 190)
        XCTAssertEqual(words.first?.start, 10)
        XCTAssertEqual(words.last?.end, 190)
        let out = ParagraphSplitter.split(words, speaker: "A")
        XCTAssertGreaterThanOrEqual(out.count, 2)
        XCTAssertEqual(out.first?.start, 10)
        XCTAssertEqual(out.last?.end, 190)
        // The middle of the text maps to roughly the middle of the time span.
        XCTAssertEqual(out[1].start, 10 + 180 * Double(out[0].text.count + 1) / Double(text.count + 1), accuracy: 2.0)
    }

    func testEndsSentence() {
        XCTAssertTrue(ParagraphSplitter.endsSentence("конец."))
        XCTAssertTrue(ParagraphSplitter.endsSentence("что?"))
        XCTAssertTrue(ParagraphSplitter.endsSentence("«да!»"))
        XCTAssertTrue(ParagraphSplitter.endsSentence("так…"))
        XCTAssertFalse(ParagraphSplitter.endsSentence("запятая,"))
        XCTAssertFalse(ParagraphSplitter.endsSentence("слово"))
    }
}
