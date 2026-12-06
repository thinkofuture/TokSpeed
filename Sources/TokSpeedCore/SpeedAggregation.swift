import Foundation

/// A single measured model call (or whole-turn interval for sources like Cursor)
/// belonging to a specific session, used for multi-session aggregation.
///
/// `startedAt`..`completedAt` represents the call's wall-clock active span so
/// concurrent sessions with long TTFT / short stream bursts still register as
/// overlapping, while `rate` preserves each call's measured generation speed.
struct CallInterval: Equatable {
    let sessionID: String
    let startedAt: Date
    let completedAt: Date
    let output: Int64
    let rate: Double
    let isPending: Bool

    init(sessionID: String,
         startedAt: Date,
         completedAt: Date,
         output: Int64,
         rate: Double? = nil,
         isPending: Bool = false) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.output = output
        let dur = completedAt.timeIntervalSince(startedAt)
        self.rate = rate ?? (dur > 0 ? Double(output) / dur : 0)
        self.isPending = isPending
    }

    var duration: TimeInterval { completedAt.timeIntervalSince(startedAt) }
    var speed: Double { rate }

    var isValid: Bool {
        startedAt.timeIntervalSinceReferenceDate.isFinite
            && completedAt.timeIntervalSinceReferenceDate.isFinite
            && completedAt > startedAt
            && output > 0
            && rate.isFinite
            && rate > 0
    }
}

struct AggregateThroughputResult: Equatable {
    let speed: Double
    let output: Double
    let unionDuration: TimeInterval
    let peakConcurrency: Int
    let sessionCount: Int
}

/// Pure multi-session throughput aggregator shared by all speed readers.
///
/// Key invariants:
/// 1. Live combined speed sums the current-turn speeds of genuinely active sessions
///    (excluding finished/idle sessions, waiting sessions without current-turn speed,
///    and stale silent sessions), matching the exact sum of active sub-rows.
/// 2. History aggregation integrates instantaneous concurrent rates `R(t) = sum(rate_i)`
///    over the active union `⋃ [startedAt_i, completedAt_i]`. Single-session and strictly
///    serial calls keep exact per-call speeds with `concurrency == 1`, while overlapping
///    concurrent sessions scale linearly (`rate_1 + rate_2 + ...`) with `concurrency == N`.
enum SpeedAggregator {
    /// Rolling window for interval-only fallback when active sessions lack live speed.
    static let liveWindowSeconds: TimeInterval = 60
    /// Maximum age since last activity for a `.runningTool` session to keep contributing live speed.
    static let activeContributionFreshnessSeconds: TimeInterval = 120
    /// Maximum age since last activity for a `.generating` session to contribute live speed.
    static let generatingContributionFreshnessSeconds: TimeInterval = 5 * 60
    /// Maximum time slice for a long continuous overlapping cluster on the history chart.
    static let clusterBucketSeconds: TimeInterval = 30

