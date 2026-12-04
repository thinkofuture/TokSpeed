import Foundation
import SQLite3
import XCTest
@testable import TokSpeedApp

final class OpenCodeAndCodexUsageTests: XCTestCase {
    private func jsonLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8)!
    }

    private func writeLines(_ lines: [String], to path: String) throws {
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func appendLines(_ lines: [String], to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private func codexTokenLine(
        stamp: String,
        input: Int64,
        output: Int64,
        cached: Int64? = nil,
        reasoning: Int64 = 0,
        lastTotal: Int64? = nil,
        cumulative: Int64? = nil,
        model: String? = nil
    ) throws -> String {
        var lastUsage: [String: Any] = [
            "input_tokens": input,
            "output_tokens": output,
            "reasoning_output_tokens": reasoning
        ]
        if let cached { lastUsage["cached_input_tokens"] = cached }
        if let lastTotal { lastUsage["total_tokens"] = lastTotal }
        var info: [String: Any] = ["last_token_usage": lastUsage]
        if let cumulative {
            info["total_token_usage"] = ["total_tokens": cumulative]
        }
        if let model { info["model"] = model }
        return try jsonLine([
            "timestamp": stamp,
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": info
            ]
        ])
    }

    private func execSQL(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            let message = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown sqlite error"
            throw NSError(domain: "OpenCodeAndCodexUsageTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    // MARK: - 1. Modern Codex sub-agent (replayed parent meta + history, child starts at 0)

    func testCodexModernSubagentWithReplayedParentMetaAndZeroStart() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCodexSubagent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
        let archived = root.appendingPathComponent("codex/archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)

        let parentUUID = "11111111-1111-4111-8111-111111111111"
        let childUUID = "22222222-2222-4222-8222-222222222222"
        let childPath = sessions.appendingPathComponent("rollout-2026-03-01T10-00-00-\(childUUID).jsonl").path

        let lines = [
            // Line 1: canonical child session_meta
            try jsonLine([
                "timestamp": "2026-03-01T10:00:00.000Z",
                "type": "session_meta",
                "payload": [
                    "id": childUUID,
                    "source": ["subagent": ["thread_spawn": ["parent_thread_id": parentUUID]]]
                ]
            ]),
            // Line 2: replayed parent session_meta (must NOT overwrite child classification or sessionID)
            try jsonLine([
                "timestamp": "2026-03-01T09:50:00.000Z",
                "type": "session_meta",
                "payload": ["id": parentUUID, "cwd": "/tmp/parent"]
            ]),
            // Replayed parent history with earlier timestamps
            try jsonLine([
                "timestamp": "2026-03-01T09:55:00.000Z",
                "type": "response_item",
                "payload": ["type": "message", "role": "assistant"]
            ]),
            try codexTokenLine(
                stamp: "2026-03-01T09:55:01.000Z",
                input: 4000, output: 1000, cached: 500, lastTotal: 5000, cumulative: 5000, model: "gpt-parent"
            ),
            // Child's own activity begins
            try jsonLine([
                "timestamp": "2026-03-01T10:00:00.500Z",
                "type": "event_msg",
                "payload": ["type": "task_started"]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T10:00:00.600Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-subagent"]
            ]),
            // Child call 1 starts independently from 0 (cum == last)
            try codexTokenLine(
                stamp: "2026-03-01T10:00:02.000Z",
                input: 120, output: 30, cached: 40, reasoning: 10, lastTotal: 150, cumulative: 150
            ),
            // Re-emitted duplicate snapshot on task_complete with later timestamp
            try codexTokenLine(
                stamp: "2026-03-01T10:00:02.500Z",
                input: 120, output: 30, cached: 40, reasoning: 10, lastTotal: 150, cumulative: 150
            ),
            // Child call 2 increments cumulatively
            try codexTokenLine(
                stamp: "2026-03-01T10:00:05.000Z",
                input: 200, output: 50, cached: nil, reasoning: 5, lastTotal: 250, cumulative: 400
            )
        ]
        try writeLines(lines, to: childPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        let now = Date(timeIntervalSince1970: 1_772_360_000)

        let report = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(report.usagePhase, .ok)
        XCTAssertEqual(report.usageRecordsWritten, 2)

        let buckets = store.usageBuckets(query: .init(sources: [.codex]))
        XCTAssertEqual(buckets.count, 2, "Only child calls enter usage; parent replay and duplicate snapshot are skipped")
        XCTAssertEqual(buckets[0].model, "gpt-5-subagent")
        XCTAssertEqual(buckets[0].input, 120)
        XCTAssertEqual(buckets[0].output, 30)
        XCTAssertEqual(buckets[0].cachedInput, 40)
        XCTAssertEqual(buckets[0].reasoning, 10)
        XCTAssertEqual(buckets[1].input, 200)
        XCTAssertEqual(buckets[1].output, 50)
        XCTAssertNil(buckets[1].cachedInput, "Missing cached_input_tokens stays nil")

        // Archiving a copy of the same rollout and re-scanning with a fresh collector must not double-count.
        let archivedCopy = archived.appendingPathComponent("rollout-2026-03-01T10-00-00-\(childUUID).jsonl").path
        try FileManager.default.copyItem(atPath: childPath, toPath: archivedCopy)
        let restarted = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        let copyReport = restarted.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(copyReport.usagePhase, .ok)
        XCTAssertEqual(copyReport.usageRecordsWritten, 0)
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.codex])).count, 2)
    }

    // MARK: - 2. Legacy / manual fork rollout (replayed cumulative jump + child incremental delta)

    func testCodexLegacyForkSkipsReplayedParentAndCountsChildDelta() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCodexLegacyFork-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        let parentUUID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let fork1UUID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let fork1Path = sessions.appendingPathComponent("rollout-2026-03-01T11-00-00-\(fork1UUID).jsonl").path

        // Fork A: replayed parent token_count carries a post-fork timestamp with cum > last.
        try writeLines([
            try jsonLine([
                "timestamp": "2026-03-01T11:00:00Z",
                "type": "session_meta",
                "payload": ["id": fork1UUID, "forked_from_id": parentUUID]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T11:00:00Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-fork"]
            ]),
            // Replayed parent snapshot (cum 5000 > last 120): must skip and record baseline 5000.
            try codexTokenLine(stamp: "2026-03-01T11:00:01Z", input: 100, output: 20, lastTotal: 120, cumulative: 5000),
            // Duplicate of replayed snapshot: must skip.
            try codexTokenLine(stamp: "2026-03-01T11:00:02Z", input: 100, output: 20, lastTotal: 120, cumulative: 5000),
            // First genuine child call: cum 5200 - prev 5000 == last 200.
            try codexTokenLine(stamp: "2026-03-01T11:00:10Z", input: 160, output: 40, lastTotal: 200, cumulative: 5200),
            // Duplicate snapshot of child call: must skip.
            try codexTokenLine(stamp: "2026-03-01T11:00:11Z", input: 160, output: 40, lastTotal: 200, cumulative: 5200)
        ], to: fork1Path)

        // Fork B: replayed parent meta followed by TWO consecutive parent token_count lines with post-fork timestamps
        // before task_started, followed by genuine child call.
        let fork2UUID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let fork2Path = sessions.appendingPathComponent("rollout-2026-03-01T11-05-00-\(fork2UUID).jsonl").path
        try writeLines([
            try jsonLine([
                "timestamp": "2026-03-01T11:05:00Z",
                "type": "session_meta",
                "payload": ["id": fork2UUID, "parent_thread_id": parentUUID]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T11:05:00Z",
                "type": "session_meta",
                "payload": ["id": parentUUID]
            ]),
            try codexTokenLine(stamp: "2026-03-01T11:05:00.100Z", input: 100, output: 20, lastTotal: 120, cumulative: 8000),
            try codexTokenLine(stamp: "2026-03-01T11:05:00.200Z", input: 100, output: 50, lastTotal: 150, cumulative: 8150),
            try jsonLine([
                "timestamp": "2026-03-01T11:05:01Z",
                "type": "event_msg",
                "payload": ["type": "task_started"]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T11:05:01Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-fork-b"]
            ]),
            try codexTokenLine(stamp: "2026-03-01T11:05:05Z", input: 300, output: 50, lastTotal: 350, cumulative: 8500)
        ], to: fork2Path)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        let t1 = Date(timeIntervalSince1970: 1_772_365_000)
        collector.collect(store: store, now: t1)

        let buckets = store.usageBuckets(query: .init(sources: [.codex]))
        XCTAssertEqual(buckets.count, 2)
        XCTAssertEqual(buckets[0].input, 160)
        XCTAssertEqual(buckets[0].output, 40)
        XCTAssertEqual(buckets[0].model, "gpt-5-fork")
        XCTAssertEqual(buckets[1].input, 300)
        XCTAssertEqual(buckets[1].output, 50)
        XCTAssertEqual(buckets[1].model, "gpt-5-fork-b")

        // Incremental append after restart: duplicate snapshot is ignored, next delta is ingested with preserved model.
        try appendLines([
            try codexTokenLine(stamp: "2026-03-01T11:00:15Z", input: 160, output: 40, lastTotal: 200, cumulative: 5200),
            try codexTokenLine(stamp: "2026-03-01T11:00:20Z", input: 70, output: 30, lastTotal: 100, cumulative: 5300)
        ], to: fork1Path)
        let restarted = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        restarted.collect(store: store, now: t1.addingTimeInterval(60))

        let afterAppend = store.usageBuckets(query: .init(sources: [.codex]))
        XCTAssertEqual(afterAppend.count, 3)
        let appended = afterAppend.first { $0.input == 70 && $0.output == 30 }
        XCTAssertNotNil(appended)
        XCTAssertEqual(appended?.model, "gpt-5-fork", "Persisted parser state preserves model across appends")
    }

    // MARK: - 3. Duplicate token_count snapshots across appends & 4 MiB chunk boundaries + v2->v3 upgrade

    func testCodexDuplicateSnapshotsAndCross4MiBChunkStatePersistence() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCodexChunk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        // Main session duplicate snapshots across incremental appends.
        let mainUUID = "33333333-3333-4333-8333-333333333333"
        let mainPath = sessions.appendingPathComponent("rollout-2026-03-01T12-00-00-\(mainUUID).jsonl").path
        try writeLines([
            try jsonLine(["timestamp": "2026-03-01T12:00:00Z", "type": "session_meta", "payload": ["id": mainUUID]]),
            try jsonLine(["timestamp": "2026-03-01T12:00:00Z", "type": "turn_context", "payload": ["model": "gpt-5-main"]]),
            try codexTokenLine(stamp: "2026-03-01T12:00:02Z", input: 100, output: 20, lastTotal: 120, cumulative: 120),
            try codexTokenLine(stamp: "2026-03-01T12:00:03Z", input: 100, output: 20, lastTotal: 120, cumulative: 120)
        ], to: mainPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_772_370_000)
        CodexUsageCollector(home: root.appendingPathComponent("codex").path).collect(store: store, now: now)
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.codex])).count, 1)

        // Append another duplicate with a later timestamp, then a genuinely new call.
        try appendLines([
            try codexTokenLine(stamp: "2026-03-01T12:00:04Z", input: 100, output: 20, lastTotal: 120, cumulative: 120),
            try codexTokenLine(stamp: "2026-03-01T12:00:10Z", input: 90, output: 10, lastTotal: 100, cumulative: 220)
        ], to: mainPath)
        CodexUsageCollector(home: root.appendingPathComponent("codex").path).collect(store: store, now: now.addingTimeInterval(60))
        let mainBuckets = store.usageBuckets(query: .init(sources: [.codex]))
        XCTAssertEqual(mainBuckets.count, 2)
        XCTAssertEqual(mainBuckets.map(\.model), ["gpt-5-main", "gpt-5-main"])

        // >4 MiB subagent rollout split across two 4 MiB chunks.
        let bigUUID = "44444444-4444-4444-8444-444444444444"
        let bigPath = sessions.appendingPathComponent("rollout-2026-03-01T12-10-00-\(bigUUID).jsonl").path
        var bigLines: [String] = [
            try jsonLine([
                "timestamp": "2026-03-01T12:10:00Z",
                "type": "session_meta",
                "payload": ["id": bigUUID, "thread_source": "subagent"]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T12:10:00Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-big-subagent"]
            ]),
            try codexTokenLine(stamp: "2026-03-01T12:10:02Z", input: 110, output: 40, lastTotal: 150, cumulative: 150)
        ]
        let padLine = try jsonLine([
            "timestamp": "2026-03-01T12:10:03Z",
            "type": "event_msg",
            "payload": ["type": "padding", "blob": String(repeating: "p", count: 1000)]
        ])
        for _ in 0..<4500 { bigLines.append(padLine) } // > 4.5 MiB
        // After 4 MiB boundary: duplicate of 150 (must skip!) + second call 270 (must record with preserved model!)
        bigLines.append(try codexTokenLine(stamp: "2026-03-01T12:10:20Z", input: 110, output: 40, lastTotal: 150, cumulative: 150))
        bigLines.append(try codexTokenLine(stamp: "2026-03-01T12:10:25Z", input: 95, output: 25, lastTotal: 120, cumulative: 270))
        try writeLines(bigLines, to: bigPath)

        // Pass 1 reads first 4 MiB chunk.
        CodexUsageCollector(home: root.appendingPathComponent("codex").path).collect(store: store, now: now.addingTimeInterval(120))
        let cp1 = store.checkpoint(source: "codex", location: bigPath)
        XCTAssertEqual(cp1?.complete, false)
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.codex], model: "gpt-5-big-subagent")).count, 1)

        // Pass 2 resumes across chunk boundary with a fresh collector instance.
        CodexUsageCollector(home: root.appendingPathComponent("codex").path).collect(store: store, now: now.addingTimeInterval(180))
        let cp2 = store.checkpoint(source: "codex", location: bigPath)
        XCTAssertEqual(cp2?.complete, true)
        let bigBuckets = store.usageBuckets(query: .init(sources: [.codex], model: "gpt-5-big-subagent"))
        XCTAssertEqual(bigBuckets.count, 2, "Duplicate snapshot after 4 MiB boundary must be skipped via persisted state")
        XCTAssertEqual(bigBuckets[1].input, 95)
        XCTAssertEqual(bigBuckets[1].output, 25)
    }

    func testCodexUpgradeFromParserV2DoesNotDoubleCountMainSession() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCodexUpgrade-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        let mainUUID = "55555555-5555-4555-8555-555555555555"
        let mainPath = sessions.appendingPathComponent("rollout-2026-03-01T13-00-00-\(mainUUID).jsonl").path
        let stamp = "2026-03-01T13:01:00Z"
        let callDate = ISO8601DateParser.parse(stamp)!
        try writeLines([
            try jsonLine(["timestamp": "2026-03-01T13:00:00Z", "type": "session_meta", "payload": ["id": mainUUID]]),
            try jsonLine(["timestamp": "2026-03-01T13:00:00Z", "type": "turn_context", "payload": ["model": "gpt-5-legacy"]]),
            try codexTokenLine(stamp: stamp, input: 100, output: 25, cached: 10, lastTotal: 125, cumulative: 125)
        ], to: mainPath)

        // Seed pre-upgrade v2 bucket and v2 checkpoint.
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let v2Identity = HistoryStore.digest(
            "codex-usage|\(mainUUID)|\(callDate.timeIntervalSince1970)|gpt-5-legacy|100|25|125"
        )
        let v2Bucket = UsageBucket(
            source: .codex, scope: "call:" + v2Identity, model: "gpt-5-legacy", kind: .call,
            start: callDate, input: 100, inputReported: true, cachedInput: 10, output: 25,
            reasoning: 0, total: 125, complete: true
        )
        let attrs = try FileManager.default.attributesOfItem(atPath: mainPath)
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let v2CP = IngestCheckpoint(
            source: "codex", location: mainPath,
            progress: "\(inode):\(size):\(mtime):old-digest",
            parserVersion: "2", complete: true, updatedAt: callDate
        )
        XCTAssertTrue(store.saveUsageCommit([v2Bucket], checkpoint: v2CP))

        let collector = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        collector.collect(store: store, now: callDate.addingTimeInterval(120))

        XCTAssertEqual(store.checkpoint(source: "codex", location: mainPath)?.parserVersion, CodexUsageCollector.parserVersion)
        let buckets = store.usageBuckets(query: .init(sources: [.codex]))
        XCTAssertEqual(buckets.count, 1, "Upgrading Codex parser from v2 to v3 must not double-count main sessions")
    }

    // MARK: - 4. CodexReader preserves child sessionID when parent session_meta is replayed

    func testCodexReaderPreservesChildSessionIDOnReplayedParentMeta() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCodexReaderSubagent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Small rollout without UUID in filename: sessionID comes from first session_meta and must not be overwritten.
        let smallURL = root.appendingPathComponent("rollout-subagent.jsonl")
        try writeLines([
            try jsonLine([
                "timestamp": "2026-03-01T14:00:00.000Z",
                "type": "session_meta",
                "payload": ["id": "child-session-id", "source": ["subagent": "review"]]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T13:50:00.000Z",
                "type": "session_meta",
                "payload": ["id": "parent-session-id"]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T14:00:01.000Z",
                "type": "event_msg",
                "payload": ["type": "task_started"]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T14:00:02.000Z",
                "type": "response_item",
                "payload": ["type": "message", "role": "assistant"]
            ]),
            try codexTokenLine(stamp: "2026-03-01T14:00:03.000Z", input: 50, output: 100, lastTotal: 150, cumulative: 150)
        ], to: smallURL.path)

        let smallReader = RolloutReader()
        smallReader.read(smallURL)
        XCTAssertEqual(smallReader.sessionID, "child-session-id")
        XCTAssertEqual(smallReader.samples.count, 1)
        let ts = ISO8601DateParser.parse("2026-03-01T14:00:03.000Z")!.timeIntervalSince1970
        XCTAssertEqual(smallReader.sampleIDs.first, HistoryStore.digest("codex|child-session-id|\(ts)||100"))

        // Large (>8 MiB) rollout hitting readHeaderMetadata path must also keep first session_meta id.
        let bigURL = root.appendingPathComponent("rollout-big-subagent.jsonl")
        var bigText = [
            try jsonLine([
                "timestamp": "2026-03-01T14:10:00.000Z",
                "type": "session_meta",
                "payload": ["id": "child-big-id", "source": ["subagent": "review"]]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T14:00:00.000Z",
                "type": "session_meta",
                "payload": ["id": "parent-big-id"]
            ]),
            try jsonLine([
                "timestamp": "2026-03-01T14:10:00.100Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-codex"]
            ])
        ].joined(separator: "\n") + "\n"
        let filler = "{\"timestamp\":\"2026-03-01T14:10:01Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"padding\",\"data\":\""
            + String(repeating: "a", count: 900) + "\"}}\n"
        bigText += String(repeating: filler, count: 9500) // > 8.5 MiB
        try bigText.write(to: bigURL, atomically: true, encoding: .utf8)

        let bigReader = RolloutReader()
        bigReader.read(bigURL)
        XCTAssertEqual(bigReader.sessionID, "child-big-id")
    }

    // MARK: - 5. OpenCode V1/V2 cache tokens, parser v1->v2 upgrade & independent dual cursors

    func testOpenCodeV1AndV2CacheTokensUpgradeAndDualCursors() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedOpenCodeCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dbPath = root.appendingPathComponent("opencode.db").path
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        try execSQL(db, """
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                data TEXT NOT NULL
            );
            """)

        // Seed rows covering cache.read + cache.write, missing cache, non-numeric cache, zero cache, and huge float overflow.
        let tBase: Int64 = 1_770_000_000_000
        try execSQL(db, """
            INSERT INTO session_message VALUES
                ('v2-both', 's-v2', 'assistant', '{"model":{"id":"claude-v2"},"time":{"completed":\(tBase + 1000)},"tokens":{"input":500,"output":120,"reasoning":30,"cache":{"read":300,"write":80}}}'),
                ('v2-missing', 's-v2', 'assistant', '{"model":{"id":"claude-v2"},"time":{"completed":\(tBase + 2000)},"tokens":{"input":200,"output":50,"reasoning":0}}'),
                ('v2-badtype', 's-v2', 'assistant', '{"model":{"id":"claude-v2"},"time":{"completed":\(tBase + 3000)},"tokens":{"input":210,"output":60,"cache":{"read":"oops","write":true}}}'),
                ('v2-zero', 's-v2', 'assistant', '{"model":{"id":"claude-v2"},"time":{"completed":\(tBase + 4000)},"tokens":{"input":220,"output":70,"cache":{"read":0,"write":0}}}'),
                ('v2-huge', 's-v2', 'assistant', '{"model":{"id":"claude-v2"},"time":{"completed":\(tBase + 5000)},"tokens":{"input":100,"output":10,"cache":{"read":1e30,"write":10}}}');
            INSERT INTO message VALUES
                ('v1-both', 's-v1', '{"role":"assistant","modelID":"gpt-v1","time":{"completed":\(tBase + 1500)},"tokens":{"input":400,"output":90,"reasoning":20,"cache":{"read":150,"write":25}}}'),
                ('v1-read-only', 's-v1', '{"role":"assistant","modelID":"gpt-v1","time":{"completed":\(tBase + 2500)},"tokens":{"input":300,"output":60,"cache":{"read":75}}}');
            """)

        // Simulate pre-upgrade v1 state: v2-both and v1-both already stored with cachedInput == nil and parserVersion == "1".
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let oldV2 = UsageBucket(
            source: .opencode, scope: "opencode:s-v2:v2-both", model: "claude-v2", kind: .call,
            start: Date(timeIntervalSince1970: Double(tBase + 1000) / 1000),
            input: 500, inputReported: true, cachedInput: nil, output: 120, reasoning: 30, total: nil, complete: true
        )
        let oldV1 = UsageBucket(
            source: .opencode, scope: "opencode:s-v1:v1-both", model: "gpt-v1", kind: .call,
            start: Date(timeIntervalSince1970: Double(tBase + 1500) / 1000),
            input: 400, inputReported: true, cachedInput: nil, output: 90, reasoning: 20, total: nil, complete: true
        )
        let legacyCP = IngestCheckpoint(
            source: "opencode", location: dbPath, progress: "\(tBase + 99999)",
            parserVersion: "1", complete: true, updatedAt: Date(timeIntervalSince1970: 1_770_000_000)
        )
        XCTAssertTrue(store.saveUsageCommit([oldV2, oldV1], checkpoint: legacyCP))

        let collector = OpenCodeUsageCollector(path: dbPath)
        let t1 = Date(timeIntervalSince1970: 1_770_001_000)
        let report = collector.collectWithReport(store: store, now: t1)
        XCTAssertEqual(report.usagePhase, .ok)

        let cp = store.checkpoint(source: "opencode", location: dbPath)
        XCTAssertEqual(cp?.parserVersion, OpenCodeUsageCollector.parserVersion)
        XCTAssertEqual(cp?.complete, true)
        XCTAssertEqual(cp?.progress, "v2:\(tBase + 5000),v2-huge;v1:\(tBase + 2500),v1-read-only")

        let buckets = store.usageBuckets(query: .init(sources: [.opencode]))
        XCTAssertEqual(buckets.count, 7, "Upgrade rescan must update old rows in place without duplicating them")
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })

        XCTAssertEqual(byScope["opencode:s-v2:v2-both"]?.cachedInput, 380)
        XCTAssertEqual(byScope["opencode:s-v2:v2-both"]?.input, 500)
        XCTAssertNil(byScope["opencode:s-v2:v2-both"]?.total)

        XCTAssertNil(byScope["opencode:s-v2:v2-missing"]?.cachedInput)
        XCTAssertNil(byScope["opencode:s-v2:v2-badtype"]?.cachedInput)
        XCTAssertEqual(byScope["opencode:s-v2:v2-zero"]?.cachedInput, 0)
        XCTAssertEqual(byScope["opencode:s-v2:v2-huge"]?.cachedInput, Int64.max)

        XCTAssertEqual(byScope["opencode:s-v1:v1-both"]?.cachedInput, 175)
        XCTAssertEqual(byScope["opencode:s-v1:v1-both"]?.input, 400)
        XCTAssertNil(byScope["opencode:s-v1:v1-both"]?.total)
        XCTAssertEqual(byScope["opencode:s-v1:v1-read-only"]?.cachedInput, 75)

        // Idle scan must not rewrite checkpoint.
        let t2 = t1.addingTimeInterval(60)
        let idleReport = collector.collectWithReport(store: store, now: t2)
        XCTAssertEqual(idleReport.usagePhase, .ok)
        XCTAssertEqual(idleReport.usageRecordsWritten, 0)
        XCTAssertEqual(
            store.checkpoint(source: "opencode", location: dbPath)?.updatedAt.timeIntervalSince1970 ?? -1,
            t1.timeIntervalSince1970, accuracy: 0.001,
            "Idle OpenCode scan must not write an unchanged checkpoint"
        )
    }

    func testOpenCodeDualCursorsDoNotDropV2RowsWhenV1HasLaterTimestamp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedOpenCodeDualCursor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dbPath = root.appendingPathComponent("opencode-dual.db").path
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        try execSQL(db, """
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                data TEXT NOT NULL
            );
            """)

        // Insert 2050 V2 rows (timestamps base+1..base+2050) and 1 V1 row with a MUCH later timestamp (base+900000).
        let base: Int64 = 1_771_000_000_000
        try execSQL(db, "BEGIN;")
        var insertStmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "INSERT INTO session_message VALUES (?, 's-v2', 'assistant', ?)", -1, &insertStmt, nil),
            SQLITE_OK
        )
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for i in 1...2050 {
            sqlite3_reset(insertStmt)
            sqlite3_clear_bindings(insertStmt)
            let id = "m-\(i)"
            let data = "{\"model\":{\"id\":\"m-v2\"},\"time\":{\"completed\":\(base + Int64(i) * 1000)},\"tokens\":{\"input\":10,\"output\":5,\"cache\":{\"read\":3}}}"
            id.withCString { _ = sqlite3_bind_text(insertStmt, 1, $0, -1, transient) }
            data.withCString { _ = sqlite3_bind_text(insertStmt, 2, $0, -1, transient) }
            XCTAssertEqual(sqlite3_step(insertStmt), SQLITE_DONE)
        }
        sqlite3_finalize(insertStmt)
        try execSQL(db, """
            INSERT INTO message VALUES (
                'v1-late', 's-v1',
                '{"role":"assistant","modelID":"m-v1","time":{"completed":\(base + 900_000_000)},"tokens":{"input":20,"output":8,"cache":{"write":4}}}'
            );
            COMMIT;
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = OpenCodeUsageCollector(path: dbPath)
        let t1 = Date(timeIntervalSince1970: 1_772_000_000)

        // Pass 1: reads first 2000 V2 rows + 1 late V1 row, marking complete = false with separate cursors.
        let r1 = collector.collectWithReport(store: store, now: t1)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 2001)
        let cp1 = store.checkpoint(source: "opencode", location: dbPath)
        XCTAssertEqual(cp1?.complete, false)
        XCTAssertEqual(cp1?.progress, "v2:\(base + 2000 * 1000),m-2000;v1:\(base + 900_000_000),v1-late")
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.opencode])).count, 2001)

        // Pass 2: finishes remaining 50 V2 rows without being skipped by V1's later timestamp.
        let t2 = t1.addingTimeInterval(60)
        let r2 = collector.collectWithReport(store: store, now: t2)
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 50)
        let cp2 = store.checkpoint(source: "opencode", location: dbPath)
        XCTAssertEqual(cp2?.complete, true)
        XCTAssertEqual(cp2?.progress, "v2:\(base + 2050 * 1000),m-2050;v1:\(base + 900_000_000),v1-late")
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.opencode])).count, 2051)

        // Pass 3: idle run does not rewrite checkpoint.
        let t3 = t2.addingTimeInterval(60)
        let r3 = collector.collectWithReport(store: store, now: t3)
        XCTAssertEqual(r3.usageRecordsWritten, 0)
        XCTAssertEqual(
            store.checkpoint(source: "opencode", location: dbPath)?.updatedAt.timeIntervalSince1970 ?? -1,
            t2.timeIntervalSince1970, accuracy: 0.001
        )
    }

    // MARK: - 6. UsageCollector statusSnapshot, onStatusChange, speedBackfillers & rescanNow coalescing

    private final class ControlledMockCollector: UsageSourceCollector {
        let source: SourceMode
        private let lock = NSLock()
        private(set) var runCount = 0
        var onRun: ((Int) -> SourceCollectReport)?

        init(source: SourceMode) { self.source = source }

        func collect(store: HistoryStore, now: Date) {
            _ = collectWithReport(store: store, now: now)
        }

        func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
            lock.lock()
            runCount += 1
            let current = runCount
            let handler = onRun
            lock.unlock()
            return handler?(current) ?? SourceCollectReport(usagePhase: .ok, usageRecordsWritten: current)
        }
    }

    private final class MockSpeedBackfiller: SpeedBackfillSource {
        let source: SourceMode
        private let lock = NSLock()
        private(set) var runCount = 0
        var samplesPerRun: Int

        init(source: SourceMode, samplesPerRun: Int = 3) {
            self.source = source
            self.samplesPerRun = samplesPerRun
        }

        func backfill(store: HistoryStore, now: Date) -> SourceCollectReport {
            lock.lock()
            runCount += 1
            let written = samplesPerRun
            lock.unlock()
            return SourceCollectReport(
                speedBackfillPhase: .ok,
                speedSamplesWritten: written,
                detail: "Backfilled \(written) samples"
            )
        }
    }

    func testUsageCollectorStatusSnapshotOnStatusChangeAndRescanNowCoalescing() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCollectorStatus-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        let mockUsage = ControlledMockCollector(source: .codex)
        let mockBackfill = MockSpeedBackfiller(source: .codex, samplesPerRun: 7)
        let collector = UsageCollector(
            store: store,
            interval: 60,
            collectors: [mockUsage],
            speedBackfillers: [mockBackfill]
        )

        // Initial snapshot must be idle and non-running.
        let initial = collector.statusSnapshot()
        XCTAssertFalse(initial.isRunning)
        XCTAssertNil(initial.lastRunAt)
        XCTAssertNil(initial.lastCompletedAt)
        XCTAssertNil(initial.lastDuration)
        XCTAssertEqual(initial.sources[.codex], .idle(source: .codex))

        // Gate run #1 so we can issue concurrent rescanNow calls while running.
        let run1Entered = DispatchSemaphore(value: 0)
        let releaseRun1 = DispatchSemaphore(value: 0)
        mockUsage.onRun = { invocation in
            if invocation == 1 {
                run1Entered.signal()
                _ = releaseRun1.wait(timeout: .now() + 5)
                return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 11, detail: "pass-1")
            }
            return SourceCollectReport(usagePhase: .warning, usageRecordsWritten: 4, usageError: "partial-warn", detail: "pass-2")
        }

        var observedStatuses: [CollectorStatusSnapshot] = []
        var observerAStatuses: [CollectorStatusSnapshot] = []
        var observerBStatuses: [CollectorStatusSnapshot] = []
        var onChangeCount = 0
        collector.onStatusChange = { snapshot in
            XCTAssertTrue(Thread.isMainThread, "onStatusChange must deliver on main queue")
            observedStatuses.append(snapshot)
        }
        let tokenA = collector.addStatusObserver { snapshot in
            XCTAssertTrue(Thread.isMainThread, "addStatusObserver must deliver on main queue")
            observerAStatuses.append(snapshot)
        }
        let tokenB = collector.addStatusObserver { snapshot in
            XCTAssertTrue(Thread.isMainThread, "addStatusObserver must deliver on main queue")
            observerBStatuses.append(snapshot)
        }
        defer {
            collector.removeStatusObserver(tokenA)
            collector.removeStatusObserver(tokenB)
        }
        collector.onChange = {
            XCTAssertTrue(Thread.isMainThread, "onChange must deliver on main queue")
            onChangeCount += 1
        }

        let firstDone = expectation(description: "first rescanNow completes")
        let followUp1Done = expectation(description: "coalesced rescanNow #1 completes")
        let followUp2Done = expectation(description: "coalesced rescanNow #2 completes")
        let followUp3Done = expectation(description: "coalesced rescanNow #3 completes")
        var firstSnapshot: CollectorStatusSnapshot?
        var followUpSnapshots: [CollectorStatusSnapshot] = []

        collector.rescanNow { snapshot in
            XCTAssertTrue(Thread.isMainThread)
            firstSnapshot = snapshot
            firstDone.fulfill()
        }

        XCTAssertEqual(run1Entered.wait(timeout: .now() + 3), .success, "First scan must start immediately")

        // While pass 1 is blocked, statusSnapshot() must be readable without blocking and report running.
        let midRun = collector.statusSnapshot()
        XCTAssertTrue(midRun.isRunning)
        XCTAssertEqual(midRun.sources[.codex]?.usagePhase, .running)

        // Trigger 3 concurrent rescanNow requests mid-run: they must coalesce into exactly 1 follow-up run.
        collector.rescanNow { snapshot in
            followUpSnapshots.append(snapshot)
            followUp1Done.fulfill()
        }
        collector.rescanNow { snapshot in
            followUpSnapshots.append(snapshot)
            followUp2Done.fulfill()
        }
        let customQueue = DispatchQueue(label: "tokspeed.test.rescan.delivery")
        collector.rescanNow(deliverOn: customQueue) { snapshot in
            XCTAssertFalse(Thread.isMainThread)
            DispatchQueue.main.async {
                followUpSnapshots.append(snapshot)
                followUp3Done.fulfill()
            }
        }

        // Release run #1 and wait for both pass 1 and the single coalesced follow-up pass 2.
        releaseRun1.signal()
        wait(for: [firstDone, followUp1Done, followUp2Done, followUp3Done], timeout: 5)

        XCTAssertEqual(mockUsage.runCount, 2, "3 mid-run rescanNow calls must coalesce into exactly 1 follow-up scan")
        XCTAssertEqual(mockBackfill.runCount, 2, "Speed backfillers run alongside each scan pass")
        XCTAssertEqual(firstSnapshot?.sources[.codex]?.usageRecordsWrittenLastRun, 11)
        XCTAssertEqual(firstSnapshot?.sources[.codex]?.speedSamplesWrittenLastRun, 7)

        XCTAssertEqual(followUpSnapshots.count, 3)
        for snap in followUpSnapshots {
            XCTAssertFalse(snap.isRunning)
            XCTAssertEqual(snap.sources[.codex]?.usagePhase, .warning)
            XCTAssertEqual(snap.sources[.codex]?.usageRecordsWrittenLastRun, 4)
            XCTAssertEqual(snap.sources[.codex]?.usageLastError, "partial-warn")
            XCTAssertEqual(snap.sources[.codex]?.speedBackfillPhase, .ok)
            XCTAssertEqual(snap.sources[.codex]?.speedSamplesWrittenLastRun, 7)
            XCTAssertNotNil(snap.lastCompletedAt)
            XCTAssertNotNil(snap.lastDuration)
        }

        let finalSnapshot = collector.statusSnapshot()
        XCTAssertFalse(finalSnapshot.isRunning)
        XCTAssertEqual(finalSnapshot.sources[.codex]?.usageRecordsWrittenLastRun, 4)
        XCTAssertEqual(finalSnapshot.sources[.codex]?.detail, "pass-2 · Backfilled 7 samples",
                       "Usage and speed backfill details on the same tool must concatenate instead of overwriting")
        XCTAssertGreaterThanOrEqual(onChangeCount, 2)
        XCTAssertTrue(observedStatuses.contains { $0.isRunning })
        XCTAssertTrue(observedStatuses.contains { !$0.isRunning && $0.sources[.codex]?.usageRecordsWrittenLastRun == 4 })
        // Coalesced follow-up rescan must never emit an intermediate false-idle transition between pass 1 and pass 2.
        XCTAssertEqual(observedStatuses.filter { !$0.isRunning }.count, 1,
                       "Coalesced rescan must emit only one final idle transition without mid-rescan jitter")
        XCTAssertEqual(observedStatuses.last?.isRunning, false)
        // Multicast observers must receive the same non-overwritten status stream.
        XCTAssertEqual(observerAStatuses.count, observedStatuses.count)
        XCTAssertEqual(observerBStatuses.count, observedStatuses.count)
        XCTAssertEqual(observerAStatuses.filter { !$0.isRunning }.count, 1)
        XCTAssertEqual(observerBStatuses.filter { !$0.isRunning }.count, 1)

        // Removing one multicast observer must not disrupt the remaining observer or legacy onStatusChange.
        collector.removeStatusObserver(tokenA)
        let countABefore = observerAStatuses.count
        let countBBefore = observerBStatuses.count
        let countLegacyBefore = observedStatuses.count
        let afterRemoveExp = expectation(description: "scan after removing observer A")
        collector.rescanNow { _ in afterRemoveExp.fulfill() }
        wait(for: [afterRemoveExp], timeout: 5)
        let drainExp = expectation(description: "drain main after observer removal")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 1)
        XCTAssertEqual(observerAStatuses.count, countABefore)
        XCTAssertGreaterThan(observerBStatuses.count, countBBefore)
        XCTAssertGreaterThan(observedStatuses.count, countLegacyBefore)
    }

    // MARK: - 7. Idle zero-read optimization (Codex & Claude) and OpenCode SQLITE_BUSY error handling

    func testCodexAndClaudeIdleScansPerformZeroFileReads() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedIdleZeroRead-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let codexSessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
        let claudeProj = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: codexSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claudeProj, withIntermediateDirectories: true)

        let codexUUID = "66666666-6666-4666-8666-666666666666"
        let codexPath = codexSessions.appendingPathComponent("rollout-2026-03-01T15-00-00-\(codexUUID).jsonl").path
        try writeLines([
            try jsonLine(["timestamp": "2026-03-01T15:00:00Z", "type": "session_meta", "payload": ["id": codexUUID]]),
            try codexTokenLine(stamp: "2026-03-01T15:00:05Z", input: 50, output: 10, lastTotal: 60, cumulative: 60)
        ], to: codexPath)

        let claudePath = claudeProj.appendingPathComponent("idle.jsonl").path
        try writeLines([
            try jsonLine([
                "timestamp": "2026-03-01T15:00:05Z", "type": "assistant", "requestId": "req-idle",
                "message": [
                    "id": "msg-idle", "model": "claude-idle", "stop_reason": "end_turn",
                    "usage": ["input_tokens": 80, "output_tokens": 20]
                ]
            ])
        ], to: claudePath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let codex = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        let claude = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path)
        let t1 = Date(timeIntervalSince1970: 1_772_380_000)

        XCTAssertEqual(codex.collectWithReport(store: store, now: t1).usageRecordsWritten, 1)
        XCTAssertEqual(claude.collectWithReport(store: store, now: t1).usageRecordsWritten, 1)

        // Revoke read permissions while preserving inode/size/mtime: if either collector
        // tried to open/read the tail of an unchanged file, scanJSONL would report an error.
        let fm = FileManager.default
        let codexMtime = try fm.attributesOfItem(atPath: codexPath)[.modificationDate] as! Date
        let claudeMtime = try fm.attributesOfItem(atPath: claudePath)[.modificationDate] as! Date
        try fm.setAttributes([.posixPermissions: 0o000, .modificationDate: codexMtime], ofItemAtPath: codexPath)
        try fm.setAttributes([.posixPermissions: 0o000, .modificationDate: claudeMtime], ofItemAtPath: claudePath)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: codexPath)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: claudePath)
        }

        let t2 = t1.addingTimeInterval(60)
        let codexIdle = codex.collectWithReport(store: store, now: t2)
        let claudeIdle = claude.collectWithReport(store: store, now: t2)
        XCTAssertEqual(codexIdle.usagePhase, .ok)
        XCTAssertNil(codexIdle.usageError)
        XCTAssertEqual(claudeIdle.usagePhase, .ok)
        XCTAssertNil(claudeIdle.usageError)
        XCTAssertEqual(store.checkpoint(source: "codex", location: codexPath)?.updatedAt.timeIntervalSince1970 ?? -1,
                       t1.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(store.checkpoint(source: "claude", location: claudePath)?.updatedAt.timeIntervalSince1970 ?? -1,
                       t1.timeIntervalSince1970, accuracy: 0.001)

        // Restore permissions and append a new call: needsScan must immediately become true.
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: codexPath)
        try appendLines([
            try codexTokenLine(stamp: "2026-03-01T15:02:00Z", input: 70, output: 30, lastTotal: 100, cumulative: 160)
        ], to: codexPath)
        let codexResumed = codex.collectWithReport(store: store, now: t2.addingTimeInterval(60))
        XCTAssertEqual(codexResumed.usagePhase, .ok)
        XCTAssertEqual(codexResumed.usageRecordsWritten, 1)
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.codex])).count, 2)
    }

    func testCodexChildWithoutCumulativeTotalRequiresChildActivityAndLaterTimestamp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedCodexNoCum-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

        let childUUID = "77777777-7777-4777-8777-777777777777"
        let path = sessions.appendingPathComponent("rollout-2026-03-01T16-00-00-\(childUUID).jsonl").path
        try writeLines([
            try jsonLine([
                "timestamp": "2026-03-01T16:00:00Z",
                "type": "session_meta",
                "payload": ["id": childUUID, "source": "subagent"]
            ]),
            // Before any child activity: must be skipped when total_token_usage is missing.
            try codexTokenLine(stamp: "2026-03-01T16:00:00Z", input: 500, output: 100, cumulative: nil),
            try jsonLine([
                "timestamp": "2026-03-01T16:00:01Z",
                "type": "event_msg",
                "payload": ["type": "task_started"]
            ]),
            // After child activity and strictly after childStartTimestamp: must be counted.
            try codexTokenLine(stamp: "2026-03-01T16:00:02Z", input: 90, output: 30, cumulative: nil)
        ], to: path)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CodexUsageCollector(home: root.appendingPathComponent("codex").path)
        collector.collect(store: store, now: Date(timeIntervalSince1970: 1_772_385_000))

        let buckets = store.usageBuckets(query: .init(sources: [.codex]))
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets.first?.input, 90)
        XCTAssertEqual(buckets.first?.output, 30)
    }

    func testOpenCodeReportsErrorAndPreservesCheckpointOnSQLiteBusy() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedOpenCodeBusy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dbPath = root.appendingPathComponent("opencode-busy.db").path
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        try execSQL(db, """
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                data TEXT NOT NULL
            );
            INSERT INTO session_message VALUES (
                'm1', 's1', 'assistant',
                '{"model":{"id":"m-busy"},"time":{"completed":1770000001000},"tokens":{"input":50,"output":20,"cache":{"read":10}}}'
            );
            """)

        try execSQL(db, "BEGIN EXCLUSIVE;")
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = OpenCodeUsageCollector(path: dbPath)
        let t1 = Date(timeIntervalSince1970: 1_772_390_000)

        let busyReport = collector.collectWithReport(store: store, now: t1)
        XCTAssertEqual(busyReport.usagePhase, .error)
        XCTAssertNotNil(busyReport.usageError)
        XCTAssertNil(store.checkpoint(source: "opencode", location: dbPath))

        try execSQL(db, "COMMIT;")
        let okReport = collector.collectWithReport(store: store, now: t1.addingTimeInterval(60))
        XCTAssertEqual(okReport.usagePhase, .ok)
        XCTAssertEqual(okReport.usageRecordsWritten, 1)
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.opencode])).first?.cachedInput, 10)
    }

    func testOpenCodeCompoundCursorSameMillisecondAcrossBatchesAndLegacyUpgrade() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedOpenCodeCompoundCursor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dbPath = root.appendingPathComponent("opencode-same-ms.db").path
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        try execSQL(db, """
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                data TEXT NOT NULL
            );
            """)

        // Insert 5 V2 messages sharing the exact same integer millisecond timestamp,
        // plus 3 V2 messages with fractional millisecond timestamps (same + sub-ms distinct),
        // and 5 V1 messages sharing the exact same millisecond timestamp (including special chars in ID).
        let sameMs: Int64 = 1_773_500_000_000
        try execSQL(db, """
            INSERT INTO session_message VALUES
                ('v2-01', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs)},"tokens":{"input":10,"output":5}}'),
                ('v2-02', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs)},"tokens":{"input":11,"output":5}}'),
                ('v2-03;semi,comma', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs)},"tokens":{"input":12,"output":5}}'),
                ('v2-04', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs)},"tokens":{"input":13,"output":5}}'),
                ('v2-05', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs)},"tokens":{"input":14,"output":5}}'),
                ('v2-f1', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs).25},"tokens":{"input":15,"output":5}}'),
                ('v2-f2', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs).25},"tokens":{"input":16,"output":5}}'),
                ('v2-f3', 's2', 'assistant', '{"model":{"id":"m-v2"},"time":{"completed":\(sameMs).75},"tokens":{"input":17,"output":5}}');
            INSERT INTO message VALUES
                ('v1-01', 's1', '{"role":"assistant","modelID":"m-v1","time":{"completed":\(sameMs)},"tokens":{"input":20,"output":6}}'),
                ('v1-02', 's1', '{"role":"assistant","modelID":"m-v1","time":{"completed":\(sameMs)},"tokens":{"input":21,"output":6}}'),
                ('v1-03', 's1', '{"role":"assistant","modelID":"m-v1","time":{"completed":\(sameMs)},"tokens":{"input":22,"output":6}}'),
                ('v1-04', 's1', '{"role":"assistant","modelID":"m-v1","time":{"completed":\(sameMs)},"tokens":{"input":23,"output":6}}'),
                ('v1-05', 's1', '{"role":"assistant","modelID":"m-v1","time":{"completed":\(sameMs)},"tokens":{"input":24,"output":6}}');
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        // Small batchLimit = 2 forces multiple cross-batch boundaries right inside identical millisecond groups.
        let collector = OpenCodeUsageCollector(path: dbPath, batchLimit: 2)
        var now = Date(timeIntervalSince1970: 1_773_500_100)

        var passes = 0
        var totalWritten = 0
        while passes < 10 {
            passes += 1
            now = now.addingTimeInterval(1)
            let report = collector.collectWithReport(store: store, now: now)
            XCTAssertEqual(report.usagePhase, .ok)
            totalWritten += report.usageRecordsWritten
            if store.checkpoint(source: "opencode", location: dbPath)?.complete == true {
                break
            }
        }

        XCTAssertLessThan(passes, 10, "Multi-batch scan must reach completion without looping")
        let allBuckets = store.usageBuckets(query: .init(sources: [.opencode]))
        XCTAssertEqual(allBuckets.count, 13, "All 8 V2 + 5 V1 same-millisecond and fractional-ms messages must be ingested with zero drops")
        XCTAssertEqual(totalWritten, 13)
        let scopes = Set(allBuckets.map(\.scope))
        for expected in ["opencode:s2:v2-01", "opencode:s2:v2-02", "opencode:s2:v2-03;semi,comma",
                         "opencode:s2:v2-04", "opencode:s2:v2-05", "opencode:s2:v2-f1",
                         "opencode:s2:v2-f2", "opencode:s2:v2-f3",
                         "opencode:s1:v1-01", "opencode:s1:v1-02", "opencode:s1:v1-03",
                         "opencode:s1:v1-04", "opencode:s1:v1-05"] {
            XCTAssertTrue(scopes.contains(expected), "Missing expected scope \(expected)")
        }

        // Idle pass must write 0 and preserve checkpoint timestamp.
        let cpBeforeIdle = try XCTUnwrap(store.checkpoint(source: "opencode", location: dbPath))
        let idleReport = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(idleReport.usagePhase, .ok)
        XCTAssertEqual(idleReport.usageRecordsWritten, 0)
        XCTAssertEqual(
            store.checkpoint(source: "opencode", location: dbPath)?.updatedAt.timeIntervalSince1970 ?? -1,
            cpBeforeIdle.updatedAt.timeIntervalSince1970, accuracy: 0.001
        )

        // Backward compatibility: legacy v2 progress format without IDs (`v2:<ms>;v1:<ms>`) parses cleanly
        // and recovers any same-millisecond rows before upgrading to compound cursor format.
        let legacyStore = HistoryStore(path: root.appendingPathComponent("legacy-upgrade.sqlite").path)
        let legacyCP = IngestCheckpoint(
            source: "opencode",
            location: dbPath,
            progress: "v2:\(sameMs);v1:\(sameMs)",
            parserVersion: OpenCodeUsageCollector.parserVersion,
            complete: false,
            updatedAt: now
        )
        XCTAssertTrue(legacyStore.saveUsageCommit([], checkpoint: legacyCP))
        let legacyCollector = OpenCodeUsageCollector(path: dbPath, batchLimit: 20)
        let upgradedReport = legacyCollector.collectWithReport(store: legacyStore, now: now.addingTimeInterval(120))
        XCTAssertEqual(upgradedReport.usagePhase, .ok)
        XCTAssertEqual(legacyStore.usageBuckets(query: .init(sources: [.opencode])).count, 13,
                       "Legacy numeric progress checkpoint must recover same-ms rows without dropping them")
        let upgradedCP = try XCTUnwrap(legacyStore.checkpoint(source: "opencode", location: dbPath))
        XCTAssertTrue(upgradedCP.complete)
        XCTAssertTrue(upgradedCP.progress.contains(",v2-f3"))
        XCTAssertTrue(upgradedCP.progress.contains(",v1-05"))
    }
}
