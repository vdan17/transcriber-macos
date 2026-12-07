import XCTest
@testable import AudioPrep

final class OpusResamplerTests: XCTestCase {
    private func run(_ input: [Float]) -> [Float] {
        var r = OpusResampler()
        var out = r.process(input)
        out += r.finish()
        return out
    }

    func testImpulseKeepsItsPosition() {
        var input = [Float](repeating: 0, count: 4800)
        input[2400] = 1                       // at output sample 800
        let out = run(input)
        let peak = out.enumerated().max { abs($0.element) < abs($1.element) }!.offset
        XCTAssertEqual(peak, 800)
    }

    func testLengthIsInputOverThree() {
        let out = run([Float](repeating: 0.1, count: 4800))
        XCTAssertGreaterThanOrEqual(out.count, 1600)
        XCTAssertLessThanOrEqual(out.count, 1602)
    }

    func testPassesSpeechBandAndRemovesAliasingBand() {
        func rms(_ f: Double) -> Float {
            let input = (0..<48_000).map { Float(sin(2 * Double.pi * f * Double($0) / 48_000)) }
            let out = run(input)
            let body = out[1000..<(out.count - 1000)]
            return (body.map { $0 * $0 }.reduce(0, +) / Float(body.count)).squareRoot()
        }
        XCTAssertEqual(rms(1000), 0.7071, accuracy: 0.01)
        XCTAssertEqual(rms(4000), 0.7071, accuracy: 0.01)
        XCTAssertLessThan(rms(10_000), 0.01)     // would fold back below 8 kHz
    }

    func testStreamingMatchesOneShot() {
        let input = (0..<9600).map { Float(sin(Double($0) * 0.05)) }
        var r = OpusResampler()
        var chunked = [Float]()
        var i = 0
        for size in [100, 1, 777, 2000, 3, 4000, 2719] {
            chunked += r.process(Array(input[i..<(i + size)]))
            i += size
        }
        chunked += r.finish()
        let whole = run(input)
        XCTAssertEqual(chunked.count, whole.count)
        for (a, b) in zip(chunked, whole) { XCTAssertEqual(a, b, accuracy: 1e-6) }
    }
}