    /// Computes time-weighted combined throughput over `intervals`, optionally clipped to `[windowStart, windowEnd]`.
    ///
    /// For sources where `rate == output / (completedAt - startedAt)` (Codex, Claude, Cursor, Pi, Qwen),
    /// `sum(rate_i * clippedDuration_i) / unionDuration` reduces algebraically to `sum(clippedOutput_i) / unionDuration`.
    /// For streaming-basis sources with TTFT (Antigravity, OpenCode, Hermes, LM Studio), using wall-clock
    /// `[requestStart, completedAt]` with `rate = streamTPS` preserves exact streaming rates while accurately
    /// capturing multi-session concurrency without short-stream misalignment or E2E-fallback dilution.
    static func intervalUnionThroughput(
        intervals: [CallInterval],
        windowStart: Date? = nil,
        windowEnd: Date? = nil
    ) -> AggregateThroughputResult? {
        if let windowStart, let windowEnd, windowEnd <= windowStart {
            return nil
        }

        struct ClippedSlice {
            let start: TimeInterval
            let end: TimeInterval
            let sessionID: String
        }

        var slices: [ClippedSlice] = []
        slices.reserveCapacity(intervals.count)
        var totalOutput = 0.0
        var totalRateDuration = 0.0
        var distinctSessions = Set<String>()

        let wStart = windowStart?.timeIntervalSinceReferenceDate
        let wEnd = windowEnd?.timeIntervalSinceReferenceDate

        for interval in intervals where interval.isValid {
            let rawStart = interval.startedAt.timeIntervalSinceReferenceDate
            let rawEnd = interval.completedAt.timeIntervalSinceReferenceDate
            let rawDuration = rawEnd - rawStart
            guard rawDuration > 0 else { continue }

            let s = wStart.map { max(rawStart, $0) } ?? rawStart
            let e = wEnd.map { min(rawEnd, $0) } ?? rawEnd
            guard e > s else { continue }

            let clippedDuration = e - s
            let fraction = clippedDuration / rawDuration
            let attributedOutput = Double(interval.output) * fraction
            let weightedRate = interval.rate * clippedDuration
            guard attributedOutput.isFinite, attributedOutput > 0,
                  weightedRate.isFinite, weightedRate > 0 else { continue }

            totalOutput += attributedOutput
            totalRateDuration += weightedRate
            distinctSessions.insert(interval.sessionID)
            slices.append(ClippedSlice(start: s, end: e, sessionID: interval.sessionID))
        }

        guard !slices.isEmpty, totalRateDuration > 0 else { return nil }

        // 1. Union duration by merging sorted intervals.
        slices.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }
        var unionDuration = 0.0
        var curStart = slices[0].start
        var curEnd = slices[0].end
        for slice in slices.dropFirst() {
            if slice.start <= curEnd {
                if slice.end > curEnd { curEnd = slice.end }
            } else {
                unionDuration += (curEnd - curStart)
                curStart = slice.start
                curEnd = slice.end
            }
        }
        unionDuration += (curEnd - curStart)
        guard unionDuration > 0, unionDuration.isFinite else { return nil }

        let speed = totalRateDuration / unionDuration
        guard speed.isFinite, speed > 0 else { return nil }

        // 2. Peak distinct-session concurrency via sweep line (end events precede start events at equal
        //    timestamps so strictly back-to-back calls [0, 2] and [2, 4] report concurrency 1, not 2).
        struct SweepEvent {
            let time: TimeInterval
            let delta: Int
            let sessionID: String
        }
        var events: [SweepEvent] = []
        events.reserveCapacity(slices.count * 2)
        for slice in slices {
            events.append(SweepEvent(time: slice.start, delta: 1, sessionID: slice.sessionID))
            events.append(SweepEvent(time: slice.end, delta: -1, sessionID: slice.sessionID))
        }
        events.sort { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            return lhs.delta < rhs.delta // -1 before +1
        }
        var sessionDepth: [String: Int] = [:]
        var activeDistinct = 0
        var peak = 1
        for event in events {
            let prev = sessionDepth[event.sessionID, default: 0]
            let next = max(0, prev + event.delta)
            sessionDepth[event.sessionID] = next
            if prev == 0 && next > 0 {
                activeDistinct += 1
                if activeDistinct > peak { peak = activeDistinct }
            } else if prev > 0 && next == 0 {
                activeDistinct = max(0, activeDistinct - 1)
            }
        }

