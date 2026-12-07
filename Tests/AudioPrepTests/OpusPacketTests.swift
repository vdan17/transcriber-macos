import XCTest
import Core
@testable import AudioPrep

final class OpusPacketTests: XCTestCase {
    /// TOC byte: config in the top 5 bits, stereo flag, frame count code in the low 2 bits.
    private func toc(config: Int, code: Int, stereo: Bool = false) -> UInt8 {
        UInt8(config << 3 | (stereo ? 4 : 0) | code)
    }

    func testFrameDurationsPerConfiguration() {
        // SILK-only: 10/20/40/60 ms for narrow, medium and wide band.
        for base in [0, 4, 8] {
            XCTAssertEqual((0..<4).map { OpusPacket.frameSamples(config: base + $0) }, [480, 960, 1920, 2880])
        }
        // Hybrid: 10/20 ms for super-wide and full band.
        XCTAssertEqual([12, 13, 14, 15].map(OpusPacket.frameSamples), [480, 960, 480, 960])
        // CELT-only: 2.5/5/10/20 ms for each bandwidth.
        for base in [16, 20, 24, 28] {
            XCTAssertEqual((0..<4).map { OpusPacket.frameSamples(config: base + $0) }, [120, 240, 480, 960])
        }
    }

    func testOneFrameAndTwoFramePackets() {
        XCTAssertEqual(OpusPacket.sampleCount(Data([toc(config: 31, code: 0), 1, 2])), 960)       // CELT FB 20 ms
        XCTAssertEqual(OpusPacket.sampleCount(Data([toc(config: 3, code: 0, stereo: true), 1])), 2880)  // SILK 60 ms
        XCTAssertEqual(OpusPacket.sampleCount(Data([toc(config: 1, code: 1), 1, 2])), 1920)       // 2 x 20 ms
        XCTAssertEqual(OpusPacket.sampleCount(Data([toc(config: 30, code: 2), 1, 2])), 960)       // 2 x 10 ms
    }

    func testArbitraryFrameCountPackets() {
        XCTAssertEqual(OpusPacket.sampleCount(Data([toc(config: 31, code: 3), 0x03, 0])), 3 * 960)
        XCTAssertEqual(OpusPacket.sampleCount(Data([toc(config: 16, code: 3), UInt8(0x40 | 48), 0])), 48 * 120)   // 120 ms, flags ignored
        XCTAssertNil(OpusPacket.sampleCount(Data([toc(config: 31, code: 3), 0x00])))          // zero frames
        XCTAssertNil(OpusPacket.sampleCount(Data([toc(config: 31, code: 3), 0x07])))          // 140 ms is over the 120 ms limit
        XCTAssertNil(OpusPacket.sampleCount(Data([toc(config: 31, code: 3)])))                // count byte missing
    }

    func testEmptyPacketHasNoLength() {
        XCTAssertNil(OpusPacket.sampleCount(Data()))
    }

    func testOpusHeadParsing() throws {
        let head = try OpusHead.parse(Data(OggFixture.opusHead(channels: 2, preSkip: 3840, gain: 256)))
        XCTAssertEqual(head.channels, 2)
        XCTAssertEqual(head.preSkip, 3840)
        XCTAssertEqual(head.inputRate, 48_000)
        XCTAssertEqual(head.outputGainQ8, 256)
        XCTAssertEqual(head.gainFactor, 1.1220185, accuracy: 1e-5)          // +1 dB
        let quieter = try OpusHead.parse(Data(OggFixture.opusHead(gain: -512)))
        XCTAssertEqual(quieter.gainFactor, 0.7943282, accuracy: 1e-5)       // -2 dB
        XCTAssertEqual(try OpusHead.parse(Data(OggFixture.opusHead())).gainFactor, 1)
    }

    func testOpusHeadRejectsSurroundAndBadData() {
        XCTAssertThrowsError(try OpusHead.parse(Data(OggFixture.opusHead(channels: 6, family: 1)))) {
            guard case TranscriberError.unsupportedFormat = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try OpusHead.parse(Data(OggFixture.opusHead(channels: 3, family: 0))))
        XCTAssertThrowsError(try OpusHead.parse(Data(OggFixture.opusHead(channels: 1, family: 255))))
        XCTAssertThrowsError(try OpusHead.parse(Data([1, 2, 3])))
        var future = OggFixture.opusHead(); future[8] = 0x10
        XCTAssertThrowsError(try OpusHead.parse(Data(future)))
    }

    func testDownmixAveragesAllChannels() {
        let left: [Float] = [1, 0, 0.5], right: [Float] = [1, 1, -0.5]
        let mono = left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                OpusResampler.downmix([l.baseAddress!, r.baseAddress!], count: 3, gain: 1)
            }
        }
        XCTAssertEqual(mono, [1, 0.5, 0])
        let single = left.withUnsafeBufferPointer { OpusResampler.downmix([$0.baseAddress!], count: 3, gain: 2) }
        XCTAssertEqual(single, [2, 0, 1])
    }
}
