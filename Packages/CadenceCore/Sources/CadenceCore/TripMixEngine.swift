/// A duration selection from the supplied, locally playable catalog.
public struct TripMixResult<Track> {
    /// Selected tracks in their original catalog order.
    public let tracks: [Track]
    /// Requested runtime, normalized to zero for a nonpositive request.
    public let targetSeconds: Int
    public let totalSeconds: Int
    /// Positive means the queue runs long; negative means it runs short.
    public var differenceSeconds: Int { totalSeconds - targetSeconds }
    /// The search had to limit the catalog or coarsen its duration bins.
    /// An approximate search can still produce a queue of exactly the requested length.
    public let usedApproximation: Bool
}

extension TripMixResult: Sendable where Track: Sendable {}

public enum TripMixEngine {
    // Match PlaybackQueue's capacity and cap dynamic programming work independently of catalog size.
    private static let queueCapacity = 1_000
    private static let transitionBudget = 6_000_000
    private static let maximumColumns = 72_000

    /// Selects whole tracks, without repeats or needing any network or playback state.
    ///
    /// Duration fit comes first. Equal distances prefer not overrunning, then higher summed
    /// preference (positive or negative), then fewer tracks, then stable input order. Supply
    /// zero for tracks with unknown durations. Nonpositive durations are ignored and, for a
    /// repeated ID, the first usable catalog entry is retained.
    ///
    /// An exact search is used whenever the distinct candidate count and duration range fit the
    /// work budget. Otherwise a bounded approximation competes against a greedy fit from the
    /// full catalog. A positive target and a usable track always return a nonempty mix, even if
    /// the shortest individual track runs longer than the trip.
    public static func fit<Track, ID: Hashable>(
        _ candidates: [Track],
        targetSeconds: Int,
        id: (Track) -> ID,
        durationSeconds: (Track) -> Int,
        preference: (Track) -> Int = { _ in 0 }
    ) -> TripMixResult<Track> {
        let target = max(0, targetSeconds)
        guard target > 0 else {
            return TripMixResult(tracks: [], targetSeconds: target, totalSeconds: 0, usedApproximation: false)
        }

        var seen = Set<ID>()
        var catalog: [Candidate<Track>] = []
        for (ordinal, track) in candidates.enumerated() {
            let seconds = durationSeconds(track)
            guard seconds > 0, seen.insert(id(track)).inserted else { continue }
            // A finite per-track score keeps the aggregate safe on every supported platform.
            let score = Int64(max(-1_000_000_000, min(1_000_000_000, preference(track))))
            catalog.append(Candidate(track: track, ordinal: ordinal, seconds: seconds, score: score))
        }
        guard !catalog.isEmpty else {
            return TripMixResult(tracks: [], targetSeconds: target, totalSeconds: 0, usedApproximation: false)
        }

        func result(_ choice: Choice<Track>, approximate: Bool) -> TripMixResult<Track> {
            TripMixResult(
                tracks: choice.tracks.sorted { $0.ordinal < $1.ordinal }.map(\.track),
                targetSeconds: target, totalSeconds: choice.total, usedApproximation: approximate
            )
        }

        // When every track fits, there is no better (longer) under-target set.
        if catalog.count <= queueCapacity {
            var remaining = target
            for candidate in catalog {
                if candidate.seconds <= remaining { remaining -= candidate.seconds }
                else { remaining = -1; break }
            }
            if remaining >= 0 {
                return result(Choice(tracks: catalog, total: target - remaining, score: 0), approximate: false)
            }
        }

        let preferred = catalog.sorted(by: preferredFirst)
        let byDuration = catalog.sorted {
            $0.seconds != $1.seconds ? $0.seconds > $1.seconds : preferredFirst($0, $1)
        }
        var best = Choice(tracks: [catalog[0]], total: catalog[0].seconds, score: catalog[0].score)
        for item in catalog.dropFirst() {
            if isBetter(item.seconds, item.score, 1, than: best.total, best.score, best.tracks.count, target: target) {
                best = Choice(tracks: [item], total: item.seconds, score: item.score)
            }
        }
        // If not even the shortest track fits, any multi-track result overshoots by more.
        if byDuration.last!.seconds > target { return result(best, approximate: false) }

        for order in [preferred, byDuration] {
            if let greedy = greedyFit(order, target: target),
               isBetter(greedy.total, greedy.score, greedy.tracks.count,
                        than: best.total, best.score, best.tracks.count, target: target) {
                best = greedy
            }
        }

        // A known playable result gives a safe upper bound for any alternative.
        let cap = saturatedAdd(target, error(best.total, from: target))
        let eligible = preferred.filter { $0.seconds <= cap }
        let limited = eligible.count > queueCapacity
        var pool = eligible
        if limited {
            // Preserve most high-ranked tracks, plus a spread of durations from the rest.
            let fixed = queueCapacity * 4 / 5
            pool = Array(eligible.prefix(fixed))
            let spread = eligible.dropFirst(fixed).sorted {
                $0.seconds != $1.seconds ? $0.seconds < $1.seconds : preferredFirst($0, $1)
            }
            let draws = queueCapacity - fixed
            for index in 0..<draws {
                // Double avoids overflow for enormous input arrays while evenly spanning the list.
                let position = Int(Double(index) / Double(draws - 1) * Double(spread.count - 1))
                pool.append(spread[position])
            }
        }
        pool.sort { $0.ordinal < $1.ordinal }

        let span = min(cap, pool.reduce(0) { saturatedAdd($0, $1.seconds) })
        let divisor = pool.reduce(0) { gcd($0, $1.seconds) }
        let columns = min(maximumColumns, transitionBudget / pool.count)
        // The greatest common divisor compresses exact-second states without rounding.
        let exactColumns = span / divisor
        let coarsened = exactColumns >= columns
        let step = coarsened ? max(divisor, ceilDiv(span, by: columns - 2)) : divisor
        let lastColumn = coarsened ? min(columns - 1, ceilDiv(span, by: step)) : exactColumns

        if let dynamic = fitBins(pool, cap: cap, target: target, step: step, lastColumn: lastColumn, round: coarsened),
           isBetter(dynamic.total, dynamic.score, dynamic.tracks.count,
                    than: best.total, best.score, best.tracks.count, target: target) {
            best = dynamic
        }
        return result(best, approximate: limited || coarsened)
    }