        return AggregateThroughputResult(
            speed: speed,
            output: totalOutput,
            unionDuration: unionDuration,
            peakConcurrency: peak,
            sessionCount: max(1, distinctSessions.count)
        )
    }

    /// Live combined speed for an active agent.
    ///
    /// Sums current-turn live speeds across all genuinely active, fresh sessions so the status bar,
    /// panel main row, and active Classic sub-rows stay 100% consistent. Idle/cooling sessions,
    /// waiting sessions without current-turn speed yet, and stale silent sessions are excluded.
    /// When no active session exposes a live per-turn speed (e.g. interval-only sources or synthetic
    /// snapshots), falls back to recent active-session intervals within `windowSeconds`.
    static func liveThroughput(
        intervals: [CallInterval],
        sessions: [SessionSummary],
        active: Bool? = nil,
        now: Date,
        windowSeconds: TimeInterval = liveWindowSeconds
    ) -> AggregateThroughputResult? {
        let activeSessions = sessions.filter(\.state.isRunning)
        let isAgentActive = active ?? !activeSessions.isEmpty
        guard isAgentActive else { return nil }

        // Primary path: sum live current-turn speeds of genuinely active, fresh sessions.
        var combinedSpeed = 0.0
        var contributingCount = 0
        for session in activeSessions {
            guard let speed = session.current else { continue }
            let maxAge = session.state == .generating
                ? generatingContributionFreshnessSeconds
                : activeContributionFreshnessSeconds
            let age = now.timeIntervalSince(session.activityAt)
            guard age <= maxAge else { continue }
            combinedSpeed += speed
            contributingCount += 1
        }
        if contributingCount > 0, combinedSpeed.isFinite, combinedSpeed > 0 {
            return AggregateThroughputResult(
                speed: combinedSpeed,
                output: 0,
                unionDuration: 0,
                peakConcurrency: contributingCount,
                sessionCount: contributingCount
            )
        }

        // Fallback for sources without per-session live speed (or synthetic interval-only snapshots):
        // restrict to currently active sessions' current turns so idle sessions never leak in.
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let scopedIntervals: [CallInterval]
        if !activeSessions.isEmpty {
            let activeIDs = Set(activeSessions.map(\.id))
            let turnStartsBySession: [String: Date] = Dictionary(uniqueKeysWithValues: activeSessions.compactMap { session in
                guard let anchor = session.inFlightStart ?? session.startedAt else { return nil }
                return (session.id, anchor)
            })
            scopedIntervals = intervals.filter { interval in
                guard interval.isValid, activeIDs.contains(interval.sessionID) else { return false }
                if let turnStart = turnStartsBySession[interval.sessionID] {
                    return interval.completedAt >= turnStart
                }
                return true
            }
        } else {
            scopedIntervals = intervals
        }
        return intervalUnionThroughput(intervals: scopedIntervals, windowStart: windowStart, windowEnd: now)
    }

    /// Builds an aggregated history curve from completed `CallInterval`s across all sessions.
    ///
    /// Non-overlapping calls emit exact 1:1 `CallHistoryPoint`s (`concurrency == 1`), preserving
    /// single-session fidelity. Overlapping calls form connected clusters: short clusters emit one
    /// combined point; continuous clusters longer than `bucketSeconds` slice cleanly into time buckets.
    static func aggregateHistory(
        intervals: [CallInterval],
        bucketSeconds: TimeInterval = clusterBucketSeconds,
        limit: Int = SpeedSummary.historyLimit
    ) -> [CallHistoryPoint] {
        let completed = intervals
            .filter { !$0.isPending && $0.isValid }
            .sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
                return lhs.completedAt < rhs.completedAt
            }
        guard !completed.isEmpty else { return [] }

        var points: [CallHistoryPoint] = []
        points.reserveCapacity(completed.count)

        var cluster: [CallInterval] = [completed[0]]
        var clusterStart = completed[0].startedAt
        var clusterEnd = completed[0].completedAt

        func flushCluster() {
            if cluster.count == 1 {
                let single = cluster[0]
                points.append(CallHistoryPoint(
                    completedAt: single.completedAt,
                    speed: single.speed,
                    concurrency: 1
                ))
                return
            }
            let span = clusterEnd.timeIntervalSince(clusterStart)
            if span <= bucketSeconds || bucketSeconds <= 0 {
                if let result = intervalUnionThroughput(intervals: cluster) {
                    points.append(CallHistoryPoint(
                        completedAt: clusterEnd,
                        speed: result.speed,
                        concurrency: result.peakConcurrency
                    ))
                }
                return
            }
            var cursor = clusterStart
            while cursor < clusterEnd {
                let next = min(clusterEnd, cursor.addingTimeInterval(bucketSeconds))
                if let result = intervalUnionThroughput(intervals: cluster, windowStart: cursor, windowEnd: next) {
                    points.append(CallHistoryPoint(
                        completedAt: next,
                        speed: result.speed,
                        concurrency: result.peakConcurrency
                    ))
                }
                if next <= cursor { break }
                cursor = next
            }
        }

        for interval in completed.dropFirst() {
            // Strictly overlapping (`startedAt < clusterEnd`) belongs to the same concurrent cluster.
            // Touching endpoints (`startedAt >= clusterEnd`) stay separate to avoid merging serial calls.
            if interval.startedAt < clusterEnd {
                cluster.append(interval)
                if interval.completedAt > clusterEnd {
                    clusterEnd = interval.completedAt
                }
            } else {
                flushCluster()
                cluster = [interval]
                clusterStart = interval.startedAt
                clusterEnd = interval.completedAt
            }
        }
        flushCluster()

        points.sort { $0.completedAt < $1.completedAt }
        if limit > 0 && points.count > limit {
            return Array(points.suffix(limit))
        }
        return points
    }

    /// Resolves a `SourceSnapshot` into the `SpeedSummary` matching the chosen aggregation mode.
    static func resolveSummary(
        for snapshot: SourceSnapshot,
        mode: SpeedAggregationMode,
        now: Date = Date()
    ) -> SpeedSummary {
        let base = snapshot.summary
        guard mode == .aggregate else { return base }

        let intervals = snapshot.callIntervals
        let activeSessions = base.sessions.filter(\.state.isRunning)
        let activeCount = max(activeSessions.count, base.active ? 1 : 0)
        let isActive = base.active || activeCount > 0

        let hasLiveActiveSessions = activeSessions.contains { $0.current != nil }

        // If the reader supplies neither callIntervals nor multi-session live speeds (e.g. usage-only
        // sources or minimal synthetic snapshots), preserve the base summary while enriching metadata.
        guard !intervals.isEmpty || (isActive && hasLiveActiveSessions) else {
            return SpeedSummary(
                name: base.name,
                active: isActive,
                live: base.live,
                last: base.last,
                completedAt: base.completedAt,
                history: base.history,
                model: base.model,
                measurement: base.measurement,
                sessions: base.sessions,
                metrics: base.metrics,
                isAggregated: false,
                activeSessionCount: activeCount,
                liveConcurrency: activeCount > 1 ? activeCount : 1
            )
        }

        let aggregatedHistory = intervals.isEmpty ? [] : aggregateHistory(intervals: intervals)
        let liveResult = isActive
            ? liveThroughput(intervals: intervals, sessions: base.sessions, active: isActive, now: now)
            : nil

        let resolvedLive = liveResult?.speed ?? (activeCount <= 1 ? base.live : nil)
        let resolvedLast = aggregatedHistory.last?.speed ?? base.last
        let resolvedCompletedAt = aggregatedHistory.last?.completedAt ?? base.completedAt

        let aggregateNote = L10n.text("Combined throughput: active sessions' live speeds summed together; history aggregates overlapping sessions.")
        let measurement: String
        if base.measurement.isEmpty {
            measurement = aggregateNote
        } else if base.measurement.contains(aggregateNote) {
            measurement = base.measurement
        } else {
            measurement = aggregateNote + "\n" + base.measurement
        }

        return SpeedSummary(
            name: base.name,
            active: isActive,
            live: resolvedLive,
            last: resolvedLast,
            completedAt: resolvedCompletedAt,
            history: aggregatedHistory.isEmpty ? base.history : aggregatedHistory,
            model: base.model,
            measurement: measurement,
            sessions: base.sessions,
            metrics: base.metrics,
            isAggregated: true,
            activeSessionCount: activeCount,
            liveConcurrency: liveResult?.peakConcurrency ?? 1
        )
    }
}
