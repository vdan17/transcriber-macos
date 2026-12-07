import Accelerate

/// Builds the loudness envelope: one RMS value per fixed-size window of samples.
/// Works on raw Float32 samples with vDSP, so there is no per-sample Swift code.
struct EnergyMeter {
    private let window: Int
    private(set) var values: [Float] = []
    private var sumSquares: Float = 0
    private var filled = 0

    init(samplesPerWindow: Int) {
        window = max(1, samplesPerWindow)
    }

    /// Feed a block of samples; windows are cut by sample count, so they never drift.
    mutating func add(_ samples: UnsafePointer<Float>, count: Int) {
        var offset = 0
        while offset < count {
            let take = min(window - filled, count - offset)
            var s: Float = 0
            vDSP_svesq(samples + offset, 1, &s, vDSP_Length(take))
            sumSquares += s
            filled += take
            offset += take
            if filled == window { closeWindow() }
        }
    }

    /// Flush the last partial window (if any) and return the whole envelope.
    mutating func finish() -> [Float] {
        if filled > 0 { closeWindow() }
        return values
    }

    private mutating func closeWindow() {
        let rms = (sumSquares / Float(filled)).squareRoot()
        values.append(min(1, rms))
        sumSquares = 0
        filled = 0
    }
}