    private struct Candidate<Track> {
        let track: Track
        let ordinal: Int
        let seconds: Int
        let score: Int64
    }

    private struct Choice<Track> {
        let tracks: [Candidate<Track>]
        let total: Int
        let score: Int64
    }

    private static func preferredFirst<Track>(_ lhs: Candidate<Track>, _ rhs: Candidate<Track>) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        return lhs.ordinal < rhs.ordinal
    }

    private static func error(_ value: Int, from target: Int) -> Int {
        value >= target ? value - target : target - value
    }

    private static func isBetter(
        _ total: Int, _ score: Int64, _ count: Int,
        than oldTotal: Int, _ oldScore: Int64, _ oldCount: Int,
        target: Int
    ) -> Bool {
        let distance = error(total, from: target), oldDistance = error(oldTotal, from: target)
        if distance != oldDistance { return distance < oldDistance }
        if (total > target) != (oldTotal > target) { return total <= target }
        if score != oldScore { return score > oldScore }
        return count < oldCount
    }

    private static func greedyFit<Track>(_ order: [Candidate<Track>], target: Int) -> Choice<Track>? {
        var selected: [Candidate<Track>] = []
        var total = 0
        var score: Int64 = 0
        var skipped: [Candidate<Track>] = []
        for item in order {
            if selected.count < queueCapacity, item.seconds <= target - total {
                selected.append(item)
                total += item.seconds
                score += item.score
            } else {
                skipped.append(item)
            }
        }
        guard !selected.isEmpty else { return nil }
        // See if one more whole track gives a closer (slightly long) mix.
        if selected.count < queueCapacity {
            var extra: Candidate<Track>?
            var bestTotal = total
            var bestScore = score
            var bestCount = selected.count
            for item in skipped where item.seconds <= Int.max - total {
                let next = total + item.seconds
                if isBetter(next, score + item.score, selected.count + 1,
                            than: bestTotal, bestScore, bestCount, target: target) {
                    extra = item
                    bestTotal = next
                    bestScore = score + item.score
                    bestCount = selected.count + 1
                }
            }
            if let extra { selected.append(extra); total = bestTotal; score = bestScore }
        }
        return Choice(tracks: selected, total: total, score: score)
    }

    private static func fitBins<Track>(
        _ pool: [Candidate<Track>], cap: Int, target: Int, step: Int, lastColumn: Int, round: Bool
    ) -> Choice<Track>? {
        // Each row records only which columns were replaced by including that row's track.
        // Scanning rows backwards reconstructs a 0/1 subset even when the work arrays were
        // overwritten later. Time is O(rows * columns); the trace uses one bit per cell.
        let wordsPerRow = lastColumn / 64 + 1
        var trace = [UInt64](repeating: 0, count: pool.count * wordsPerRow)
        var score = [Int64](repeating: .min, count: lastColumn + 1)
        var total = [Int](repeating: 0, count: lastColumn + 1)
        var count = [Int](repeating: 0, count: lastColumn + 1)
        let widths = pool.map {
            let quotient = $0.seconds / step
            return round ? max(1, quotient + ($0.seconds % step >= ceilDiv(step, by: 2) ? 1 : 0)) : quotient
        }
        score[0] = 0
        var reachableThrough = 0
        for (row, item) in pool.enumerated() {
            let width = widths[row]
            guard width <= lastColumn else { continue }
            let upper = min(lastColumn, reachableThrough + width)
            for to in stride(from: upper, through: width, by: -1) {
                let from = to - width
                guard score[from] != .min, item.seconds <= cap - total[from] else { continue }
                let trialScore = score[from] + item.score
                let trialCount = count[from] + 1
                if trialScore > score[to] || (trialScore == score[to] && trialCount < count[to]) {
                    score[to] = trialScore
                    count[to] = trialCount
                    total[to] = total[from] + item.seconds
                    trace[row * wordsPerRow + to / 64] |= UInt64(1) << (to % 64)
                }
            }
            reachableThrough = upper
        }
        var bestColumn: Int?
        if lastColumn >= 1 {
            for column in 1...lastColumn where score[column] != .min {
                if let prior = bestColumn,
                   !isBetter(total[column], score[column], count[column],
                             than: total[prior], score[prior], count[prior], target: target) { continue }
                bestColumn = column
            }
        }
        guard let column = bestColumn else { return nil }
        var cursor = column
        var selected: [Candidate<Track>] = []
        for row in pool.indices.reversed() where cursor > 0 {
            let mask = UInt64(1) << (cursor % 64)
            if trace[row * wordsPerRow + cursor / 64] & mask != 0 {
                selected.append(pool[row])
                cursor -= widths[row]
            }
        }
        return Choice(tracks: selected, total: total[column], score: score[column])
    }

    private static func gcd(_ lhs: Int, _ rhs: Int) -> Int {
        var a = lhs, b = rhs
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }

    private static func ceilDiv(_ value: Int, by divisor: Int) -> Int {
        value / divisor + (value % divisor == 0 ? 0 : 1)
    }

    private static func saturatedAdd(_ lhs: Int, _ rhs: Int) -> Int {
        lhs > Int.max - rhs ? .max : lhs + rhs
    }
}
