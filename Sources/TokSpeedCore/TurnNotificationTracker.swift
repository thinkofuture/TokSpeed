import Foundation

struct CompletedTurnNotification: Equatable {
    let source: SourceMode
    let durationSeconds: TimeInterval
    let speed: Double?
    let model: String
    let completedAt: Date
}

/// Pure Foundation state machine that detects when a long-running coding-agent
/// turn genuinely finishes, while filtering out reader timeouts, aborted runs,
/// sleep gaps, and brief inter-call gaps during multi-step tool execution.
final class TurnNotificationTracker {
    static let supportedThresholdSeconds: [Int] = [30, 60, 120, 300]
    static let defaultThresholdSeconds: Int = 60
    static let defaultSleepGapSeconds: TimeInterval = 30
    static let defaultCompletionGraceSeconds: TimeInterval = 6

    private struct ActiveTurnState {
        var start: Date
        var lastSeenActiveAt: Date
        var baselineCompletedAt: Date?
        var lastLiveSpeed: Double?
        var lastModel: String
        var inactiveSince: Date?
        var lastCompletedAt: Date?
        var lastCompletedSpeed: Double?
    }

    private let sleepGapSeconds: TimeInterval
    private let completionGraceSeconds: TimeInterval
    private var activeTurns: [SourceMode: ActiveTurnState] = [:]
    private var suppressedStarts: [SourceMode: Date] = [:]
    private var lastNotifiedCompletedAt: [SourceMode: Date] = [:]

    init(sleepGapSeconds: TimeInterval = TurnNotificationTracker.defaultSleepGapSeconds,
         completionGraceSeconds: TimeInterval = TurnNotificationTracker.defaultCompletionGraceSeconds) {
        self.sleepGapSeconds = max(1, sleepGapSeconds)
        self.completionGraceSeconds = max(0, completionGraceSeconds)
    }

