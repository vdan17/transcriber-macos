import XCTest
import Core
@testable import Providers

final class WhisperCleanupTests: XCTestCase {
    private func seg(_ start: Double, _ end: Double, _ text: String,
                     lp: Double? = -0.3, nsp: Double? = 0.02, cr: Double? = 1.3) -> WhisperSegment {
        WhisperSegment(start: start, end: end, text: text, avgLogprob: lp, noSpeechProb: nsp, compressionRatio: cr)
    }

    // MARK: Hallucinations

    func testSilenceGuessNeedsBothConditions() {
        XCTAssertTrue(WhisperCleanup.isSilenceGuess(seg(0, 1, "x", lp: -1.5, nsp: 0.9)))
        XCTAssertFalse(WhisperCleanup.isSilenceGuess(seg(0, 1, "x", lp: -0.5, nsp: 0.9)))   // confident text
        XCTAssertFalse(WhisperCleanup.isSilenceGuess(seg(0, 1, "x", lp: -1.5, nsp: 0.4)))   // speech is likely
        XCTAssertFalse(WhisperCleanup.isSilenceGuess(seg(0, 1, "x", lp: nil, nsp: nil)))
    }

    func testKnownPhrasesAreDropped() {
        let bad = ["Субтитры сделал DimaTorzok", "Субтитры создавал DimaTorzok", "Субтитры подогнал «Симон»",
                   "Редактор субтитров А.Семкин Корректор А.Егорова", "Корректор А.Егорова", "DimaTorzok",
                   "Спасибо за субтитры!", "Продолжение следует...", "продолжение следует", "СУБТИТРЫ СДЕЛАЛ КТО-ТО"]
        for t in bad {
            XCTAssertTrue(WhisperCleanup.isKnownHallucination(seg(0, 1, t)), t)
        }
    }

    func testPhraseInsideRealSpeechIsKept() {
        let good = ["Эта история, к сожалению, без продолжения. Продолжение следует в другой раз, как говорится.",
                    "Корректор Алексей проверил текст.", "Спасибо за просмотр и за вопросы, коллеги, давайте продолжим."]
        for t in good {
            XCTAssertFalse(WhisperCleanup.isKnownHallucination(seg(0, 1, t, nsp: 0.5)), t)
        }
    }

    func testThanksForWatchingOnlyWithNoSpeechProb() {
        XCTAssertTrue(WhisperCleanup.isKnownHallucination(seg(0, 1, "Спасибо за просмотр!", nsp: 0.5)))
        XCTAssertTrue(WhisperCleanup.isKnownHallucination(seg(0, 1, "Thank you for watching.", nsp: 0.31)))
        XCTAssertFalse(WhisperCleanup.isKnownHallucination(seg(0, 1, "Спасибо за просмотр!", nsp: 0.05)))
        XCTAssertFalse(WhisperCleanup.isKnownHallucination(seg(0, 1, "Спасибо за просмотр!", nsp: nil)))
    }

    // MARK: Repetitions

    func testRepetitionLoopDropped() {
        let loop = Array(repeating: "Я не знаю.", count: 6).joined(separator: " ")
        XCTAssertTrue(WhisperCleanup.isRepetitionLoop(seg(0, 5, loop, cr: 3.5)))
        XCTAssertTrue(WhisperCleanup.isRepetitionLoop(seg(0, 5, Array(repeating: "да", count: 8).joined(separator: ", "), cr: 4.0)))
        // Low compression_ratio: kept even if words repeat.
        XCTAssertFalse(WhisperCleanup.isRepetitionLoop(seg(0, 5, loop, cr: 1.5)))
        // High ratio, but fewer than four repeats.
        XCTAssertFalse(WhisperCleanup.isRepetitionLoop(seg(0, 5, "Я не знаю. Я не знаю. Я не знаю. И всё тут.", cr: 3.0)))
        XCTAssertFalse(WhisperCleanup.isRepetitionLoop(seg(0, 5, "Обычное длинное предложение без повторов вообще.", cr: 2.8)))
    }

