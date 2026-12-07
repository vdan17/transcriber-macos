import Accelerate
import Foundation
import Core

/// The identification header of an Opus stream (RFC 7845 §5.1).
struct OpusHead: Equatable {
    var channels: Int
    /// Samples (at 48 kHz) to drop from the start of the decoder output.
    var preSkip: Int
    /// Sample rate of the original signal; informational only, decoding is always at 48 kHz.
    var inputRate: Int
    /// Gain to apply to the decoded signal, in Q7.8 dB.
    var outputGainQ8: Int
    var mappingFamily: Int

    static let magic = Array("OpusHead".utf8)

    /// Linear gain factor for `outputGainQ8`.
    var gainFactor: Float {
        outputGainQ8 == 0 ? 1 : Float(pow(10.0, Double(outputGainQ8) / (20.0 * 256.0)))
    }

    /// Parses the first packet of an Opus stream. Throws `unsupportedFormat` for layouts we do not decode.
    static func parse(_ packet: Data) throws -> OpusHead {
        let b = [UInt8](packet.prefix(19))
        guard b.count >= 19, Array(b[0..<8]) == magic else {
            throw TranscriberError.audioProcessingFailed(loc("damaged Opus header", "повреждён заголовок Opus"))
        }
        guard b[8] >> 4 == 0 else { throw TranscriberError.unsupportedFormat("Opus (version \(b[8]))") }
        let head = OpusHead(channels: Int(b[9]),
                            preSkip: Int(b[10]) | Int(b[11]) << 8,
                            inputRate: Int(b[12]) | Int(b[13]) << 8 | Int(b[14]) << 16 | Int(b[15]) << 24,
                            outputGainQ8: Int(Int16(bitPattern: UInt16(b[16]) | UInt16(b[17]) << 8)),
                            mappingFamily: Int(b[18]))
        // Family 0 is plain mono or stereo; anything else (surround, ambisonics) needs a mapping table.
        guard head.mappingFamily == 0, head.channels == 1 || head.channels == 2 else {
            throw TranscriberError.unsupportedFormat(
                loc("Opus with \(head.channels) channels, mapping \(head.mappingFamily)",
                    "Opus, каналов: \(head.channels), схема \(head.mappingFamily)"))
        }
        return head
    }
}

/// Duration of an Opus packet from its table-of-contents byte (RFC 6716 §3.1).
enum OpusPacket {
    /// Decoder output rate; all durations below are in samples at this rate.
    static let sampleRate = 48_000
    /// A packet never holds more than 120 ms.
    static let maxSamples = 5_760

    /// Samples per frame for a TOC configuration number (0...31).
    static func frameSamples(config: Int) -> Int {
        switch config {
        case 0...11:                       // SILK-only: 10, 20, 40, 60 ms per bandwidth
            return [480, 960, 1920, 2880][config % 4]
        case 12...15:                      // hybrid: 10, 20 ms
            return config % 2 == 0 ? 480 : 960
        default:                           // CELT-only: 2.5, 5, 10, 20 ms
            return [120, 240, 480, 960][config % 4]
        }
    }

    /// Total samples the packet decodes to, or nil if the packet is empty or malformed.
    static func sampleCount(_ packet: Data) -> Int? {
        guard let toc = packet.first else { return nil }
        let frameSize = frameSamples(config: Int(toc >> 3))
        let frames: Int
        switch toc & 0x03 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default:
            guard packet.count >= 2 else { return nil }
            frames = Int(packet[packet.startIndex + 1] & 0x3F)
        }
        let total = frames * frameSize
        return frames >= 1 && total <= maxSamples ? total : nil
    }
}

/// Converts decoded 48 kHz audio of 1 or 2 channels to mono 16 kHz, streaming.
///
/// Downmix is a plain average of the channels. Resampling is a linear-phase low-pass FIR
/// (windowed sinc, cut-off 7.2 kHz) followed by 3:1 decimation, aligned so that output sample n
/// sits exactly at input sample 3n (no delay), which keeps durations exact.
struct OpusResampler {
    static let factor = 3
    private static let taps = 161
    private static let half = (taps - 1) / 2

    private static let filter: [Float] = {
        let cutoff = 0.15                       // 7.2 kHz at 48 kHz
        var h = [Float](repeating: 0, count: taps)
        var sum: Float = 0
        for k in 0..<taps {
            let x = Double(k - half)
            let sinc = x == 0 ? 2 * cutoff : sin(2 * Double.pi * cutoff * x) / (Double.pi * x)
            let w = 0.42 - 0.5 * cos(2 * Double.pi * Double(k) / Double(taps - 1))
                + 0.08 * cos(4 * Double.pi * Double(k) / Double(taps - 1))
            h[k] = Float(sinc * w)
            sum += h[k]
        }
        return h.map { $0 / sum }
    }()

    private var pending = [Float](repeating: 0, count: OpusResampler.half)   // virtual leading silence

    /// Averages `channels` (all of equal length) into one signal and multiplies it by `gain`.
    static func downmix(_ channels: [UnsafePointer<Float>], count: Int, gain: Float) -> [Float] {
        var mono = [Float](repeating: 0, count: count)
        guard count > 0, let first = channels.first else { return mono }
        mono.withUnsafeMutableBufferPointer { out in
            out.baseAddress!.update(from: first, count: count)
            for c in channels.dropFirst() { vDSP_vadd(out.baseAddress!, 1, c, 1, out.baseAddress!, 1, vDSP_Length(count)) }
            var scale = gain / Float(channels.count)
            vDSP_vsmul(out.baseAddress!, 1, &scale, out.baseAddress!, 1, vDSP_Length(count))
        }
        return mono
    }

    /// Feeds mono 48 kHz samples; returns the 16 kHz samples that are ready.
    mutating func process(_ input: [Float]) -> [Float] {
        pending.append(contentsOf: input)
        return drain()
    }

    /// Flushes the filter tail by feeding silence; returns the remaining 16 kHz samples.
    mutating func finish() -> [Float] {
        pending.append(contentsOf: [Float](repeating: 0, count: Self.half + Self.factor))
        return drain()
    }

    private mutating func drain() -> [Float] {
        let taps = Self.taps
        guard pending.count >= taps else { return [] }
        let outCount = (pending.count - taps) / Self.factor + 1
        var out = [Float](repeating: 0, count: outCount)
        Self.filter.withUnsafeBufferPointer { f in
            vDSP_desamp(pending, vDSP_Stride(Self.factor), f.baseAddress!, &out,
                        vDSP_Length(outCount), vDSP_Length(taps))
        }
        pending.removeFirst(outCount * Self.factor)
        return out
    }
}
