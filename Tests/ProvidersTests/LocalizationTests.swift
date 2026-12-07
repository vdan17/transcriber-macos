import XCTest
import Core

extension XCTestCase {
    /// Sets (or clears, with nil) the interface language in the test process's defaults and restores
    /// the previous value when the test ends. The app's real preferences are never touched.
    func pinAppLanguage(_ language: AppLanguage?) {
        let defaults = UserDefaults.standard
        let key = AppLanguage.defaultsKey
        let previous = defaults.object(forKey: key)
        if let language { defaults.set(language.rawValue, forKey: key) } else { defaults.removeObject(forKey: key) }
        addTeardownBlock {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}

final class LocalizationTests: XCTestCase {
    func testDefaultsToEnglishWhenNothingIsStored() {
        pinAppLanguage(nil)
        XCTAssertEqual(AppLanguage.current, .en)
        XCTAssertFalse(AppLanguage.hasBeenChosen)
        XCTAssertEqual(loc("Cancel", "Отмена"), "Cancel")
    }

    func testUnknownStoredValueFallsBackToEnglish() {
        UserDefaults.standard.set("fr", forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey) }
        XCTAssertEqual(AppLanguage.current, .en)
        XCTAssertTrue(AppLanguage.hasBeenChosen)
    }

    func testRussianWhenChosen() {
        pinAppLanguage(.ru)
        XCTAssertEqual(AppLanguage.current, .ru)
        XCTAssertTrue(AppLanguage.hasBeenChosen)
        XCTAssertEqual(loc("Cancel", "Отмена"), "Отмена")
    }

    func testExplicitLanguageOverload() {
        XCTAssertEqual(loc("Cancel", "Отмена", .en), "Cancel")
        XCTAssertEqual(loc("Cancel", "Отмена", .ru), "Отмена")
    }

    func testLanguageNamesAreInTheirOwnLanguage() {
        XCTAssertEqual(AppLanguage.en.displayName, "English")
        XCTAssertEqual(AppLanguage.ru.displayName, "Русский")
    }

    func testErrorMessagesFollowTheLanguage() {
        pinAppLanguage(.en)
        XCTAssertEqual(TranscriberError.noAudioTrack.errorDescription, "The file has no audio track.")
        XCTAssertEqual(TranscriberError.cancelled.errorDescription, "Cancelled.")
        pinAppLanguage(.ru)
        XCTAssertEqual(TranscriberError.noAudioTrack.errorDescription, "В файле нет звуковой дорожки.")
    }

    func testSpokenLanguageAutoLabelFollowsTheLanguage() {
        pinAppLanguage(.en)
        XCTAssertEqual(SpokenLanguage.auto.displayName, "Detect automatically")
        pinAppLanguage(.ru)
        XCTAssertEqual(SpokenLanguage.auto.displayName, "Определить автоматически")
    }
}
