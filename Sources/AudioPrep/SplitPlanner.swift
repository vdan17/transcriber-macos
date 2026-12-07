import Foundation

/// Pure logic: decides where to cut a long recording. No file access, easy to reason about.
enum SplitPlanner {
    /// Length of the quiet stretch we look for, seconds.
    static let quietStretch: TimeInterval = 0.5
    /// How far before the hard limit we are willing to look for a pause, seconds.
    static let searchBack: TimeInterval = 30
    /// No chunk may be shorter than this, seconds.
    static let minChunk: TimeInterval = 1

    /// Returns cut times (seconds) in ascending order. Every piece is <= `maxChunk`
    /// and >= `minChunk` (as long as `maxChunk` is sane).
    static func cutPoints(duration: TimeInterval, maxChunk: TimeInterval,
                          energy: [Float], step: TimeInterval) -> [TimeInterval] {
        let maxC = max(maxChunk, 2 * minChunk)
        var cuts: [TimeInterval] = []
        var prev: TimeInterval = 0
        while duration - prev > maxC + 1e-9 {
            let target = prev + maxC
            // Never cut so late that the remaining tail would be shorter than minChunk.
            let upper = min(target, duration - minChunk)
            // For tiny limits the window shrinks to a quarter of the limit.
            let lower = max(target - min(searchBack, maxC / 4), prev + minChunk)
            var cut = upper
            if !energy.isEmpty, step > 0,
               let quiet = quietestMoment(energy: energy, step: step, lower: lower, upper: upper) {
                cut = quiet
            }
            cuts.append(cut)
            prev = cut
        }
        return cuts
    }

    /// Middle of the quietest 0.5 s stretch fully inside [lower, upper], or nil if none fits.
    static func quietestMoment(energy: [Float], step: TimeInterval,
                               lower: TimeInterval, upper: TimeInterval) -> TimeInterval? {
        let n = max(1, Int((quietStretch / step).rounded()))
        guard energy.count >= n else { return nil }
        let first = max(0, Int((lower / step - 1e-9).rounded(.up)))
        let last = min(energy.count - n, Int(((upper - quietStretch) / step + 1e-9).rounded(.down)))
        guard first <= last else { return nil }

        // Prefix sums: mean energy of any stretch in O(1).
        var prefix = [Double](repeating: 0, count: energy.count + 1)
        for i in 0..<energy.count { prefix[i + 1] = prefix[i] + Double(energy[i]) }
        func mean(_ i: Int) -> Double { (prefix[i + n] - prefix[i]) / Double(n) }

        var best = first
        var bestValue = mean(first)
        for i in first...last {
            let v = mean(i)
            if v < bestValue { best = i; bestValue = v }
        }
        // In digital silence many stretches tie; cut in the middle of that plateau,
        // not at its edge where a word might start.
        var end = best
        while end + 1 <= last, mean(end + 1) <= bestValue + 1e-7 { end += 1 }

        let centre = (Double(best + end) / 2) * step + quietStretch / 2
        return min(max(centre, lower), upper)
    }
}