    static func normalizedThresholdSeconds(_ raw: Int) -> Int {
        supportedThresholdSeconds.contains(raw) ? raw : defaultThresholdSeconds
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return L10n.text("%ds", 0) }
        let total = max(0, Int(seconds.rounded()))
        if total < 60 {
            return L10n.text("%ds", total)
        }
        if total < 3600 {
            let minutes = total / 60
            let remainingSeconds = total % 60
            return remainingSeconds == 0
                ? L10n.text("%dm", minutes)
                : L10n.text("%dm %ds", minutes, remainingSeconds)
        }
        let hours = total / 3600
        let remainingMinutes = (total % 3600) / 60
        return remainingMinutes == 0
            ? L10n.text("%dh", hours)
            : L10n.text("%dh %dm", hours, remainingMinutes)
    }

    /// Clears all in-flight turn state (used on system sleep or disabling
    /// notifications). Any currently tracked turn start is suppressed until it
    /// finishes or a new turn begins so lid-closed sleep is never misreported.
    func reset() {
        for (source, state) in activeTurns {
            suppressedStarts[source] = state.start
        }
        activeTurns.removeAll()
    }

    func process(snapshots: [SourceMode: SourceSnapshot],
                 enabled: Bool,
                 thresholdSeconds: Int,
                 now: Date = Date()) -> [CompletedTurnNotification] {
        guard enabled else {
            activeTurns.removeAll()
            suppressedStarts.removeAll()
            return []
        }

        let effectiveThreshold = Double(max(1, thresholdSeconds))

        for source in Array(activeTurns.keys) where snapshots[source] == nil {
            activeTurns.removeValue(forKey: source)
        }
        for source in Array(suppressedStarts.keys) where snapshots[source] == nil {
            suppressedStarts.removeValue(forKey: source)
        }

        let orderedSources: [SourceMode] = ToolOrder.popular.filter { snapshots[$0] != nil }
            + snapshots.keys.filter { !ToolOrder.popular.contains($0) }.sorted { $0.rawValue < $1.rawValue }

        var notifications: [CompletedTurnNotification] = []

        for source in orderedSources {
            guard let snapshot = snapshots[source] else { continue }
            let activeStart = Self.activeStart(from: snapshot)

            // 1. Sleep / process-suspension jump protection (>30s since last active sighting).
            if let existing = activeTurns[source],
               now.timeIntervalSince(existing.lastSeenActiveAt) > sleepGapSeconds {
                activeTurns.removeValue(forKey: source)
                if let activeStart, activeStart == existing.start {
                    suppressedStarts[source] = existing.start
                } else {
                    suppressedStarts.removeValue(forKey: source)
                }
            }

            // 2. Active turn tracking.
            if let activeStart {
                if let suppressed = suppressedStarts[source] {
                    if activeStart == suppressed {
                        continue
                    }
                    suppressedStarts.removeValue(forKey: source)
                }

                let liveSpeed = StatusDisplay.validSpeed(snapshot.liveSpeed)
                    ?? StatusDisplay.validSpeed(snapshot.summary.live)
                let model = snapshot.summary.model

                if var state = activeTurns[source] {
                    if state.inactiveSince != nil {
                        if let priorCompleted = state.lastCompletedAt {
                            state.baselineCompletedAt = max(
                                state.baselineCompletedAt ?? .distantPast,
                                priorCompleted
                            )
                        }
                        state.lastCompletedAt = nil
                        state.lastCompletedSpeed = nil
                    }
                    state.lastSeenActiveAt = now
                    state.inactiveSince = nil
                    if let liveSpeed { state.lastLiveSpeed = liveSpeed }
                    if !model.isEmpty { state.lastModel = model }
                    activeTurns[source] = state
                } else {
                    activeTurns[source] = ActiveTurnState(
                        start: activeStart,
                        lastSeenActiveAt: now,
                        baselineCompletedAt: snapshot.summary.completedAt,
                        lastLiveSpeed: liveSpeed,
                        lastModel: model,
                        inactiveSince: nil,
                        lastCompletedAt: nil,
                        lastCompletedSpeed: nil
                    )
                }
                continue
            }

            // 3. Inactive: clear any suppressed start and verify genuine completion.
            suppressedStarts.removeValue(forKey: source)
            guard var state = activeTurns[source] else { continue }

            guard let completedAt = snapshot.summary.completedAt,
                  completedAt.timeIntervalSinceReferenceDate.isFinite else {
                activeTurns.removeValue(forKey: source)
                continue
            }

            let newerThanBaseline = state.baselineCompletedAt.map { completedAt > $0 } ?? true
            let alignedWithTurn = completedAt >= state.start.addingTimeInterval(-2)
            let referenceTime = state.inactiveSince ?? now
            let isFreshCompletion = referenceTime.timeIntervalSince(completedAt) <= sleepGapSeconds
                && completedAt <= referenceTime.addingTimeInterval(30)

            guard newerThanBaseline && alignedWithTurn && isFreshCompletion else {
                // Timeout / abort cleanup with no fresh completion: drop without notifying.
                activeTurns.removeValue(forKey: source)
                continue
            }

            let candidateSpeed = StatusDisplay.validSpeed(snapshot.summary.last)
                ?? StatusDisplay.validSpeed(snapshot.liveSpeed)
                ?? StatusDisplay.validSpeed(state.lastLiveSpeed)
                ?? state.lastCompletedSpeed
            if !snapshot.summary.model.isEmpty {
                state.lastModel = snapshot.summary.model
            }

            // 4. Multi-call tool gap debounce before finalizing the turn.
            if let previousCompleted = state.lastCompletedAt, completedAt > previousCompleted {
                state.lastSeenActiveAt = now
                state.inactiveSince = now
                state.lastCompletedAt = completedAt
                if let candidateSpeed { state.lastCompletedSpeed = candidateSpeed }
                activeTurns[source] = state
                if completionGraceSeconds > 0 {
                    continue
                }
            } else if state.inactiveSince == nil {
                state.inactiveSince = now
                state.lastCompletedAt = completedAt
                if let candidateSpeed { state.lastCompletedSpeed = candidateSpeed }
                activeTurns[source] = state
                if completionGraceSeconds > 0 {
                    continue
                }
            } else {
                if let candidateSpeed { state.lastCompletedSpeed = candidateSpeed }
                activeTurns[source] = state
            }

            let quietDuration = now.timeIntervalSince(state.inactiveSince ?? now)
            guard quietDuration >= completionGraceSeconds else {
                continue
            }

            activeTurns.removeValue(forKey: source)

            let finalCompletedAt = state.lastCompletedAt ?? completedAt
            let duration = max(0, finalCompletedAt.timeIntervalSince(state.start))
            guard duration >= effectiveThreshold else {
                continue
            }
            guard lastNotifiedCompletedAt[source] != finalCompletedAt else {
                continue
            }

            lastNotifiedCompletedAt[source] = finalCompletedAt
            let resolvedSpeed = StatusDisplay.validSpeed(snapshot.summary.last)
                ?? StatusDisplay.validSpeed(state.lastCompletedSpeed)
                ?? StatusDisplay.validSpeed(state.lastLiveSpeed)
            notifications.append(CompletedTurnNotification(
                source: source,
                durationSeconds: duration,
                speed: resolvedSpeed,
                model: state.lastModel,
                completedAt: finalCompletedAt
            ))
        }

        return notifications
    }

    private static func activeStart(from snapshot: SourceSnapshot) -> Date? {
        if let start = snapshot.inFlightStart, start.timeIntervalSinceReferenceDate.isFinite {
            return start
        }
        guard snapshot.summary.active else { return nil }
        if let sessionStart = snapshot.summary.sessions
            .compactMap({ $0.active ? $0.inFlightStart : nil })
            .filter({ $0.timeIntervalSinceReferenceDate.isFinite })
            .min() {
            return sessionStart
        }
        if snapshot.activityDate > .distantPast, snapshot.activityDate.timeIntervalSinceReferenceDate.isFinite {
            return snapshot.activityDate
        }
        return nil
    }
}
