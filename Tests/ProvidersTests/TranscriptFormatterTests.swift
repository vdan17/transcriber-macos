import XCTest
import Core
import Providers

final class TranscriptFormatterTests: XCTestCase {
    let transcript = Transcript(paragraphs: [
        TranscriptParagraph(start: 62, end: 70, text: "Первый абзац.", speaker: "A"),
        TranscriptParagraph(start: 3725.9, end: 3800, text: "  Второй абзац.  ", speaker: "B"),
        TranscriptParagraph(start: 3900, end: 3901, text: "   ", speaker: "A"),
    ])

    func testPlain() {
        let o = TranscriptionOptions(provider: .assemblyAI, timestamps: false, speakers: false)
        XCTAssertEqual(TranscriptFormatter.render(transcript, options: o, language: .ru), "Первый абзац.\n\nВторой абзац.\n")
    }

    func testTimestampsOnly() {
        let o = TranscriptionOptions(provider: .assemblyAI, timestamps: true, speakers: false)
        XCTAssertEqual(TranscriptFormatter.render(transcript, options: o, language: .ru),
                       "[00:01:02] Первый абзац.\n\n[01:02:05] Второй абзац.\n")
    }

    func testSpeakersOnly() {
        let o = TranscriptionOptions(provider: .assemblyAI, timestamps: false, speakers: true)
        XCTAssertEqual(TranscriptFormatter.render(transcript, options: o, language: .ru),
                       "Спикер A: Первый абзац.\n\nСпикер B: Второй абзац.\n")
    }

    func testBoth() {
        let o = TranscriptionOptions(provider: .assemblyAI, timestamps: true, speakers: true)
        XCTAssertEqual(TranscriptFormatter.render(transcript, options: o, language: .ru),
                       "[00:01:02] Спикер A: Первый абзац.\n\n[01:02:05] Спикер B: Второй абзац.\n")
    }

    func testSpeakersIgnoredForGroq() {
        let o = TranscriptionOptions(provider: .groq, timestamps: true, speakers: true)
        XCTAssertEqual(TranscriptFormatter.render(transcript, options: o, language: .ru),
                       "[00:01:02] Первый абзац.\n\n[01:02:05] Второй абзац.\n")
    }

    func testParagraphWithoutSpeakerAndEmptyTranscript() {
        let o = TranscriptionOptions(provider: .assemblyAI, speakers: true)
        let t = Transcript(paragraphs: [TranscriptParagraph(start: 0, end: 1, text: "Без метки")])
        XCTAssertEqual(TranscriptFormatter.render(t, options: o, language: .ru), "Без метки\n")
        XCTAssertEqual(TranscriptFormatter.render(Transcript(paragraphs: []), options: o, language: .ru), "")
    }

    func testEnglishSpeakerLabels() {
        let o = TranscriptionOptions(provider: .assemblyAI, timestamps: true, speakers: true)
        XCTAssertEqual(TranscriptFormatter.render(transcript, options: o, language: .en),
                       "[00:01:02] Speaker A: Первый абзац.\n\n[01:02:05] Speaker B: Второй абзац.\n")
    }

    func testHoursAreTwoDigitsAndOverTenHours() {
        let o = TranscriptionOptions(provider: .groq, timestamps: true)
        let t = Transcript(paragraphs: [TranscriptParagraph(start: 0, end: 1, text: "a"),
                                        TranscriptParagraph(start: 36_000 + 59, end: 1, text: "b")])
        XCTAssertEqual(TranscriptFormatter.render(t, options: o, language: .ru), "[00:00:00] a\n\n[10:00:59] b\n")
    }
}
