import AppKit
import Foundation
import SQLite3
import XCTest
@testable import TokSpeedApp

final class UsageHistoryBugfixTests: XCTestCase {
    private func jsonLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8)!
    }

    private func writeLines(_ lines: [String], to path: String) throws {
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func appendLine(_ line: String, to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    // Bug 1: Claude usage identity contained NUL (\0), silently truncated by SQLite C-string APIs.
    func testClaudeUsageScopeNoNulTruncation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        func line(messageID: String, requestID: String, input: Int, output: Int) throws -> String {
            try jsonLine([
                "timestamp": "2026-01-01T00:10:00Z",
                "type": "assistant",
                "requestId": requestID,
                "message": [
                    "id": messageID,
                    "model": "claude-test",
                    "stop_reason": "end_turn",
                    "usage": [
                        "input_tokens": input,
                        "output_tokens": output
                    ]
                ]
            ])
        }

        let logPath = project.appendingPathComponent("session.jsonl").path
        try writeLines([
            try line(messageID: "", requestID: "req-alpha", input: 100, output: 20),
            try line(messageID: "", requestID: "req-beta", input: 200, output: 40),
            try line(messageID: "a:b", requestID: "c", input: 300, output: 60),
            try line(messageID: "a", requestID: "b:c", input: 400, output: 80),
            try line(messageID: "msg-same", requestID: "req-1", input: 50, output: 10),
            try line(messageID: "msg-same", requestID: "req-2", input: 60, output: 12)
        ], to: logPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path)
        collector.collect(store: store, now: Date())

        let buckets = store.usageBuckets(query: .init(sources: [.claude]))
        XCTAssertEqual(buckets.count, 6, "Distinct requestIds and colon-containing IDs must not collide")
        XCTAssertEqual(Set(buckets.map(\.scope)).count, 6)
        XCTAssertTrue(buckets.allSatisfy { !$0.scope.contains("\0") }, "Scope must not contain NUL bytes")
        XCTAssertEqual(buckets.map(\.input).reduce(0, +), 1110)
        XCTAssertEqual(buckets.map(\.output).reduce(0, +), 222)
    }

    // Bug 2: scanJSONL stalled forever when encountering a single JSONL line > 4 MiB.
    func testScanJSONLSkipsOversizedLine() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let logPath = project.appendingPathComponent("oversized.jsonl").path
        let oversizedPadding = String(repeating: "x", count: 5 * 1024 * 1024)
        let oversizedLine = "{\"type\":\"user\",\"blob\":\"\(oversizedPadding)\"}"
        let validLine = try jsonLine([
            "timestamp": "2026-01-01T00:15:00Z",
            "type": "assistant",
            "requestId": "req-after-huge",
            "message": [
                "id": "msg-after-huge",
                "model": "claude-test",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 150, "output_tokens": 35]
            ]
        ])
        try writeLines([oversizedLine, validLine], to: logPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path)
        let t1 = Date(timeIntervalSince1970: 1_770_000_000)
        collector.collect(store: store, now: t1)

        let buckets = store.usageBuckets(query: .init(sources: [.claude]))
        XCTAssertEqual(buckets.count, 1, "Valid line after >4 MiB line must be collected")
        XCTAssertEqual(buckets.first?.input, 150)
        XCTAssertEqual(buckets.first?.output, 35)
        let cp = store.checkpoint(source: "claude", location: logPath)
        XCTAssertEqual(cp?.complete, true, "Checkpoint must advance past oversized line to EOF")

        // Oversized line at EOF without trailing newline must also advance without infinite retry.
        let eofPath = project.appendingPathComponent("oversized-eof.jsonl").path
        try oversizedLine.write(toFile: eofPath, atomically: true, encoding: .utf8)
        collector.collect(store: store, now: t1)
        let eofCP = store.checkpoint(source: "claude", location: eofPath)
        XCTAssertEqual(eofCP?.complete, true, "Oversized line at EOF must not stall as incomplete")
        let eofSize = (try FileManager.default.attributesOfItem(atPath: eofPath)[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertTrue(eofCP?.progress.contains(":\(eofSize):") == true)

        // Appending newline + valid line after the oversized EOF line resumes cleanly.
        let followUpLine = try jsonLine([
            "timestamp": "2026-01-01T00:16:00Z",
            "type": "assistant",
            "requestId": "req-after-eof-huge",
            "message": [
                "id": "msg-after-eof-huge",
                "model": "claude-test",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 77, "output_tokens": 11]
            ]
        ])
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: eofPath))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(("\n" + followUpLine + "\n").utf8))
        try handle.close()
        collector.collect(store: store, now: t1.addingTimeInterval(60))
        let allBuckets = store.usageBuckets(query: .init(sources: [.claude]))
        XCTAssertEqual(allBuckets.count, 2)
        XCTAssertTrue(allBuckets.contains { $0.input == 77 && $0.output == 11 })
    }

    // Bug 3a: scanJSONL must skip empty checkpoint write transactions when file is unchanged.
    func testScanJSONLSkipsUnchangedCheckpointWrite() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug3a-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let logPath = project.appendingPathComponent("stable.jsonl").path
        let line1 = try jsonLine([
            "timestamp": "2026-01-01T00:10:00Z",
            "type": "assistant",
            "requestId": "req-1",
            "message": [
                "id": "msg-1",
                "model": "claude-test",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 10, "output_tokens": 5]
            ]
        ])
        try writeLines([line1], to: logPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path)
        let t1 = Date(timeIntervalSince1970: 1_770_000_000)
        let t2 = Date(timeIntervalSince1970: 1_770_000_120)
        collector.collect(store: store, now: t1)
        let cp1 = store.checkpoint(source: "claude", location: logPath)
        XCTAssertNotNil(cp1)

        collector.collect(store: store, now: t2)
        let cp2 = store.checkpoint(source: "claude", location: logPath)
        XCTAssertEqual(cp2?.updatedAt.timeIntervalSince1970 ?? -1, t1.timeIntervalSince1970, accuracy: 0.001,
                       "Unchanged file must not trigger an empty saveUsageCommit write transaction")
    }

    // Bug 4: ClaudeUsageCollector must not starve new files when > 80 transcripts exist.
    func testClaudeCollectorPrioritizesNewFilesPast80() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug4-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let fm = FileManager.default
        let baseNow = Date(timeIntervalSince1970: 1_770_010_000)
        for index in 0..<85 {
            let name = String(format: "%03d-old.jsonl", index)
            let path = project.appendingPathComponent(name).path
            let line = try jsonLine([
                "timestamp": "2026-01-01T00:10:00Z",
                "type": "assistant",
                "requestId": "old-req-\(index)",
                "message": [
                    "id": "old-msg-\(index)",
                    "model": "claude-test",
                    "stop_reason": "end_turn",
                    "usage": ["input_tokens": 10, "output_tokens": 2]
                ]
            ])
            try writeLines([line], to: path)
            try fm.setAttributes([.modificationDate: baseNow.addingTimeInterval(-3600 + Double(index))], ofItemAtPath: path)
        }
        for index in 0..<10 {
            let name = String(format: "zzz-new-%02d.jsonl", index)
            let path = project.appendingPathComponent(name).path
            let line = try jsonLine([
                "timestamp": "2026-01-01T01:10:00Z",
                "type": "assistant",
                "requestId": "new-req-\(index)",
                "message": [
                    "id": "new-msg-\(index)",
                    "model": "claude-new",
                    "stop_reason": "end_turn",
                    "usage": ["input_tokens": 100, "output_tokens": 20]
                ]
            ])
            try writeLines([line], to: path)
            try fm.setAttributes([.modificationDate: baseNow.addingTimeInterval(-10 + Double(index))], ofItemAtPath: path)
        }

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path)
        collector.collect(store: store, now: baseNow)

        let newBuckets = store.usageBuckets(query: .init(sources: [.claude], model: "claude-new"))
        XCTAssertEqual(newBuckets.count, 10, "Most recently modified transcripts past lexicographical 80 must be collected first")

        // Second pass drains remaining older files.
        collector.collect(store: store, now: baseNow.addingTimeInterval(60))
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.claude])).count, 95)

        // A brand-new 96th transcript must be picked up immediately.
        let latestPath = project.appendingPathComponent("zzzz-brand-new.jsonl").path
        try writeLines([try jsonLine([
            "timestamp": "2026-01-01T02:00:00Z",
            "type": "assistant",
            "requestId": "latest-req",
            "message": [
                "id": "latest-msg",
                "model": "claude-latest",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 55, "output_tokens": 11]
            ]
        ])], to: latestPath)
        try fm.setAttributes([.modificationDate: baseNow.addingTimeInterval(120)], ofItemAtPath: latestPath)

        collector.collect(store: store, now: baseNow.addingTimeInterval(120))
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.claude], model: "claude-latest")).count, 1)
    }

    // Bug 5a: ClaudeReader must keep sampleIDs aligned with samples when sorted out of order.
    func testClaudeReaderSortsSampleIDsWithSamples() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug5a-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let logPath = project.appendingPathComponent("session.jsonl").path
        let lines = [
            try jsonLine(["type": "api-request", "id": "req-late", "timestamp": "2026-01-01T00:00:10Z"]),
            try jsonLine(["type": "api-request", "id": "req-early", "timestamp": "2026-01-01T00:00:01Z"]),
            try jsonLine([
                "type": "assistant", "requestRef": "req-late", "timestamp": "2026-01-01T00:00:20Z",
                "message": [
                    "id": "msg-late", "model": "claude-test", "stop_reason": "end_turn",
                    "usage": ["input_tokens": 50, "output_tokens": 500]
                ]
            ]),
            try jsonLine([
                "type": "assistant", "requestRef": "req-early", "timestamp": "2026-01-01T00:00:05Z",
                "message": [
                    "id": "msg-early", "model": "claude-test", "stop_reason": "end_turn",
                    "usage": ["input_tokens": 10, "output_tokens": 100]
                ]
            ])
        ]
        try writeLines(lines, to: logPath)

        let reader = ClaudeReader(home: root.path)
        reader.poll(now: ISO8601DateParser.parse("2026-01-01T00:01:00Z")!)

        XCTAssertEqual(reader.samples.map(\.output), [100, 500])
        XCTAssertEqual(reader.sampleIDs, ["msg-early", "msg-late"])
        let history = reader.completedSpeedSamples()
        XCTAssertEqual(history.map(\.sampleID), ["claude:msg-early", "claude:msg-late"])
        XCTAssertEqual(history.map(\.output), [100, 500])
    }

    // Bug 5b: CursorReader must keep sampleIDs aligned with samples when sorted out of order.
    func testCursorReaderSortsSampleIDsWithSamples() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug5b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let logPath = root.appendingPathComponent("events.jsonl").path
        let baseNs: Int64 = 1_770_000_000_000_000_000
        let sec: Int64 = 1_000_000_000
        let lines = [
            try jsonLine([
                "event": "beforeSubmitPrompt",
                "ids": ["conversation_id": "conv-a", "generation_id": "gen-late"],
                "model": "cursor-test",
                "received_unix_ns": baseNs + 10 * sec
            ]),
            try jsonLine([
                "event": "beforeSubmitPrompt",
                "ids": ["conversation_id": "conv-b", "generation_id": "gen-early"],
                "model": "cursor-test",
                "received_unix_ns": baseNs + 1 * sec
            ]),
            try jsonLine([
                "event": "stop", "status": "completed",
                "ids": ["conversation_id": "conv-a", "generation_id": "gen-late"],
                "model": "cursor-test",
                "received_unix_ns": baseNs + 20 * sec,
                "measurements": ["input_tokens": 50, "output_tokens": 500]
            ]),
            try jsonLine([
                "event": "stop", "status": "completed",
                "ids": ["conversation_id": "conv-b", "generation_id": "gen-early"],
                "model": "cursor-test",
                "received_unix_ns": baseNs + 5 * sec,
                "measurements": ["input_tokens": 10, "output_tokens": 100]
            ])
        ]
        try writeLines(lines, to: logPath)

        let reader = CursorReader(logPath: logPath)
        reader.poll(now: Date(timeIntervalSince1970: 1_770_000_060))

        XCTAssertEqual(reader.samples.map(\.output), [100, 500])
        XCTAssertEqual(reader.sampleIDs, ["cursor:conv-b|gen-early", "cursor:conv-a|gen-late"])
        let history = reader.completedSpeedSamples()
        XCTAssertEqual(history.map(\.sampleID), ["cursor:conv-b|gen-early", "cursor:conv-a|gen-late"])
        XCTAssertEqual(history.map(\.output), [100, 500])
    }

    // Bug 1b: HistoryStore UTF-8 length binding/reading preserves embedded NULs and empty strings safely.
    func testHistoryStorePreservesEmbeddedNulText() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug1b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_770_000_000)

        let b1 = UsageBucket(source: .claude, scope: "raw:a\0b", model: "", kind: .call, start: now,
                             input: 10, inputReported: true, cachedInput: nil, output: 5,
                             reasoning: 0, total: nil, complete: true)
        let b2 = UsageBucket(source: .claude, scope: "raw:a\0c", model: "", kind: .call, start: now,
                             input: 20, inputReported: true, cachedInput: nil, output: 6,
                             reasoning: 0, total: nil, complete: true)
        XCTAssertEqual(store.saveUsage([b1, b2]), 2)
        let loaded = store.usageBuckets(query: .init(sources: [.claude]))
        XCTAssertEqual(Set(loaded.map(\.scope)), ["raw:a\0b", "raw:a\0c"])
        XCTAssertTrue(loaded.allSatisfy { $0.model == "" })
    }

    // Bug 3b: AntigravityUsageCollector collects steps even without gen_metadata table,
    // skips unchanged DBs (no reopen / no empty commit), and detects WAL-only writes.
    func testAntigravityCollectorDecouplesGenMetadataAndDetectsWAL() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug3b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        func exec(_ db: OpaquePointer?, _ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AntigravityUsageFixture", code: 1)
            }
        }
        func varint(_ input: UInt64) -> Data {
            var value = input
            var bytes = Data()
            while value >= 128 {
                bytes.append(UInt8(value & 0x7f) | 0x80)
                value >>= 7
            }
            bytes.append(UInt8(value))
            return bytes
        }
        func fieldInt(_ number: UInt64, _ value: UInt64) -> Data { varint(number << 3) + varint(value) }
        func fieldBytes(_ number: UInt64, _ data: Data) -> Data {
            varint((number << 3) | 2) + varint(UInt64(data.count)) + data
        }
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        func stepBlob(endSec: UInt64, input: UInt64, output: UInt64, responseID: String, model: String) -> String {
            let endDuration = fieldBytes(7, fieldInt(1, endSec))
            let usage = fieldInt(2, input) + fieldInt(3, output) + fieldBytes(11, Data(responseID.utf8))
            let modelInfo = fieldBytes(24, fieldBytes(12, Data(model.utf8)))
            return "X'\(hex(endDuration + fieldBytes(9, usage) + modelInfo))'"
        }

        let convID = "44444444-4444-4444-8444-444444444444"
        let summaryPath = root.appendingPathComponent("conversation_summaries.db").path
        let convPath = convDir.appendingPathComponent("\(convID).db").path

        var summaryDB: OpaquePointer?
        var convDB: OpaquePointer?
        defer { sqlite3_close_v2(summaryDB); sqlite3_close_v2(convDB) }
        XCTAssertEqual(sqlite3_open(summaryPath, &summaryDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_open(convPath, &convDB), SQLITE_OK)
        try exec(summaryDB, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries (conversation_id TEXT);
            INSERT INTO conversation_summaries VALUES ('\(convID)');
            """)
        // Deliberately NO gen_metadata table! Only steps table.
        try exec(convDB, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);
            INSERT INTO steps VALUES (0, \(stepBlob(endSec: 1_770_000_010, input: 120, output: 30, responseID: "resp-1", model: "gemini-test")));
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = AntigravityUsageCollector(roots: { [root.path] })
        let t1 = Date(timeIntervalSince1970: 1_770_000_100)
        let t2 = Date(timeIntervalSince1970: 1_770_000_200)
        let t3 = Date(timeIntervalSince1970: 1_770_000_300)

        collector.collect(store: store, now: t1)
        let firstBuckets = store.usageBuckets(query: .init(sources: [.antigravity]))
        XCTAssertEqual(firstBuckets.count, 1, "steps usage must be collected even when gen_metadata table is absent")
        XCTAssertEqual(firstBuckets.first?.input, 120)
        XCTAssertEqual(firstBuckets.first?.output, 30)
        XCTAssertEqual(firstBuckets.first?.model, "gemini-test")

        let readsAfterFirst = collector.databaseReadCount
        let cp1 = store.checkpoint(source: "antigravity", location: convPath)
        XCTAssertEqual(cp1?.complete, true)

        // Second run with unchanged .db and -wal must not reopen DB or write checkpoint.
        collector.collect(store: store, now: t2)
        XCTAssertEqual(collector.databaseReadCount, readsAfterFirst, "Unchanged Antigravity DB must be skipped")
        let cp2 = store.checkpoint(source: "antigravity", location: convPath)
        XCTAssertEqual(cp2?.updatedAt.timeIntervalSince1970 ?? -1, t1.timeIntervalSince1970, accuracy: 0.001,
                       "Unchanged Antigravity DB must not rewrite checkpoint")

        // Write a new step that stays in -wal (main .db bytes unchanged).
        let mainBefore = try Data(contentsOf: URL(fileURLWithPath: convPath))
        try exec(convDB, """
            INSERT INTO steps VALUES (1, \(stepBlob(endSec: 1_770_000_250, input: 240, output: 60, responseID: "resp-2", model: "gemini-test")));
            """)
        let mainAfter = try Data(contentsOf: URL(fileURLWithPath: convPath))
        XCTAssertEqual(mainBefore, mainAfter, "Sanity check: write remained in WAL")

        collector.collect(store: store, now: t3)
        let afterWAL = store.usageBuckets(query: .init(sources: [.antigravity]))
        XCTAssertEqual(afterWAL.count, 2, "WAL-only commit must invalidate stamp and be collected")
        XCTAssertEqual(afterWAL.map(\.output).reduce(0, +), 90)
        XCTAssertGreaterThan(collector.databaseReadCount, readsAfterFirst)

        // Fresh collector (simulating app restart) still skips unchanged conversation DB using persisted stamp.
        let restarted = AntigravityUsageCollector(roots: { [root.path] })
        restarted.collect(store: store, now: t3.addingTimeInterval(60))
        XCTAssertEqual(restarted.databaseReadCount, 1, "Restarted collector reads summary DB once and skips unchanged conversation DB")
    }

    // Bug 3c: HistoryStore reuses prepared statement cleanly across batch upserts (including optional NULL bindings).
    func testHistoryStoreBatchUpsertPreparedStatementReuse() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug3c-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_770_000_000)

        let batch: [UsageBucket] = [
            UsageBucket(source: .claude, scope: "call:batch-1", model: "m1", kind: .call, start: now,
                        input: 100, inputReported: true, cachedInput: 50, output: 20, reasoning: 5, total: 120, complete: true),
            UsageBucket(source: .claude, scope: "call:batch-2", model: "m1", kind: .call, start: now.addingTimeInterval(1),
                        input: 200, inputReported: true, cachedInput: nil, output: 40, reasoning: 0, total: nil, complete: false),
            // Upgrade batch-2 in the same prepared-statement batch:
            UsageBucket(source: .claude, scope: "call:batch-2", model: "m1", kind: .call, start: now.addingTimeInterval(1),
                        input: 250, inputReported: true, cachedInput: nil, output: 50, reasoning: 2, total: nil, complete: true),
            // Lower-quality duplicate of batch-1 must be ignored:
            UsageBucket(source: .claude, scope: "call:batch-1", model: "m1", kind: .call, start: now,
                        input: 10, inputReported: true, cachedInput: nil, output: 1, reasoning: 0, total: nil, complete: false)
        ]
        XCTAssertEqual(store.saveUsage(batch), 3)
        let loaded = store.usageBuckets(query: .init(sources: [.claude]))
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].input, 100)
        XCTAssertEqual(loaded[0].cachedInput, 50)
        XCTAssertEqual(loaded[1].input, 250)
        XCTAssertNil(loaded[1].cachedInput, "Cleared optional binding must remain NULL, not leak previous row's value")
        XCTAssertEqual(loaded[1].output, 50)
    }

    // Bug 3d: HistoryWindowController loads asynchronously off main thread and AppDelegate gates onChange on visibility.
    @MainActor
    func testHistoryWindowAsyncReloadAndVisibilityGate() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug3d-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = Date()
        _ = store.saveUsage([
            UsageBucket(source: .claude, scope: "call:ui-1", model: "claude-ui", kind: .call, start: now,
                        input: 500, inputReported: true, cachedInput: 100, output: 80, reasoning: 0, total: nil, complete: true)
        ])

        let collector = UsageCollector(store: store, interval: 60, collectors: [])
        let suite = "tokspeed.test.bug3d.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let delegate = AppDelegate(defaults: defaults, detectInstalledTools: { [] }, historyStore: store, usageCollector: collector)

        let controller = delegate.prepareHistory()
        controller.pagePopup.selectItem(at: HistoryPage.usage.rawValue)
        controller.reload()

        let loadedExpectation = expectation(description: "HistoryWindowController finishes async reload")
        let deadline = Date().addingTimeInterval(3)
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { timer in
            if controller.numberOfRows(in: controller.usageTableView) == 1 || Date() > deadline {
                timer.invalidate()
                loadedExpectation.fulfill()
            }
        }
        wait(for: [loadedExpectation], timeout: 4)
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 1)
        XCTAssertTrue(controller.usageSummaryLabel.stringValue.contains("500"))

        // Close window (hidden) -> adding new data and firing collector.onChange must NOT trigger reload while hidden.
        controller.window?.close()
        XCTAssertEqual(controller.window?.isVisible, false)
        _ = store.saveUsage([
            UsageBucket(source: .claude, scope: "call:ui-2", model: "claude-ui", kind: .call, start: now.addingTimeInterval(1),
                        input: 600, inputReported: true, cachedInput: nil, output: 90, reasoning: 0, total: nil, complete: true)
        ])
        collector.onChange?()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 1,
                       "Closed history window must not query SQLite on background onChange")
    }

    // Bug 6: Token accumulation saturates at Int64.max instead of trapping on arithmetic overflow.
    func testUsageInt64OverflowProtection() throws {
        XCTAssertEqual(clampedAdd(Int64.max, 1), Int64.max)
        XCTAssertEqual(clampedAdd(Int64.max - 5, 100), Int64.max)
        XCTAssertEqual(clampedAdd(Int64.min, -1), Int64.min)
        XCTAssertEqual(clampedAdd(42, 58), 100)

        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let huge = UsageBucket(source: .claude, scope: "call:huge-1", model: "m-huge", kind: .call, start: now,
                               input: Int64.max - 10, inputReported: true,
                               cachedInput: Int64.max - 5, output: 500,
                               reasoning: Int64.max - 1, total: nil, complete: true)
        XCTAssertEqual(huge.effectiveTotal, Int64.max)
        XCTAssertEqual(huge.quality, Int64.max)

        let stats = UsageStats(buckets: [huge, huge])
        XCTAssertEqual(stats.input, Int64.max)
        XCTAssertEqual(stats.cachedInput, Int64.max)
        XCTAssertEqual(stats.output, 1000)
        XCTAssertEqual(stats.reasoning, Int64.max)
        XCTAssertEqual(stats.total, Int64.max)
        XCTAssertEqual(stats.byDay.first?.input, Int64.max)
        XCTAssertEqual(stats.byDay.first?.cached, Int64.max)
        XCTAssertEqual(stats.byDay.first?.output, 1000)
        XCTAssertEqual(stats.bySource.first?.input, Int64.max)
        XCTAssertEqual(stats.bySource.first?.cached, Int64.max)

        // Collector-level overflow protection: Claude cache sum + Hermes hook total sum.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBug6-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let claudeDir = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let claudeLog = claudeDir.appendingPathComponent("overflow.jsonl").path
        try writeLines([try jsonLine([
            "timestamp": "2026-01-01T00:10:00Z",
            "type": "assistant",
            "requestId": "req-huge-cache",
            "message": [
                "id": "msg-huge-cache",
                "model": "claude-test",
                "stop_reason": "end_turn",
                "usage": [
                    "input_tokens": Int64.max - 5,
                    "output_tokens": 100,
                    "cache_read_input_tokens": Int64.max - 5,
                    "cache_creation_input_tokens": 100
                ]
            ]
        ])], to: claudeLog)

        let hermesHome = root.appendingPathComponent("hermes").path
        let hookPath = (hermesHome as NSString).appendingPathComponent("plugin-data/tokspeed-metrics/calls.jsonl")
        try FileManager.default.createDirectory(atPath: (hookPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try writeLines([try jsonLine([
            "v": 1,
            "session": String(repeating: "a", count: 64),
            "request": String(repeating: "b", count: 64),
            "model": "hermes-test",
            "ended_at": 1_770_000_000,
            "input": Int64.max - 5,
            "output": 100
        ])], to: hookPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        ClaudeUsageCollector(home: root.appendingPathComponent("claude").path).collect(store: store, now: now)
        HermesUsageCollector(home: hermesHome).collect(store: store, now: now)

        let claudeBucket = store.usageBuckets(query: .init(sources: [.claude])).first
        XCTAssertEqual(claudeBucket?.cachedInput, Int64.max)
        XCTAssertEqual(claudeBucket?.effectiveTotal, Int64.max)
        let hermesBucket = store.usageBuckets(query: .init(sources: [.hermes])).first
        XCTAssertEqual(hermesBucket?.total, Int64.max)
        XCTAssertEqual(hermesBucket?.effectiveTotal, Int64.max)
    }
}
