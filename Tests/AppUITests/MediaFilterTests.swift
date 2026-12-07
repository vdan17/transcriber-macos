import XCTest
import Core
@testable import AppUI

final class MediaFilterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MediaFilterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { [dir] in try? FileManager.default.removeItem(at: dir!) }
    }

    private func file(_ name: String, _ bytes: [UInt8] = []) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func testContainersMacOSCannotOpenAreRejectedByExtension() throws {
        for ext in ["mkv", "webm", "avi", "wmv", "wma", "flv", "MKV"] {
            XCTAssertTrue(MediaFilter.isUnopenable(try file("a.\(ext)")), ext)
        }
        for ext in ["mp3", "m4a", "wav", "flac", "ogg", "opus", "mp4", "mov", "mpg", "ts"] {
            XCTAssertFalse(MediaFilter.isUnopenable(try file("a.\(ext)")), ext)
        }
    }

    func testOggVorbisIsRejectedButOggOpusIsNot() throws {
        func firstPage(_ codecHeader: [UInt8]) -> [UInt8] {
            Array("OggS".utf8) + [0, 2] + [UInt8](repeating: 0, count: 20) + [1, UInt8(codecHeader.count)] + codecHeader
        }
        let vorbis = try file("v.ogg", firstPage([0x01] + Array("vorbis".utf8) + [0, 0, 0, 0]))
        let opus = try file("o.ogg", firstPage(Array("OpusHead".utf8) + [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertTrue(MediaFilter.isUnopenable(vorbis))
        XCTAssertFalse(MediaFilter.isUnopenable(opus))
        XCTAssertTrue(MediaFilter.isUnopenable(try file("v.oga", firstPage([0x01] + Array("vorbis".utf8) + [0, 0, 0, 0]))))
        XCTAssertFalse(MediaFilter.isUnopenable(try file("tiny.ogg", [1, 2, 3])))
    }

    func testOpusExtensionsAreAccepted() throws {
        for ext in ["ogg", "oga", "opus"] { XCTAssertTrue(MediaFilter.isMedia(try file("a.\(ext)", [1])), ext) }
    }

    func testNoticeTextInBothLanguages() {
        UserDefaults.standard.set("en", forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: AppLanguage.defaultsKey) }
        XCTAssertEqual(MediaFilter.unopenableNotice(["a.mkv"]),
                       "“a.mkv” can't be opened: this format isn't supported. Convert it to one of the supported formats: mp3, m4a, wav, flac, ogg/opus, mp4, mov.")
        XCTAssertTrue(MediaFilter.unopenableNotice(["a.mkv", "b.avi"]).contains("a.mkv, b.avi"))
        UserDefaults.standard.set("ru", forKey: AppLanguage.defaultsKey)
        XCTAssertEqual(MediaFilter.unopenableNotice(["a.mkv"]),
                       "«a.mkv» не открыть: этот формат не поддерживается. Переведите его в один из поддерживаемых форматов: mp3, m4a, wav, flac, ogg/opus, mp4, mov.")
    }
}
