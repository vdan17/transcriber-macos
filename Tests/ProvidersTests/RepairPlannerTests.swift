import XCTest
@testable import Providers

final class RepairPlannerTests: XCTestCase {
    private func seg(_ start: Double, _ end: Double, _ text: String) -> WhisperSegment {
        WhisperSegment(start: start, end: end, text: text, avgLogprob: -0.3, noSpeechProb: 0.02, compressionRatio: 1.2)
    }

    func testSuspiciousDetection() {
        XCTAssertTrue(RepairPlanner.isSuspicious(seg(0, 1.5, "")))
        XCTAssertTrue(RepairPlanner.isSuspicious(seg(0, 20, "   ")))
        XCTAssertFalse(RepairPlanner.isSuspicious(seg(0, 1.4, "")))                       // empty but short
        XCTAssertTrue(RepairPlanner.isSuspicious(seg(0, 10, "Да.")))                      // 10 s, 3 characters: 0.3 chars/s
        XCTAssertFalse(RepairPlanner.isSuspicious(seg(0, 10, String(repeating: "а", count: 25))))   // 2.5 chars/s
        XCTAssertFalse(RepairPlanner.isSuspicious(seg(0, 5, "Да.")))                      // not longer than 6 s
        XCTAssertFalse(RepairPlanner.isSuspicious(seg(0, 6, "Да.")))                      // exactly 6 s is not "longer"
        XCTAssertFalse(RepairPlanner.isSuspicious(seg(0, 8, "Нормальный плотный текст сегмента.")))
    }

    func testHolesAreMergedWhenCloserThanOneSecond() {
        let segs = [seg(0, 5, "Речь."), seg(5, 15, ""), seg(15.5, 25, ""), seg(25, 30, "Речь."), seg(30, 31.9, ""),
                    seg(32.9, 40, ""), seg(41, 45, "Речь.")]
        let holes = RepairPlanner.findHoles(in: segs)
        // 5-15 and 15.5-25 (gap 0.5) are merged. 30-31.9 is empty but 1.9 s >= 1.5, so it is a hole; 32.9 follows a gap of exactly 1.0, so it is a separate hole.
        XCTAssertEqual(holes, [RepairPlanner.Hole(start: 5, end: 25, segmentIndices: [1, 2]),
                               RepairPlanner.Hole(start: 30, end: 31.9, segmentIndices: [4]),
                               RepairPlanner.Hole(start: 32.9, end: 40, segmentIndices: [5])])
    }

    func testMergeStopsAtMaxDuration() {
        let segs = (0..<20).map { seg(Double($0) * 10, Double($0) * 10 + 10, "") }   // 200 s of consecutive empty segments
        let holes = RepairPlanner.findHoles(in: segs)
        XCTAssertGreaterThan(holes.count, 1)
        XCTAssertTrue(holes.allSatisfy { $0.duration <= RepairPlanner.maxMergedDuration })
    }

    func testLimitKeepsLongestInTimeOrder() {
        let holes = (0..<5).map { RepairPlanner.Hole(start: Double($0) * 100, end: Double($0) * 100 + Double($0 + 2), segmentIndices: [$0]) }
        let limited = RepairPlanner.limit(holes, to: 2)
        XCTAssertEqual(limited.map(\.start), [300, 400])
        XCTAssertEqual(RepairPlanner.limit(holes, to: 40).count, 5)
    }

    func testClipRangeClampedToRecording() {
        let hole = RepairPlanner.Hole(start: 0.5, end: 99.5, segmentIndices: [0])
        let r = RepairPlanner.clipRange(for: hole, audioDuration: 100)
        XCTAssertEqual(r.start, 0)
        XCTAssertEqual(r.end, 100)
        let r2 = RepairPlanner.clipRange(for: RepairPlanner.Hole(start: 50, end: 60, segmentIndices: [0]), audioDuration: 600)
        XCTAssertEqual(r2.start, 49)
        XCTAssertEqual(r2.end, 61)
    }

    func testAcceptUsesMidpointRule() {
        let hole = RepairPlanner.Hole(start: 10, end: 20, segmentIndices: [0])
        let got = RepairPlanner.accept([
            seg(9.0, 9.9, "запас слева"),        // midpoint 9.45 < 9.5: no
            seg(9.0, 10.5, "на границе"),        // midpoint 9.75: yes
            seg(12, 15, "внутри"),
            seg(15, 15.5, ""),                   // empty: no
            seg(19.5, 21.5, "на правой границе"),// midpoint 20.5: yes
            seg(20.4, 21.0, "запас справа"),     // midpoint 20.7 > 20.5: no
        ], for: hole)
        XCTAssertEqual(got.map(\.text), ["на границе", "внутри", "на правой границе"])
    }

    func testApplyReplacesHoleAndKeepsOrder() {
        let segs = [seg(0, 5, "А"), seg(5, 15, ""), seg(15, 25, ""), seg(25, 30, "Б")]
        let hole = RepairPlanner.Hole(start: 5, end: 25, segmentIndices: [1, 2])
        let out = RepairPlanner.apply(holes: [hole], replacements: [[seg(6, 12, "в1"), seg(13, 24, "в2")]], to: segs)
        XCTAssertEqual(out.map(\.text), ["А", "в1", "в2", "Б"])
    }

    func testApplyEmptyRepairDropsEmptyButKeepsSparseText() {
        let segs = [seg(0, 5, "А"), seg(5, 15, ""), seg(15, 30, "Да."), seg(30, 35, "Б")]
        let hole = RepairPlanner.Hole(start: 5, end: 30, segmentIndices: [1, 2])
        let out = RepairPlanner.apply(holes: [hole], replacements: [[]], to: segs)
        XCTAssertEqual(out.map(\.text), ["А", "Да.", "Б"])   // empty segment dropped, sparse text kept
    }

    func testMergedHoleAbsorbsNormalSegmentBetween() {
        // Holes 5-15 and 15.9-26 are closer than 1 s; a short normal segment sits between them.
        let segs = [seg(0, 5, "А"), seg(5, 15, ""), seg(15.1, 15.8, "Да"), seg(15.9, 26, ""), seg(26, 30, "Б")]
        let holes = RepairPlanner.findHoles(in: segs)
        XCTAssertEqual(holes, [RepairPlanner.Hole(start: 5, end: 26, segmentIndices: [1, 3], absorbedIndices: [2])])

        // Repair succeeded: the "Да" segment is replaced by the repair text, so nothing is duplicated.
        let fixed = RepairPlanner.apply(holes: holes, replacements: [[seg(6, 25, "Да, вот полный текст дыры.")]], to: segs)
        XCTAssertEqual(fixed.map(\.text), ["А", "Да, вот полный текст дыры.", "Б"])

        // Repair is empty: empty segments are dropped and the absorbed "Да" segment is restored.
        let notFixed = RepairPlanner.apply(holes: holes, replacements: [[]], to: segs)
        XCTAssertEqual(notFixed.map(\.text), ["А", "Да", "Б"])
    }

    func testUnmergedHoleHasNoAbsorbedSegments() {
        let segs = [seg(0, 5, "А"), seg(5, 15, ""), seg(15, 20, "Б")]
        XCTAssertEqual(RepairPlanner.findHoles(in: segs).first?.absorbedIndices, [])
    }
}
