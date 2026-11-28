import Foundation
import XCTest
@testable import TokSpeedApp

func testHistoryStorePersistence() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("TokSpeedHistory-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path

    let calendar = Calendar.current
    let now = Date()
    let today = calendar.startOfDay(for: now)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
    func sample(id: String, source: SourceMode, at date: Date,
                basis: SpeedHistorySample.Basis, speed: Double,
                firstToken: Double? = nil) -> SpeedHistorySample {
        SpeedHistorySample(source: source, sampleID: id, completedAt: date,
            output: 120, duration: 120 / speed, speed: speed, basis: basis,
            model: id == "turn-1" ? "gpt-5" : "claude-test", firstToken: firstToken)
    }
    let stream = sample(id: "s-1", source: .codex, at: now.addingTimeInterval(-60),
                        basis: .stream, speed: 80, firstToken: 0.4)
    let e2e = sample(id: "s-2", source: .claude, at: now.addingTimeInterval(-120),
                     basis: .e2e, speed: 40)
    let turn = sample(id: "turn-1", source: .cursor, at: yesterday.addingTimeInterval(3600),
                      basis: .turn, speed: 12)
    let invalid = SpeedHistorySample(source: .hermes, sampleID: "bad",
        completedAt: now, output: 120, duration: 0, speed: 0, basis: .log, model: "bad")

    let store = HistoryStore(path: path)
    precondition(store.saveSpeedSamples([stream, e2e, turn, invalid]) == 3,
                 "Only valid completed samples enter history")
    precondition(store.saveSpeedSamples([stream, e2e, turn]) == 0,
                 "Re-reading the same calls must not duplicate them")
    precondition(store.speedSamples().count == 3)
    precondition(store.allSpeedSampleKeys() == ["codex:s-1", "claude:s-2", "cursor:turn-1"])

    let stats = store.speedStats()
    precondition(stats.count == 3 && stats.median == 40 && stats.p90 == 80,
                 "Speed percentiles use the stored measurements")
    precondition(stats.medianFirstToken == 0.4, "First token is optional and kept per sample")
    precondition(stats.byBasis[.stream] == 1 && stats.byBasis[.e2e] == 1 && stats.byBasis[.turn] == 1,
                 "Bases stay separate")
    precondition(stats.byDay.count == 2, "Local days are aggregated separately")

    let todayOnly = store.speedStats(query: .init(from: today))
    precondition(todayOnly.count == 2 && todayOnly.byBasis[.turn] == nil,
                 "Date filtering uses local day boundaries")
    let codexOnly = store.speedSamples(query: .init(sources: [.codex]))
    precondition(codexOnly.map(\.sampleID) == ["s-1"])
    let e2eOnly = store.speedSamples(query: .init(basis: [.e2e, .hook, .log]))
    precondition(e2eOnly.map(\.sampleID) == ["s-2"])
    let modelOnly = store.speedSamples(query: .init(model: "gpt-5"))
    precondition(modelOnly.map(\.sampleID) == ["turn-1"])
    precondition(store.distinctModels().count == 2)

    let checkpoint = IngestCheckpoint(source: "codex", location: "/logs/session.jsonl",
        progress: "128", parserVersion: "1", complete: true, updatedAt: now)
    precondition(store.commit([store.saveCheckpointStatement(checkpoint)]))
    let savedCheckpoint = store.checkpoint(source: checkpoint.source, location: checkpoint.location)
    precondition(savedCheckpoint?.progress == "128" && savedCheckpoint?.parserVersion == "1" &&
        savedCheckpoint?.complete == true &&
        (savedCheckpoint.map { abs($0.updatedAt.timeIntervalSince(checkpoint.updatedAt)) } ?? 99) < 0.001)
    let interrupted = IngestCheckpoint(source: checkpoint.source, location: checkpoint.location,
        progress: "999", parserVersion: "2", complete: true, updatedAt: now)
    precondition(!store.commit([{ _ in false }, store.saveCheckpointStatement(interrupted)]),
                 "A failed statement rolls the whole batch back")
    precondition(store.checkpoint(source: checkpoint.source, location: checkpoint.location)?.progress == "128",
                 "A checkpoint never advances past uncommitted data")

    // A fresh store instance simulates a restart with no in-memory state.
    let reopened = HistoryStore(path: path)
    precondition(reopened.speedSamples().count == 3 && reopened.allSpeedSampleKeys().count == 3,
                 "History survives restarts without duplication")
    precondition(reopened.saveSpeedSamples([stream]) == 0, "Restart does not reinsert old samples")

    print("history store tests: passed (dedupe, filters, percentiles, checkpoints, restart)")
}

