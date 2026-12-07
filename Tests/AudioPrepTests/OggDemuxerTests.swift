import XCTest
import Core
@testable import AudioPrep

/// Builds tiny synthetic Ogg streams byte by byte, so no binary fixtures are needed.
enum OggFixture {
    /// One page. `packets` are laced the usual way; with `continuing` the first bytes
    /// belong to a packet that started on the previous page, and `unfinished` leaves the last
    /// packet open (its last lacing value is 255 and it goes on in the next page).
    static func page(serial: UInt32 = 1, sequence: UInt32 = 0, granule: Int64 = 0, flags: UInt8 = 0,
                     packets: [[UInt8]], unfinished: Bool = false) -> [UInt8] {
        var table: [UInt8] = []
        var payload: [UInt8] = []
        for (index, packet) in packets.enumerated() {
            var remaining = packet.count
            while remaining >= 255 { table.append(255); remaining -= 255 }
            let open = unfinished && index == packets.count - 1
            if !open { table.append(UInt8(remaining)) }   // an open packet ends on a 255 lace
            payload += packet
        }
        var bytes: [UInt8] = Array("OggS".utf8) + [0, flags]
        bytes += le(UInt64(bitPattern: granule), 8) + le(UInt64(serial), 4) + le(UInt64(sequence), 4)
        bytes += [0, 0, 0, 0]                              // CRC (not checked)
        bytes += [UInt8(table.count)] + table + payload
        return bytes
    }

    static func le(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8((value >> UInt64(8 * $0)) & 0xFF) } }

    static func opusHead(channels: UInt8 = 1, preSkip: UInt16 = 312, gain: Int16 = 0, family: UInt8 = 0) -> [UInt8] {
        var head: [UInt8] = Array("OpusHead".utf8)
        head += [1, channels]
        head += le(UInt64(preSkip), 2)
        head += le(48_000, 4)
        head += le(UInt64(UInt16(bitPattern: gain)), 2)
        head.append(family)
        return head
    }
}

final class OggDemuxerTests: XCTestCase {
    private func packets(_ bytes: [UInt8]) -> [[UInt8]] {
        var demuxer = OggDemuxer(data: Data(bytes))
        var result: [[UInt8]] = []
        while let p = demuxer.nextPacket() { result.append([UInt8](p)) }
        return result
    }

    func testParsesPageHeader() {
        let bytes = OggFixture.page(serial: 0xAABBCCDD, sequence: 7, granule: 123_456, flags: 0x06,
                                    packets: [[1, 2, 3], [4, 5]])
        bytes.withUnsafeBytes {
            let page = OggParser.parsePage($0, at: 0)
            XCTAssertEqual(page?.serial, 0xAABBCCDD)
            XCTAssertEqual(page?.sequence, 7)
            XCTAssertEqual(page?.granule, 123_456)
            XCTAssertEqual(page?.isFirst, true)
            XCTAssertEqual(page?.isLast, true)
            XCTAssertEqual(page?.isContinued, false)
            XCTAssertEqual(page?.segmentTable, [3, 2])
            XCTAssertEqual(page?.payloadLength, 5)
            XCTAssertEqual(page?.end, bytes.count)
        }
    }

    func testNegativeGranuleMeansNoPacketEnds() {
        let bytes = OggFixture.page(granule: -1, packets: [[1]])
        bytes.withUnsafeBytes { XCTAssertEqual(OggParser.parsePage($0, at: 0)?.granule, -1) }
    }

    func testRejectsBadCaptureVersionAndTruncation() {
        var bytes = OggFixture.page(packets: [[1, 2, 3, 4]])
        bytes.withUnsafeBytes { XCTAssertNotNil(OggParser.parsePage($0, at: 0)) }
        let truncated = Array(bytes.dropLast())
        truncated.withUnsafeBytes { XCTAssertNil(OggParser.parsePage($0, at: 0)) }
        bytes[4] = 1                                           // unknown structure version
        bytes.withUnsafeBytes { XCTAssertNil(OggParser.parsePage($0, at: 0)) }
        bytes[0] = 0x58
        bytes.withUnsafeBytes { XCTAssertNil(OggParser.parsePage($0, at: 0)) }
    }

