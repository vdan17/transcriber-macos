import Foundation
import Core

/// One Ogg page (RFC 3533): the header fields we need plus the location of its payload.
struct OggPage: Equatable {
    static let capturePattern: [UInt8] = [0x4F, 0x67, 0x67, 0x53]   // "OggS"

    /// Offset of the page's first byte in the source data.
    let start: Int
    let headerType: UInt8
    /// Absolute granule position; -1 means "no packet ends on this page".
    let granule: Int64
    let serial: UInt32
    let sequence: UInt32
    let segmentTable: [UInt8]
    let payloadOffset: Int
    let payloadLength: Int

    var isContinued: Bool { headerType & 0x01 != 0 }
    var isFirst: Bool { headerType & 0x02 != 0 }
    var isLast: Bool { headerType & 0x04 != 0 }
    /// Offset of the first byte after the page.
    var end: Int { payloadOffset + payloadLength }
}

/// Low-level page parsing.
enum OggParser {
    /// Parses the page that starts exactly at `offset`. Returns nil if there is no complete,
    /// well-formed page header there.
    static func parsePage(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> OggPage? {
        guard offset >= 0, offset + 27 <= bytes.count else { return nil }
        guard bytes[offset] == 0x4F, bytes[offset + 1] == 0x67,
              bytes[offset + 2] == 0x67, bytes[offset + 3] == 0x53 else { return nil }
        guard bytes[offset + 4] == 0 else { return nil }                 // stream structure version
        let segmentCount = Int(bytes[offset + 26])
        let tableStart = offset + 27
        guard tableStart + segmentCount <= bytes.count else { return nil }
        let table = (0..<segmentCount).map { bytes[tableStart + $0] }
        let payloadLength = table.reduce(0) { $0 + Int($1) }
        let payloadOffset = tableStart + segmentCount
        guard payloadOffset + payloadLength <= bytes.count else { return nil }   // truncated page
        return OggPage(start: offset,
                       headerType: bytes[offset + 5],
                       granule: Int64(bitPattern: le(bytes, offset + 6, 8)),
                       serial: UInt32(le(bytes, offset + 14, 4)),
                       sequence: UInt32(le(bytes, offset + 18, 4)),
                       segmentTable: table,
                       payloadOffset: payloadOffset,
                       payloadLength: payloadLength)
    }

    /// Finds the next valid page at or after `offset`, skipping garbage (resynchronisation).
    static func findPage(_ bytes: UnsafeRawBufferPointer, from offset: Int) -> OggPage? {
        var i = max(0, offset)
        while i + 27 <= bytes.count {
            if bytes[i] == 0x4F, let page = parsePage(bytes, at: i) { return page }
            i += 1
        }
        return nil
    }

    private static func le(_ bytes: UnsafeRawBufferPointer, _ at: Int, _ count: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<count { v |= UInt64(bytes[at + i]) << UInt64(8 * i) }
        return v
    }
}

/// Reads the packets of the first logical Ogg stream in a file image.
///
/// Packets are rebuilt from the lacing values: a segment of 255 bytes means "the packet goes on",
/// and a packet may continue on the next page. Pages of other streams are skipped, and reading
/// stops at the end-of-stream page of the first stream (chained streams are not followed).
struct OggDemuxer {
    private let data: Data
    private var offset = 0
    private var serial: UInt32?
    private var finished = false
    private var partial = Data()
    private var inContinuation = false
    private var queue: [Data] = []
    private var queueHead = 0

    /// Number of damaged spots skipped so far (garbage between pages, broken continuations).
    private(set) var damagedSpots = 0

    init(data: Data) {
        self.data = data.startIndex == 0 ? data : Data(data)
    }

    /// The next complete packet of the stream, or nil at its end.
    mutating func nextPacket() -> Data? {
        while queueHead >= queue.count {
            queue.removeAll(keepingCapacity: true)
            queueHead = 0
            if finished || !readNextPage() { return nil }
        }
        defer { queueHead += 1 }
        return queue[queueHead]
    }

    /// Granule position of the last page of the first stream (walks page headers only).
    /// Nil if no page carries a valid position.
    static func finalGranule(of data: Data) -> Int64? {
        let image = data.startIndex == 0 ? data : Data(data)
        return image.withUnsafeBytes { bytes -> Int64? in
            var offset = 0
            var serial: UInt32?
            var last: Int64?
            while let page = OggParser.findPage(bytes, from: offset) {
                offset = page.end
                if serial == nil { serial = page.serial }
                guard page.serial == serial else { continue }
                if page.granule >= 0 { last = page.granule }
                if page.isLast { break }
            }
            return last
        }
    }

    // MARK: -

    /// Reads one page of our stream and queues the packets that end on it. False at the end.
    private mutating func readNextPage() -> Bool {
        let found = data.withUnsafeBytes { OggParser.findPage($0, from: offset) }
        guard let page = found else { finished = true; return false }
        if page.start != offset { damagedSpots += 1 }
        offset = page.end

        if serial == nil {
            guard page.isFirst else { damagedSpots += 1; return true }   // wait for a proper start
            serial = page.serial
        }
        guard page.serial == serial else { return true }

        var cursor = page.payloadOffset
        var skippingContinuation = false
        if page.isContinued {
            if !inContinuation { skippingContinuation = true; damagedSpots += 1 }   // start was lost
        } else if inContinuation {
            partial.removeAll(); inContinuation = false; damagedSpots += 1          // tail was lost
        }
        for lace in page.segmentTable {
            let length = Int(lace)
            if !skippingContinuation { partial.append(data[cursor..<(cursor + length)]) }
            cursor += length
            if lace < 255 {
                if skippingContinuation {
                    skippingContinuation = false
                } else {
                    queue.append(partial)
                    partial = Data()
                }
                inContinuation = false
            } else {
                inContinuation = !skippingContinuation
            }
        }
        if page.isLast { finished = true }
        return true
    }
}

/// What the first packet of a stream says about its codec.
enum OggCodec: Equatable {
    case opus
    case vorbis
    case other(String)

    static func identify(firstPacket p: Data) -> OggCodec {
        func starts(_ prefix: [UInt8]) -> Bool { p.count >= prefix.count && Array(p.prefix(prefix.count)) == prefix }
        if starts(Array("OpusHead".utf8)) { return .opus }
        if starts([0x01] + Array("vorbis".utf8)) { return .vorbis }
        if starts([0x7F] + Array("FLAC".utf8)) { return .other("Ogg FLAC") }
        if starts(Array("Speex   ".utf8)) { return .other("Ogg Speex") }
        if starts([0x80] + Array("theora".utf8)) { return .other("Ogg Theora") }
        return .other("Ogg")
    }
}