func testUsageStorePersistence() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("TokSpeedUsage-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path

    let calendar = Calendar.current
    let now = Date()
    let today = calendar.startOfDay(for: now)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!

    func bucket(scope: String, model: String, at date: Date, source: SourceMode = .codex,
                input: Int64, inputReported: Bool = true, cached: Int64? = nil,
                output: Int64, reasoning: Int64 = 0) -> UsageBucket {
        UsageBucket(source: source, scope: scope, model: model, kind: .call, start: date,
            input: input, inputReported: inputReported, cachedInput: cached, output: output,
            reasoning: reasoning, total: nil, complete: true)
    }

    let store = HistoryStore(path: path)
    let full = bucket(scope: "call:1", model: "m1", at: now,
                      input: 100, cached: 20, output: 50, reasoning: 5)
    let partialCopy = bucket(scope: "call:1", model: "m1", at: now, input: 1, output: 0)
    precondition(store.saveUsage([full]) == 1)
    precondition(store.saveUsage([partialCopy]) == 0,
                 "A lower-quality copy must not replace a complete call")
    precondition(store.usageBuckets().first?.input == 100)

    // A token-only call belongs in usage, but it has no speed measurement.
    let tokenOnly = bucket(scope: "call:2", model: "m2", at: yesterday, source: .claude,
                           input: 0, inputReported: false, output: 30)
    precondition(store.saveUsage([tokenOnly]) == 1)
    precondition(store.speedSamples().isEmpty, "Usage ingestion creates no speed samples")

    let stats = store.usageStats()
    precondition(stats.count == 2 && stats.input == 100 && stats.cachedInput == 20,
                  "Missing cache fields stay nil instead of becoming zero")
    precondition(stats.output == 80 && stats.reasoning == 5 && stats.total == 180)
    precondition(stats.byDay.count == 2, "Usage trends use local day boundaries")
    let tokenOnlyDay = stats.byDay.first { calendar.isDate($0.day, inSameDayAs: yesterday) }
    precondition(tokenOnlyDay?.input == nil && tokenOnlyDay?.cached == nil)
    precondition(store.usageStats(query: .init(model: "m2")).count == 1)
    precondition(store.usageStats(query: .init(sources: [.claude])).count == 1)
    precondition(store.distinctUsageModels() == ["m1", "m2"])

    let cp = IngestCheckpoint(source: "codex", location: "/logs/session.jsonl",
        progress: "500", parserVersion: "1", complete: true, updatedAt: now)
    precondition(store.saveUsageCommit([], checkpoint: cp))
    precondition(store.checkpoint(source: cp.source, location: cp.location)?.progress == "500")
    let bad = IngestCheckpoint(source: cp.source, location: cp.location,
        progress: "999", parserVersion: "2", complete: true, updatedAt: now)
    precondition(!store.commit([{ _ in false }, store.saveCheckpointStatement(bad)]),
                 "A failed statement rolls the checkpoint back")

    let reopened = HistoryStore(path: path)
    precondition(reopened.usageBuckets().count == 2, "Usage survives restarts without duplication")
    precondition(reopened.saveUsage([full]) == 0, "Re-reading a call does not duplicate it")
    print("usage store tests: passed (quality, missing fields, dedupe, checkpoints, restart)")
}
