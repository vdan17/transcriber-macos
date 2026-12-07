import Foundation

/// Repairs "holes": Groq sometimes returns a 10-27 second segment with empty text although speech is present.
/// Holes are located, cut out of the recording and re-submitted. Pure logic, no network.
enum RepairPlanner {

    struct Hole: Equatable {
        var start: TimeInterval
        var end: TimeInterval
        /// Indices of the suspicious segments in the overall list.
        var segmentIndices: [Int]
        /// Normal segments that fall inside a merged hole: the repair covers their time span, so they are replaced together with the hole.
        var absorbedIndices: [Int] = []
        var duration: TimeInterval { end - start }
    }

    /// An empty segment at least this long counts as a hole.
    static let minEmptyDuration: TimeInterval = 1.5
    /// A longer segment with too little text also counts as a hole.
    static let sparseMinDuration: TimeInterval = 6
    static let sparseMinCharsPerSecond = 2.0
    /// Holes closer together than this are merged.
    static let mergeGap: TimeInterval = 1.0
    /// ...but a merged hole may not exceed this, so the clip to re-send stays small.
    static let maxMergedDuration: TimeInterval = 120
    /// Audio padding around a hole when cutting the clip.
    static let clipPadding: TimeInterval = 1.0
    /// Only segments from the retry response whose midpoint is within this distance of the hole bounds are accepted.
    static let acceptTolerance: TimeInterval = 0.5

    static func isSuspicious(_ seg: WhisperSegment) -> Bool {
        let duration = seg.end - seg.start
        let chars = seg.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        if chars == 0 { return duration >= minEmptyDuration }
        return duration > sparseMinDuration && Double(chars) / duration < sparseMinCharsPerSecond
    }

    /// Finds holes in segments (sorted by time) and merges nearby ones.
    static func findHoles(in segments: [WhisperSegment]) -> [Hole] {
        var holes: [Hole] = []
        for (i, seg) in segments.enumerated() where isSuspicious(seg) {
            if var last = holes.last, seg.start - last.end < mergeGap,
               max(last.end, seg.end) - last.start <= maxMergedDuration {
                last.end = max(last.end, seg.end)
                last.segmentIndices.append(i)
                holes[holes.count - 1] = last
            } else {
                holes.append(Hole(start: seg.start, end: seg.end, segmentIndices: [i]))
            }
        }
        // Non-suspicious segments that fall inside a merged hole.
        for h in holes.indices {
            let hole = holes[h]
            let inside = segmentsInside(hole, segments).filter { !hole.segmentIndices.contains($0) }
            holes[h].absorbedIndices = inside
        }
        return holes
    }

    private static func segmentsInside(_ hole: Hole, _ segments: [WhisperSegment]) -> [Int] {
        segments.indices.filter { segments[$0].start >= hole.start && segments[$0].end <= hole.end }
    }

    /// At most `cap` holes per job: keeps the longest, returned in time order.
    static func limit(_ holes: [Hole], to cap: Int) -> [Hole] {
        guard holes.count > cap else { return holes }
        return holes.sorted { $0.duration > $1.duration }.prefix(cap).sorted { $0.start < $1.start }
    }

    /// The clip range to cut for a hole.
    static func clipRange(for hole: Hole, audioDuration: TimeInterval) -> (start: TimeInterval, end: TimeInterval) {
        (max(0, hole.start - clipPadding), min(audioDuration, hole.end + clipPadding))
    }

    /// Keeps segments with text whose midpoint lies inside the hole, from the response for the cut clip
    /// (times already in recording scale). Words from the edge padding already exist in neighbouring segments, so nothing is duplicated.
    static func accept(_ segments: [WhisperSegment], for hole: Hole) -> [WhisperSegment] {
        segments.filter { seg in
            guard !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            let mid = (seg.start + seg.end) / 2
            return mid >= hole.start - acceptTolerance && mid <= hole.end + acceptTolerance
        }
    }

    /// Substitutes repaired segments for holes. `replacements[i]` corresponds to `holes[i]`.
    /// If a repair is empty, the hole's empty segments are dropped, while partial segments with text and absorbed normal ones are kept.
    static func apply(holes: [Hole], replacements: [[WhisperSegment]], to segments: [WhisperSegment]) -> [WhisperSegment] {
        var removed = Set<Int>()
        var added: [WhisperSegment] = []
        for (hole, replacement) in zip(holes, replacements) {
            if replacement.isEmpty {
                for i in hole.segmentIndices
                where segments[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    removed.insert(i)
                }
            } else {
                removed.formUnion(hole.segmentIndices)
                removed.formUnion(hole.absorbedIndices)
                added.append(contentsOf: replacement)
            }
        }
        let kept = segments.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
        // Stable sort: ties on `start` keep their original order via the index.
        return (kept + added).enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
    }
}