    func testFindPageSkipsGarbage() {
        let bytes: [UInt8] = [0x4F, 0x67, 9, 9, 9] + OggFixture.page(packets: [[1]])
        bytes.withUnsafeBytes { XCTAssertEqual(OggParser.findPage($0, from: 0)?.start, 5) }
    }

    func testSeveralPacketsOnOnePage() {
        let bytes = OggFixture.page(flags: 0x02, packets: [[1], [2, 2], [3, 3, 3]])
        XCTAssertEqual(packets(bytes), [[1], [2, 2], [3, 3, 3]])
    }

    func testPacketSpanningThreePages() {
        let big = (0..<600).map { UInt8($0 % 251) }                    // laces 255, 255, 90
        let bytes = OggFixture.page(flags: 0x02, packets: [Array(big[0..<510])], unfinished: true)
            + OggFixture.page(sequence: 1, flags: 0x01, packets: [Array(big[510..<600]), [9, 9]])
        XCTAssertEqual(packets(bytes), [big, [9, 9]])

        // A page that is entirely continuation (all 255 laces) in the middle.
        let huge = (0..<1000).map { UInt8($0 % 241) }
        let spanning = OggFixture.page(flags: 0x02, packets: [Array(huge[0..<255])], unfinished: true)
            + OggFixture.page(sequence: 1, flags: 0x01, packets: [Array(huge[255..<765])], unfinished: true)
            + OggFixture.page(sequence: 2, flags: 0x01, packets: [Array(huge[765..<1000])])
        XCTAssertEqual(packets(spanning), [huge])
    }

    func testPacketOfExactly255BytesEndsWithZeroLace() {
        let exact = [UInt8](repeating: 7, count: 255)
        let bytes = OggFixture.page(flags: 0x02, packets: [exact, [1]])
        XCTAssertEqual(packets(bytes), [exact, [1]])
    }

    func testOtherStreamsAreSkippedAndEndOfStreamStopsReading() {
        let bytes = OggFixture.page(serial: 1, flags: 0x02, packets: [[1]])
            + OggFixture.page(serial: 2, flags: 0x02, packets: [[99]])
            + OggFixture.page(serial: 1, sequence: 1, flags: 0x04, packets: [[2]])
            + OggFixture.page(serial: 3, flags: 0x02, packets: [[77]])      // chained stream, not followed
        XCTAssertEqual(packets(bytes), [[1], [2]])
    }

    func testLostStartOfContinuationIsDropped() {
        let bytes = OggFixture.page(flags: 0x02, packets: [[1]])
            + OggFixture.page(sequence: 5, flags: 0x01, packets: [[8, 8, 8], [2]])   // continues a lost packet
        var demuxer = OggDemuxer(data: Data(bytes))
        XCTAssertEqual(demuxer.nextPacket().map { [UInt8]($0) }, [1])
        XCTAssertEqual(demuxer.nextPacket().map { [UInt8]($0) }, [2])
        XCTAssertNil(demuxer.nextPacket())
        XCTAssertEqual(demuxer.damagedSpots, 1)
    }

    func testFinalGranuleIsFromLastPageOfFirstStream() {
        let bytes = OggFixture.page(serial: 1, granule: 0, flags: 0x02, packets: [[1]])
            + OggFixture.page(serial: 2, granule: 999, flags: 0x02, packets: [[1]])
            + OggFixture.page(serial: 1, sequence: 1, granule: 4800, packets: [[1]])
            + OggFixture.page(serial: 1, sequence: 2, granule: 9000, flags: 0x04, packets: [[1]])
        XCTAssertEqual(OggDemuxer.finalGranule(of: Data(bytes)), 9000)
        XCTAssertNil(OggDemuxer.finalGranule(of: Data([1, 2, 3])))
    }

    func testCodecIdentification() {
        XCTAssertEqual(OggCodec.identify(firstPacket: Data(OggFixture.opusHead())), .opus)
        XCTAssertEqual(OggCodec.identify(firstPacket: Data([0x01] + Array("vorbis".utf8) + [0, 0])), .vorbis)
        XCTAssertEqual(OggCodec.identify(firstPacket: Data([0x7F] + Array("FLAC".utf8))), .other("Ogg FLAC"))
        XCTAssertEqual(OggCodec.identify(firstPacket: Data([1, 2, 3])), .other("Ogg"))
    }
}
