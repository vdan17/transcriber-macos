import XCTest
@testable import Providers

final class DeepgramCleanupTests: XCTestCase {

    func testDoubledCommasCollapse() {
        XCTAssertEqual(DeepgramCleanup.clean("Ну,, я думаю,,, что да."), "Ну, я думаю, что да.")
    }

    func testDoubledSpacesAndSpaceBeforePunctuationCollapse() {
        XCTAssertEqual(DeepgramCleanup.clean("Привет  мир ,  как дела ?"), "Привет мир, как дела?")
        XCTAssertEqual(DeepgramCleanup.clean("Да  ,, нет  ."), "Да, нет.")
    }

    func testPlainTextUntouched() {
        let text = "Обычный текст, без проблем. И ещё: всё хорошо!"
        XCTAssertEqual(DeepgramCleanup.clean(text), text)
    }
}