    func testCollapseIdenticalRuns() {
        let input = [seg(0, 2, "Продолжаем работу сегодня."), seg(2, 4, "Продолжаем работу сегодня!"),
                     seg(4, 6, "Продолжаем работу сегодня."), seg(6, 8, "Другое.")]
        let out = WhisperCleanup.collapseRepeats(input)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].start, 0)
        XCTAssertEqual(out[0].end, 6)
        XCTAssertEqual(out[1].text, "Другое.")
    }

    func testShortIdenticalPairIsKept() {
        let out = WhisperCleanup.collapseRepeats([seg(0, 1, "Да."), seg(1.2, 2, "Да."), seg(2.5, 3, "Ладно.")])
        XCTAssertEqual(out.count, 3)
        // A long pair is collapsed.
        let out2 = WhisperCleanup.collapseRepeats([seg(0, 1, "Спасибо большое за внимание."), seg(1, 2, "Спасибо большое за внимание.")])
        XCTAssertEqual(out2.count, 1)
    }

    // MARK: Paragraphs

    func testGapStartsNewParagraph() {
        let out = WhisperCleanup.group([seg(0, 2, " Раз."), seg(2.5, 4, "два. "), seg(6.0, 8, "Три.")])
        XCTAssertEqual(out, [TranscriptParagraph(start: 0, end: 4, text: "Раз. два."),
                             TranscriptParagraph(start: 6.0, end: 8, text: "Три.")])
        // exactly 2.0 also starts a new paragraph
        XCTAssertEqual(WhisperCleanup.group([seg(0, 2, "а"), seg(4.0, 5, "б")]).count, 2)
        XCTAssertEqual(WhisperCleanup.group([seg(0, 2, "а"), seg(3.9, 5, "б")]).count, 1)
    }

    func testLongParagraphBreaksAfterSentenceEnd() {
        let sentence = String(repeating: "слово ", count: 20).trimmingCharacters(in: .whitespaces) + "." // ~120 characters
        // 8 segments, ~970 characters, no pauses.
        let segments = (0..<8).map { seg(Double($0), Double($0) + 1, sentence) }
        let out = WhisperCleanup.group(segments)
        XCTAssertEqual(out.count, 2)
        XCTAssertGreaterThanOrEqual(out[0].text.count, 700)
        XCTAssertLessThan(out[0].text.count, 700 + sentence.count + 2)
    }

    func testNoBreakAtSoftLimitWithoutSentenceEnd() {
        let chunk = String(repeating: "слово ", count: 20).trimmingCharacters(in: .whitespaces) // no sentence end
        let segments = (0..<8).map { seg(Double($0), Double($0) + 1, chunk) }
        XCTAssertEqual(WhisperCleanup.group(segments).count, 1)
    }

    func testHardLimit() {
        let chunk = String(repeating: "слово ", count: 40).trimmingCharacters(in: .whitespaces) // 239 characters, no sentence end
        let segments = (0..<10).map { seg(Double($0), Double($0) + 1, chunk) }
        let out = WhisperCleanup.group(segments)
        XCTAssertTrue(out.allSatisfy { $0.text.count <= 1500 })
        XCTAssertGreaterThan(out.count, 1)
    }

    func testFullPipeline() {
        let loop = Array(repeating: "Хватит.", count: 7).joined(separator: " ")
        let out = WhisperCleanup.paragraphs(from: [
            seg(0, 3, "Начало записи."),
            seg(3, 6, "Редактор субтитров А.Семкин"),
            seg(6, 9, loop, cr: 4.2),
            seg(9, 12, "Продолжение следует..."),
            seg(12, 15, "Конец записи."),
            seg(15, 17, "", nsp: 0.1),
        ])
        // The dropped junk leaves a gap > 2 s, which is a paragraph boundary.
        XCTAssertEqual(out, [TranscriptParagraph(start: 0, end: 3, text: "Начало записи."),
                             TranscriptParagraph(start: 12, end: 15, text: "Конец записи.")])
    }

    func testParseDuration() {
        XCTAssertEqual(parseDuration("2m59.56s"), 179.56)
        XCTAssertEqual(parseDuration("14h12m"), 14 * 3600 + 12 * 60)
        XCTAssertEqual(parseDuration("250ms"), 0.25)
        XCTAssertEqual(parseDuration("7"), 7)
        XCTAssertNil(parseDuration("soon"))
    }

    func testDropsAreReportedWithReasons() {
        var drops: [WhisperCleanup.Drop] = []
        let kept = WhisperCleanup.clean([seg(0, 1, "Хорошо."), seg(1, 2, "Субтитры сделал DimaTorzok"),
                                         seg(2, 3, "   "), seg(3, 4, "тишина", lp: -2, nsp: 0.9)], dropped: &drops)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(drops.map(\.reason), ["known hallucination phrase", "empty text", "no_speech_prob > 0.6 and avg_logprob < -1.0"])

        var drops2: [WhisperCleanup.Drop] = []
        let collapsed = WhisperCleanup.collapseRepeats([seg(0, 2, "Продолжаем работу сегодня."), seg(2, 4, "Продолжаем работу сегодня.")], dropped: &drops2)
        XCTAssertEqual(collapsed.count, 1)
        XCTAssertEqual(drops2.count, 1)
        XCTAssertTrue(drops2[0].reason.hasPrefix("collapsed"))
    }

    func testExtraEchoPhraseIsHallucinationOnlyWhenGiven() {
        let echo = seg(0, 2, "Acme, ChatGPT.")
        XCTAssertFalse(WhisperCleanup.isKnownHallucination(echo))
        XCTAssertTrue(WhisperCleanup.isKnownHallucination(echo, extraPhrases: ["Acme, ChatGPT."]))
        XCTAssertTrue(WhisperCleanup.isKnownHallucination(seg(0, 2, "и дальше Acme ChatGPT"), extraPhrases: ["Acme, ChatGPT."]))
        XCTAssertFalse(WhisperCleanup.isKnownHallucination(seg(0, 2, "Только Acme."), extraPhrases: ["Acme, ChatGPT."]))
    }
}
