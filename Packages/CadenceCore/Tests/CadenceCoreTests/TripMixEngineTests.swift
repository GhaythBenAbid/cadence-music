import XCTest
@testable import CadenceCore

final class TripMixEngineTests: XCTestCase {
    private struct Entry: Equatable {
        var id: String
        var seconds: Int
        var preference: Int = 0
    }

    private func fit(_ entries: [Entry], _ targetSeconds: Int) -> TripMixResult<Entry> {
        TripMixEngine.fit(
            entries, targetSeconds: targetSeconds, id: \.id,
            durationSeconds: \.seconds, preference: \.preference
        )
    }

    func testFindsExactSubsetWhenGreedyWouldMiss() {
        let entries = [
            Entry(id: "preferred", seconds: 360, preference: 100),
            Entry(id: "one", seconds: 300),
            Entry(id: "two", seconds: 300)
        ]
        let result = fit(entries, 600)
        XCTAssertEqual(result.tracks.map(\.id), ["one", "two"])
        XCTAssertEqual(result.totalSeconds, 600)
        XCTAssertEqual(result.differenceSeconds, 0)
        XCTAssertFalse(result.usedApproximation)
    }

    func testChoosesCloserOvershootButPrefersShorterOnEqualDistance() {
        let shorter = Entry(id: "shorter", seconds: 90)
        let longer = Entry(id: "longer", seconds: 107, preference: 5)
        let tied = Entry(id: "tied", seconds: 110, preference: 100)
        XCTAssertEqual(fit([shorter, longer], 100).tracks, [longer])
        XCTAssertEqual(fit([shorter, longer], 100).differenceSeconds, 7)
        XCTAssertEqual(fit([shorter, tied], 100).tracks, [shorter])
        XCTAssertEqual(fit([shorter, tied], 100).differenceSeconds, -10)
    }

    func testPrefersHigherScoreForSameDurationAndKeepsCatalogOrder() {
        let entries = [
            Entry(id: "single", seconds: 90, preference: 1),
            Entry(id: "first", seconds: 50, preference: 2),
            Entry(id: "second", seconds: 40, preference: 8)
        ]
        XCTAssertEqual(fit(entries, 90).tracks.map(\.id), ["first", "second"])
        let tied = entries.map { Entry(id: $0.id, seconds: $0.seconds) }
        XCTAssertEqual(fit(tied, 90).tracks.map(\.id), ["single"])
    }

    func testUsesFirstValidIdentityAndDoesNotRepeatTracksToFillAQueue() {
        let catalog = [
            Song(id: "same", title: "Unknown duration"),
            Song(id: "same", title: "Usable", duration: 60),
            Song(id: "same", title: "Duplicate", duration: 60),
            Song(id: "empty", title: "Empty", duration: 0),
            Song(id: "broken", title: "Broken", duration: -40),
            Song(id: "other", title: "Other", duration: 30)
        ]
        let result = TripMixEngine.fit(
            catalog, targetSeconds: 150, id: \.id, durationSeconds: { $0.duration ?? 0 }
        )
        XCTAssertEqual(result.tracks.map(\.title), ["Usable", "Other"])
        XCTAssertEqual(result.differenceSeconds, -60)
        XCTAssertFalse(result.usedApproximation)
    }

    func testEmptyCatalogAndNonpositiveTargetReturnNoMix() {
        XCTAssertTrue(fit([], 1_000).tracks.isEmpty)
        XCTAssertEqual(fit([], 1_000).differenceSeconds, -1_000)
        XCTAssertTrue(fit([Entry(id: "unplayable", seconds: 0)], 1_000).tracks.isEmpty)
        for target in [0, -20, Int.min] {
            let result = fit([Entry(id: "ok", seconds: 60)], target)
            XCTAssertTrue(result.tracks.isEmpty)
            XCTAssertEqual(result.targetSeconds, 0)
            XCTAssertEqual(result.differenceSeconds, 0)
        }
    }

    func testReturnsShortestWholeTrackWhenNothingFitsUnderTheTarget() {
        let list = [Entry(id: "long", seconds: 200), Entry(id: "short", seconds: 50)]
        let result = fit(list, 10)
        XCTAssertEqual(result.tracks.map(\.id), ["short"])
        XCTAssertEqual(result.differenceSeconds, 40)
        XCTAssertFalse(result.usedApproximation)
    }

    func testHandlesExtremelyLargeDurationWithoutOverflow() {
        let list = [
            Entry(id: "long", seconds: Int.max - 7),
            Entry(id: "wouldOverflow", seconds: 9),
            Entry(id: "fits", seconds: 7)
        ]
        let result = fit(list, Int.max)
        XCTAssertEqual(result.tracks.map(\.id), ["long", "fits"])
        XCTAssertEqual(result.totalSeconds, Int.max)
        XCTAssertEqual(result.differenceSeconds, 0)
        XCTAssertTrue(result.usedApproximation)
    }

    func testLargeCatalogReturnsRepeatableQueueWithinPlaybackCapacity() {
        let tracks = (0..<1_080).map { Entry(id: String($0), seconds: 29, preference: $0 % 3) }
        let first = fit(tracks, 35_000), second = fit(tracks, 35_000)
        XCTAssertEqual(first.tracks, second.tracks)
        XCTAssertEqual(first.tracks.count, 1_000)
        XCTAssertEqual(Set(first.tracks.map(\.id)).count, first.tracks.count)
        XCTAssertEqual(first.totalSeconds, first.tracks.map(\.seconds).reduce(0, +))
        XCTAssertEqual(first.differenceSeconds, -6_000)
        XCTAssertTrue(first.usedApproximation)
    }

    func testExactSearchAgreesWithExhaustiveSearchOnSmallCatalogs() {
        func distance(_ total: Int, _ target: Int) -> Int { abs(total - target) }
        typealias Fit = (total: Int, score: Int, count: Int)
        func better(_ a: Fit, _ b: Fit, target: Int) -> Bool {
            if distance(a.total, target) != distance(b.total, target) {
                return distance(a.total, target) < distance(b.total, target)
            }
            if a.total != b.total { return a.total < b.total }
            if a.score != b.score { return a.score > b.score }
            return a.count < b.count
        }
        for seed in 1...40 {
            let list = (0..<8).map {
                Entry(id: String($0), seconds: 1 + (seed * 31 + $0 * 59 + $0 * $0) % 105,
                      preference: (seed * 13 + $0 * 19) % 17 - 8)
            }
            let target = 10 + seed * 7
            var expected: Fit?
            for mask in 1..<(1 << list.count) {
                let subset = list.enumerated().filter { (mask & (1 << $0.offset)) != 0 }.map(\.element)
                let trial = (subset.map(\.seconds).reduce(0, +), subset.map(\.preference).reduce(0, +), subset.count)
                if let prior = expected, !better(trial, prior, target: target) { continue }
                expected = trial
            }
            let result = fit(list, target)
            let expectedTotal = expected?.total
            XCTAssertEqual(result.totalSeconds, expectedTotal, "seed \(seed)")
            XCTAssertEqual(result.tracks.map(\.seconds).reduce(0, +), result.totalSeconds, "seed \(seed)")
            XCTAssertEqual(result.tracks.map(\.preference).reduce(0, +), expected?.score, "seed \(seed)")
            XCTAssertEqual(result.tracks.count, expected?.count, "seed \(seed)")
            XCTAssertEqual(Set(result.tracks.map(\.id)).count, result.tracks.count, "seed \(seed)")
            XCTAssertFalse(result.usedApproximation)
        }
    }
}
