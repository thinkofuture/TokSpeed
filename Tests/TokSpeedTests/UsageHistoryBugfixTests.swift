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
        controller.configure(page: .usage)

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
        XCTAssertEqual(controller.kpiStrip.cards[0].valueText, "580")
        XCTAssertTrue(controller.kpiStrip.cards[1].valueText.contains("500"))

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

        // Reopening via prepareHistory() must reload and display newly persisted records.
        _ = delegate.prepareHistory()
        let reopenExpectation = expectation(description: "HistoryWindowController refreshes on reopen")
        let reopenDeadline = Date().addingTimeInterval(3)
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { timer in
            if controller.numberOfRows(in: controller.usageTableView) == 2 || Date() > reopenDeadline {
                timer.invalidate()
                reopenExpectation.fulfill()
            }
        }
        wait(for: [reopenExpectation], timeout: 4)
        XCTAssertEqual(controller.numberOfRows(in: controller.usageTableView), 2)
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

    // Blocker 1: Upgrading Claude scope format migrates legacy truncated rows without double-counting
    // and preserves orphaned historical rows whose local transcripts were deleted.
    func testClaudeUpgradeMigratesLegacyTruncatedScopesWithoutDoubleCount() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBlocker1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let t1 = ISO8601DateParser.parse("2026-01-01T00:10:00Z")!
        let tStreamPartial = ISO8601DateParser.parse("2026-01-01T00:11:00Z")!
        let tStreamFinal = ISO8601DateParser.parse("2026-01-01T00:11:02Z")!
        let tEmpty = ISO8601DateParser.parse("2026-01-01T00:12:00Z")!
        let tDeleted = ISO8601DateParser.parse("2025-12-01T00:00:00Z")!

        let logPath = project.appendingPathComponent("legacy.jsonl").path
        func claudeLine(stamp: String, messageID: String, requestID: String,
                        input: Int, output: Int, complete: Bool) throws -> String {
            try jsonLine([
                "timestamp": stamp,
                "type": "assistant",
                "requestId": requestID,
                "message": [
                    "id": messageID,
                    "model": "claude-test",
                    "stop_reason": complete ? "end_turn" : NSNull(),
                    "usage": ["input_tokens": input, "output_tokens": output]
                ]
            ])
        }
        try writeLines([
            try claudeLine(stamp: "2026-01-01T00:10:00Z", messageID: "msg-1", requestID: "req-1", input: 120, output: 25, complete: true),
            try claudeLine(stamp: "2026-01-01T00:12:00Z", messageID: "", requestID: "req-alpha", input: 100, output: 20, complete: true),
            try claudeLine(stamp: "2026-01-01T00:12:00Z", messageID: "", requestID: "req-beta", input: 200, output: 40, complete: true)
        ], to: logPath)

        let attrs = try FileManager.default.attributesOfItem(atPath: logPath)
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)

        // Seed store with pre-upgrade truncated rows and a v2 checkpoint already at EOF.
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let legacyRows: [UsageBucket] = [
            UsageBucket(source: .claude, scope: "call:msg-1", model: "claude-test", kind: .call, start: t1,
                        input: 120, inputReported: true, cachedInput: nil, output: 25, reasoning: 0, total: nil, complete: true),
            UsageBucket(source: .claude, scope: "call:", model: "claude-test", kind: .call, start: tEmpty,
                        input: 200, inputReported: true, cachedInput: nil, output: 40, reasoning: 0, total: nil, complete: true),
            UsageBucket(source: .claude, scope: "call:msg-stream", model: "claude-test", kind: .call, start: tStreamPartial,
                        input: 30, inputReported: true, cachedInput: nil, output: 5, reasoning: 0, total: nil, complete: false),
            UsageBucket(source: .claude, scope: "call:deleted-msg", model: "claude-old", kind: .call, start: tDeleted,
                        input: 999, inputReported: true, cachedInput: nil, output: 99, reasoning: 0, total: nil, complete: true),
            UsageBucket(source: .claude, scope: "call:", model: "claude-old", kind: .call, start: tDeleted,
                        input: 55, inputReported: true, cachedInput: nil, output: 11, reasoning: 0, total: nil, complete: true)
        ]
        let oldCheckpoint = IngestCheckpoint(source: "claude", location: logPath,
            progress: "\(inode):\(size):\(mtime):legacy-digest", parserVersion: "2", complete: true, updatedAt: t1)
        XCTAssertTrue(store.saveUsageCommit(legacyRows, checkpoint: oldCheckpoint))
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.claude])).count, 5)

        // Simulate streaming continuation after upgrade: final line for msg-stream arrives with later timestamp.
        let streamPath = project.appendingPathComponent("stream.jsonl").path
        try writeLines([
            try claudeLine(stamp: "2026-01-01T00:11:02Z", messageID: "msg-stream", requestID: "req-stream", input: 180, output: 35, complete: true)
        ], to: streamPath)

        let collector = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path)
        collector.collect(store: store, now: tStreamFinal)

        // Upgraded collector must use independent parserVersion and re-scan the v2 file.
        let updatedCP = store.checkpoint(source: "claude", location: logPath)
        XCTAssertEqual(updatedCP?.parserVersion, ClaudeUsageCollector.parserVersion)
        XCTAssertEqual(updatedCP?.complete, true)

        let buckets = store.usageBuckets(query: .init(sources: [.claude]))
        let scopes = Set(buckets.map(\.scope))
        XCTAssertFalse(scopes.contains("call:msg-1"), "Legacy truncated call:msg-1 must be replaced, not double-counted")
        XCTAssertFalse(scopes.contains("call:msg-stream"), "Legacy partial streaming call:msg-stream must be replaced")
        XCTAssertTrue(scopes.contains("call:5:msg-1:req-1"))
        XCTAssertTrue(scopes.contains("call:10:msg-stream:req-stream"))
        XCTAssertTrue(scopes.contains("call:0::req-alpha"))
        XCTAssertTrue(scopes.contains("call:0::req-beta"))
        XCTAssertTrue(scopes.contains("call:deleted-msg"), "Orphaned row from deleted log must be preserved")
        XCTAssertEqual(buckets.filter { $0.scope == "call:" }.count, 1,
                       "Collided call: at rescanned slot must be removed while unrelated deleted-log call: survives")
        XCTAssertEqual(buckets.first { $0.scope == "call:" }?.start, tDeleted)
        XCTAssertEqual(buckets.count, 6)
        let totalInput: Int64 = buckets.reduce(0) { $0 + $1.input }
        let totalOutput: Int64 = buckets.reduce(0) { $0 + $1.output }
        XCTAssertEqual(totalInput, 1654) // 120 + 180 + 100 + 200 + 999 + 55
        XCTAssertEqual(totalOutput, 230) // 25 + 35 + 20 + 40 + 99 + 11
    }

    // Blocker 2a: Same-inode truncation where afterSize == newOffset < original size must be treated as rotation.
    func testScanJSONLDetectsSameInodeTruncationEqualToNewOffset() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBlocker2a-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let logPath = root.appendingPathComponent("truncated.jsonl").path
        let line1 = "{\"id\":\"first\",\"n\":1}\n"
        // Make total file > 4 MiB so scanJSONL consumes line1 (newOffset = line1.utf8.count) while original size > 4 MiB.
        let filler = String(repeating: "a", count: 5 * 1024 * 1024) + "\n"
        try (line1 + filler).write(toFile: logPath, atomically: true, encoding: .utf8)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        var didTruncate = false
        scanJSONL(path: logPath, checkpointSource: "test", store: store, parserVersion: "2", now: now) { data in
            // Truncate the same inode to exact size == newOffset (< original 5 MiB size) mid-scan!
            if !didTruncate {
                didTruncate = true
                XCTAssertEqual(truncate(logPath, off_t(line1.utf8.count)), 0)
            }
            guard !data.isEmpty else { return nil }
            return UsageBucket(source: .claude, scope: "call:stale", model: "m", kind: .call, start: now,
                               input: 10, inputReported: true, cachedInput: nil, output: 5,
                               reasoning: 0, total: nil, complete: true)
        }

        XCTAssertTrue(didTruncate)
        XCTAssertTrue(store.usageBuckets().isEmpty, "Mid-scan same-inode truncation must discard stale parsed buckets")
        let cp = store.checkpoint(source: "test", location: logPath)
        XCTAssertEqual(cp?.complete, false)
        XCTAssertTrue(cp?.progress.contains(":0:") == true,
                      "Checkpoint must reset to offset 0 instead of advancing to truncated file size")

        // Next scan reads the truncated file cleanly from byte 0.
        scanJSONL(path: logPath, checkpointSource: "test", store: store, parserVersion: "2", now: now.addingTimeInterval(60)) { data in
            guard !data.isEmpty else { return nil }
            return UsageBucket(source: .claude, scope: "call:fresh", model: "m", kind: .call, start: now,
                               input: 42, inputReported: true, cachedInput: nil, output: 7,
                               reasoning: 0, total: nil, complete: true)
        }
        let buckets = store.usageBuckets()
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets.first?.scope, "call:fresh")
    }

    // Blocker 2b: A single line exceeding maxSkipBudget advances incrementally across runs without
    // exceeding budget, never parses mid-line fragments, and collects subsequent valid lines.
    func testScanJSONLOversizedLineRespectsSkipBudgetAcrossPasses() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBlocker2b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let logPath = project.appendingPathComponent("giant.jsonl").path
        let budget: Int64 = 5 * 1024 * 1024
        // Embed a fake valid JSON fragment right at the 5 MiB pause boundary inside an 11 MiB single line.
        let fakeEmbedded = try jsonLine([
            "timestamp": "2026-01-01T00:10:00Z",
            "type": "assistant",
            "requestId": "req-fake-fragment",
            "message": [
                "id": "msg-fake-fragment",
                "model": "claude-fake",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 9999, "output_tokens": 9999]
            ]
        ])
        let prefixPad = String(repeating: "x", count: Int(budget))
        let suffixPad = String(repeating: "y", count: 6 * 1024 * 1024)
        let giantLine = prefixPad + fakeEmbedded + suffixPad
        let validLine = try jsonLine([
            "timestamp": "2026-01-01T00:20:00Z",
            "type": "assistant",
            "requestId": "req-after-giant",
            "message": [
                "id": "msg-after-giant",
                "model": "claude-real",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 333, "output_tokens": 77]
            ]
        ])
        try writeLines([giantLine, validLine], to: logPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = ClaudeUsageCollector(home: root.appendingPathComponent("claude").path, maxSkipBudget: budget)
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)

        func savedOffset() -> Int64 {
            let parts = (store.checkpoint(source: "claude", location: logPath)?.progress ?? "").split(separator: ":")
            return parts.count >= 2 ? (Int64(parts[1]) ?? -1) : -1
        }

        // Pass 1: advances exactly up to 5 MiB budget, stays in :skip mode, incomplete, 0 buckets.
        collector.collect(store: store, now: t0)
        let cp1 = store.checkpoint(source: "claude", location: logPath)
        XCTAssertEqual(cp1?.complete, false)
        XCTAssertTrue(cp1?.progress.hasSuffix(":skip") == true)
        XCTAssertEqual(savedOffset(), budget)
        XCTAssertTrue(store.usageBuckets(query: .init(sources: [.claude])).isEmpty)

        // Pass 2: advances by another 5 MiB (to 10 MiB), still in :skip mode, never parses fakeEmbedded.
        collector.collect(store: store, now: t0.addingTimeInterval(60))
        let cp2 = store.checkpoint(source: "claude", location: logPath)
        XCTAssertEqual(cp2?.complete, false)
        XCTAssertTrue(cp2?.progress.hasSuffix(":skip") == true)
        XCTAssertEqual(savedOffset(), budget * 2)
        XCTAssertTrue(store.usageBuckets(query: .init(sources: [.claude])).isEmpty)

        // Pass 3: crosses the newline at ~11 MiB, exits :skip mode, and parses validLine.
        collector.collect(store: store, now: t0.addingTimeInterval(120))
        let cp3 = store.checkpoint(source: "claude", location: logPath)
        XCTAssertEqual(cp3?.complete, true)
        XCTAssertFalse(cp3?.progress.hasSuffix(":skip") == true)
        let buckets = store.usageBuckets(query: .init(sources: [.claude]))
        XCTAssertEqual(buckets.count, 1, "Only the valid line after the giant line must be collected")
        XCTAssertEqual(buckets.first?.model, "claude-real")
        XCTAssertEqual(buckets.first?.input, 333)
        XCTAssertEqual(buckets.first?.output, 77)
    }

    // Blocker 3: Transient SQLITE_BUSY must not cache a stableStamp or mark complete;
    // releasing the lock lets the next run ingest cleanly.
    func testAntigravityCollectorDoesNotCacheStampOnSQLiteBusy() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedBlocker3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        func exec(_ db: OpaquePointer?, _ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AntigravityBusyFixture", code: 1)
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
        func stepBlob(endSec: UInt64, input: UInt64, output: UInt64, responseID: String) -> String {
            let endDuration = fieldBytes(7, fieldInt(1, endSec))
            let usage = fieldInt(2, input) + fieldInt(3, output) + fieldBytes(11, Data(responseID.utf8))
            let modelInfo = fieldBytes(24, fieldBytes(12, Data("gemini-busy".utf8)))
            return "X'\(hex(endDuration + fieldBytes(9, usage) + modelInfo))'"
        }

        let convID = "55555555-5555-4555-8555-555555555555"
        let summaryPath = root.appendingPathComponent("conversation_summaries.db").path
        let convPath = convDir.appendingPathComponent("\(convID).db").path

        var summaryDB: OpaquePointer?
        var convDB: OpaquePointer?
        defer { sqlite3_close_v2(summaryDB); sqlite3_close_v2(convDB) }
        XCTAssertEqual(sqlite3_open(summaryPath, &summaryDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_open(convPath, &convDB), SQLITE_OK)
        try exec(summaryDB, """
            CREATE TABLE conversation_summaries (conversation_id TEXT);
            INSERT INTO conversation_summaries VALUES ('\(convID)');
            """)
        try exec(convDB, """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);
            INSERT INTO steps VALUES (0, \(stepBlob(endSec: 1_770_000_010, input: 88, output: 22, responseID: "resp-busy-1")));
            """)

        // Hold an EXCLUSIVE transaction on convDB so read-only queries hit SQLITE_BUSY.
        try exec(convDB, "BEGIN EXCLUSIVE;")
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = AntigravityUsageCollector(roots: { [root.path] })
        let t1 = Date(timeIntervalSince1970: 1_770_000_100)
        collector.collect(store: store, now: t1)

        XCTAssertTrue(store.usageBuckets(query: .init(sources: [.antigravity])).isEmpty)
        XCTAssertNil(store.checkpoint(source: "antigravity", location: convPath),
                     "SQLITE_BUSY failure must not write a cached stableStamp checkpoint")

        // Release lock and retry: next collect must succeed and persist usage + complete checkpoint.
        try exec(convDB, "COMMIT;")
        collector.collect(store: store, now: t1.addingTimeInterval(60))
        let buckets = store.usageBuckets(query: .init(sources: [.antigravity]))
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets.first?.input, 88)
        XCTAssertEqual(buckets.first?.output, 22)
        XCTAssertEqual(store.checkpoint(source: "antigravity", location: convPath)?.complete, true)
    }

    // Performance regression: HistoryStore must reuse persistent read/write SQLite connections
    // and support single-transaction batch commits instead of open/close WAL checkpoint storms.
    func testHistoryStorePersistentConnectionsAndBatchCommits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedPersistentConn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        XCTAssertEqual(store.connectionOpenCount, 1, "init should open only the persistent write connection")

        let now = Date(timeIntervalSince1970: 1_775_000_000)
        // Perform 20 individual usage commits and 20 reads — connections must stay reused (<= 2 total).
        for i in 0..<20 {
            let bucket = UsageBucket(
                source: .antigravity,
                scope: "call:reuse-\(i)",
                model: "gemini-test",
                kind: .call,
                start: now.addingTimeInterval(Double(i)),
                input: 100,
                inputReported: true,
                cachedInput: 10,
                output: 20,
                reasoning: 0,
                total: nil,
                complete: true
            )
            let cp = IngestCheckpoint(
                source: "antigravity",
                location: "/tmp/conv-\(i).db",
                progress: "\(i);stamp-\(i)",
                parserVersion: "3",
                complete: true,
                updatedAt: now
            )
            XCTAssertTrue(store.saveUsageCommit([bucket], checkpoint: cp))
            _ = store.checkpoint(source: "antigravity", location: "/tmp/conv-\(i).db")
            _ = store.todayUsageTotal(now: now)
        }
        XCTAssertEqual(store.connectionOpenCount, 2,
                       "Repeated reads and writes must reuse persistent write + read SQLite connections")
        XCTAssertEqual(store.commitCount, 20)

        // Batch usage commit writes multiple conversations + checkpoints in ONE transaction.
        let commitsBeforeBatch = store.commitCount
        let usageBatches: [(buckets: [UsageBucket], checkpoint: IngestCheckpoint)] = (0..<5).map { idx in
            let bucket = UsageBucket(
                source: .antigravity,
                scope: "call:batch-\(idx)",
                model: "gemini-test",
                kind: .call,
                start: now.addingTimeInterval(Double(100 + idx)),
                input: 50,
                inputReported: true,
                cachedInput: nil,
                output: 15,
                reasoning: 0,
                total: nil,
                complete: true
            )
            let cp = IngestCheckpoint(
                source: "antigravity",
                location: "/tmp/batch-\(idx).db",
                progress: "1;batch-\(idx)",
                parserVersion: "3",
                complete: true,
                updatedAt: now
            )
            return ([bucket], cp)
        }
        let usageResult = store.saveUsageBatches(usageBatches)
        XCTAssertTrue(usageResult.committed)
        XCTAssertEqual(usageResult.written, 5)
        XCTAssertEqual(store.commitCount, commitsBeforeBatch + 1, "saveUsageBatches must commit in a single transaction")
        XCTAssertEqual(store.checkpoints(source: "antigravity").count, 25)

        // Batch speed commit writes multiple speed samples + checkpoints in ONE transaction.
        let commitsBeforeSpeed = store.commitCount
        let speedBatches: [(samples: [SpeedHistorySample], checkpoint: IngestCheckpoint)] = (0..<4).map { idx in
            let sample = SpeedHistorySample(
                source: .antigravity,
                sampleID: "speed-batch-\(idx)",
                completedAt: now.addingTimeInterval(Double(200 + idx)),
                output: 120,
                duration: 2.0,
                speed: 60.0,
                basis: .stream,
                model: "gemini-test",
                firstToken: 0.4
            )
            let cp = IngestCheckpoint(
                source: "antigravity:speed",
                location: "/tmp/speed-\(idx).db",
                progress: "k;\(idx);s-\(idx)",
                parserVersion: "1",
                complete: true,
                updatedAt: now
            )
            return ([sample], cp)
        }
        let speedResult = store.saveSpeedBatches(speedBatches)
        XCTAssertTrue(speedResult.committed)
        XCTAssertEqual(speedResult.inserted, 4)
        XCTAssertEqual(store.commitCount, commitsBeforeSpeed + 1, "saveSpeedBatches must commit in a single transaction")
        XCTAssertEqual(store.speedSamples(query: .init(sources: [.antigravity])).count, 4)
        XCTAssertEqual(store.connectionOpenCount, 2)

        // Explicit close followed by read lazily reopens cleanly.
        store.close()
        XCTAssertEqual(store.usageBuckets(query: .init(sources: [.antigravity])).count, 25)
        XCTAssertEqual(store.connectionOpenCount, 3)
    }

    // Performance regression: empty WAL creation/touch and metadata-only ctime changes must not
    // invalidate SQLiteDatabaseStamp, and legacy 5-field / 0-byte-WAL checkpoints must match.
    func testSQLiteDatabaseStampIgnoresEmptyWALAndCtimeAndMatchesLegacy() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedStamp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dbPath = root.appendingPathComponent("conv.db").path
        let walPath = dbPath + "-wal"
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t VALUES (1);", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(db)
        db = nil

        // Clean close removes -wal; stamp should have no active WAL.
        let stampNoWAL = try XCTUnwrap(SQLiteDatabaseStamp(dbPath))
        XCTAssertTrue(stampNoWAL.fingerprint.hasSuffix("|-"))

        // Opening read-only or creating an empty 0-byte WAL must NOT change the stamp.
        FileManager.default.createFile(atPath: walPath, contents: Data())
        let stampEmptyWAL = try XCTUnwrap(SQLiteDatabaseStamp(dbPath))
        XCTAssertEqual(stampNoWAL, stampEmptyWAL, "0-byte WAL must be treated as absent")
        XCTAssertEqual(stampNoWAL.fingerprint, stampEmptyWAL.fingerprint)

        // Metadata-only chmod (changes ctime, preserves mtime/size) must NOT change the stamp.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbPath)
        let stampAfterChmod = try XCTUnwrap(SQLiteDatabaseStamp(dbPath))
        XCTAssertEqual(stampNoWAL, stampAfterChmod, "ctime-only metadata changes must not invalidate stamp")

        // Legacy 5-field (with ctime) + legacy 0-byte WAL fingerprint must match current stamp.
        let dbFileStamp = try XCTUnwrap(LocalFileStamp(dbPath))
        let legacyWithEmptyWAL = "\(dbFileStamp.fingerprint):1796000000.123456|16777234:999999:0:1796600000.1:1796600100.2"
        XCTAssertTrue(stampAfterChmod.matches(savedFingerprint: legacyWithEmptyWAL),
                      "Legacy ctime + 0-byte WAL checkpoints must match to prevent upgrade rescan storms")

        // Legacy fingerprint with a non-empty WAL (>32 bytes) must NOT match an empty-WAL DB.
        let legacyWithNonEmptyWAL = "\(dbFileStamp.fingerprint):1796000000.123456|16777234:999999:4152:1796600000.1:1796600100.2"
        XCTAssertFalse(stampAfterChmod.matches(savedFingerprint: legacyWithNonEmptyWAL),
                       "Disappearance of a non-empty WAL must still invalidate the stamp")

        // Real WAL write (>32 bytes) MUST change the stamp and fail to match old fingerprint.
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &writer), SQLITE_OK)
        defer { sqlite3_close_v2(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO t VALUES (2);", nil, nil, nil), SQLITE_OK)
        let stampWithWALFrames = try XCTUnwrap(SQLiteDatabaseStamp(dbPath))
        XCTAssertNotEqual(stampWithWALFrames, stampNoWAL)
        XCTAssertFalse(stampWithWALFrames.matches(savedFingerprint: stampNoWAL.fingerprint))
        XCTAssertFalse(stampWithWALFrames.matches(savedFingerprint: legacyWithEmptyWAL))
    }

    // Performance regression: AntigravityUsageCollector & AntigravitySpeedBackfiller batch writes
    // into single transactions, respect batchLimit newest-first, stay complete on clean-closed WAL DBs,
    // and perform zero DB reads/commits on idle passes (including after ctime-only changes).
    func testAntigravityCollectorsBatchingEmptyWALAndIdleZeroCommits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedAgBatch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        func exec(_ db: OpaquePointer?, _ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AntigravityBatchFixture", code: 1)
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
        func stepBlob(endSec: UInt64, input: UInt64, output: UInt64, responseID: String) -> String {
            let startDuration = fieldBytes(1, fieldInt(1, endSec - 2))
            let endDuration = fieldBytes(7, fieldInt(1, endSec))
            let usage = fieldInt(2, input) + fieldInt(3, output) + fieldBytes(11, Data(responseID.utf8))
            let modelInfo = fieldBytes(24, fieldBytes(12, Data("gemini-batch".utf8)))
            return "X'\(hex(startDuration + endDuration + fieldBytes(9, usage) + modelInfo))'"
        }
        func genBlob(output: UInt64, responseID: String) -> String {
            let usage = fieldInt(3, output) + fieldBytes(11, Data(responseID.utf8))
            let ttft = fieldBytes(11, fieldInt(1, 1))
            let stream = fieldBytes(12, fieldInt(1, 1))
            let model = fieldBytes(21, Data("gemini-batch".utf8))
            let chat = fieldBytes(4, usage) + ttft + stream + model
            return "X'\(hex(fieldBytes(1, chat) + fieldBytes(2, varint(0))))'"
        }

        let ids = [
            "10000000-0000-4000-8000-000000000001",
            "10000000-0000-4000-8000-000000000002",
            "10000000-0000-4000-8000-000000000003",
            "10000000-0000-4000-8000-000000000004",
            "10000000-0000-4000-8000-000000000005"
        ]
        let summaryPath = root.appendingPathComponent("conversation_summaries.db").path
        var summaryDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(summaryPath, &summaryDB), SQLITE_OK)
        try exec(summaryDB, "PRAGMA journal_mode=WAL; CREATE TABLE conversation_summaries (conversation_id TEXT);")
        for (i, id) in ids.enumerated() {
            try exec(summaryDB, "INSERT INTO conversation_summaries VALUES ('\(id)');")
            let convPath = convDir.appendingPathComponent("\(id).db").path
            var convDB: OpaquePointer?
            XCTAssertEqual(sqlite3_open(convPath, &convDB), SQLITE_OK)
            try exec(convDB, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER);
                CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
                INSERT INTO steps VALUES (0, \(stepBlob(endSec: 1_776_000_000 + UInt64(i * 10), input: 100, output: 40, responseID: "r-\(i)")), 15, 3);
                INSERT INTO gen_metadata VALUES (0, \(genBlob(output: 40, responseID: "r-\(i)")));
                """)
            // Clean close so no -wal file exists on disk initially!
            sqlite3_close_v2(convDB)
            let mtime = Date(timeIntervalSince1970: 1_776_000_000 + Double(i * 60))
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: convPath)
        }
        sqlite3_close_v2(summaryDB)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let usageCollector = AntigravityUsageCollector(roots: { [root.path] }, batchLimit: 3)
        let now = Date(timeIntervalSince1970: 1_776_001_000)

        // Pass 1: scans 3 newest conversations and commits all 3 in ONE transaction.
        let report1 = usageCollector.collectWithReport(store: store, now: now)
        XCTAssertEqual(report1.usagePhase, .ok)
        XCTAssertEqual(report1.usageRecordsWritten, 3)
        XCTAssertNotNil(report1.detail)
        XCTAssertEqual(store.commitCount, 1, "3 conversations must be committed in 1 batched transaction")
        let cps1 = store.checkpoints(source: "antigravity")
        XCTAssertEqual(cps1.count, 3)
        XCTAssertTrue(cps1.values.allSatisfy(\.complete),
                      "Clean-closed WAL DBs must land complete=true on the very first pass")

        // Pass 2: drains remaining 2 conversations in ONE transaction.
        let report2 = usageCollector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(report2.usagePhase, .ok)
        XCTAssertEqual(report2.usageRecordsWritten, 2)
        XCTAssertNil(report2.detail)
        XCTAssertEqual(store.commitCount, 2, "Remaining 2 conversations must be committed in 1 batched transaction")

        // Pass 3 (idle) + metadata-only chmod: ZERO DB opens and ZERO commits.
        let readsBeforeIdle = usageCollector.databaseReadCount
        let commitsBeforeIdle = store.commitCount
        let firstConvPath = convDir.appendingPathComponent("\(ids[0]).db").path
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: firstConvPath)
        let report3 = usageCollector.collectWithReport(store: store, now: now.addingTimeInterval(120))
        XCTAssertEqual(report3.usagePhase, .ok)
        XCTAssertEqual(report3.usageRecordsWritten, 0)
        XCTAssertEqual(usageCollector.databaseReadCount, readsBeforeIdle, "Idle pass must not reopen any conversation DB")
        XCTAssertEqual(store.commitCount, commitsBeforeIdle, "Idle pass must perform zero SQLite commits")

        // AntigravitySpeedBackfiller: all 5 conversations commit in ONE transaction, idle pass = 0 reads & 0 commits.
        let speedBackfiller = AntigravitySpeedBackfiller(roots: { [root.path] }, batchLimit: 60)
        let commitsBeforeSpeed = store.commitCount
        let speedReport1 = speedBackfiller.backfill(store: store, now: now)
        XCTAssertEqual(speedReport1.speedBackfillPhase, .ok)
        XCTAssertEqual(speedReport1.speedSamplesWritten, 5)
        XCTAssertEqual(store.commitCount, commitsBeforeSpeed + 1,
                       "All 5 Antigravity speed backfill conversations must commit in 1 batched transaction")

        let speedReadsBeforeIdle = speedBackfiller.databaseReadCount
        let speedCommitsBeforeIdle = store.commitCount
        let speedReport2 = speedBackfiller.backfill(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(speedReport2.speedBackfillPhase, .ok)
        XCTAssertEqual(speedReport2.speedSamplesWritten, 0)
        XCTAssertEqual(speedBackfiller.databaseReadCount, speedReadsBeforeIdle)
        XCTAssertEqual(store.commitCount, speedCommitsBeforeIdle)
    }

    // Performance regression: AntigravityReader throttles full conversations/ directory scans
    // across 1s ticks while still detecting newly created DBs immediately via directory stamp.
    func testAntigravityReaderThrottlesDirectoryScansAndDetectsNewFilesImmediately() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokSpeedAgDirThrottle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let convDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        func exec(_ db: OpaquePointer?, _ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "AntigravityThrottleFixture", code: 1)
            }
        }
        let summaryPath = root.appendingPathComponent("conversation_summaries.db").path
        var summaryDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(summaryPath, &summaryDB), SQLITE_OK)
        try exec(summaryDB, "CREATE TABLE conversation_summaries (conversation_id TEXT, status TEXT, last_modified_time INTEGER);")
        sqlite3_close_v2(summaryDB)

        let reader = AntigravityReader(root: root.path)
        let base = Date(timeIntervalSince1970: 1_780_000_000)

        // Five 1-second ticks with unchanged directory -> only 1 full directory scan.
        for offset in 0..<5 {
            reader.poll(forceScan: false, now: base.addingTimeInterval(Double(offset)))
        }
        XCTAssertEqual(reader.fullDirectoryScanCount, 1,
                       "Unchanged conversations/ directory must not be re-enumerated on every 1s tick")

        // Creating a new conversation DB updates directory mtime -> immediate full scan on next tick.
        let newID = "20000000-0000-4000-8000-000000000001"
        let newPath = convDir.appendingPathComponent("\(newID).db").path
        var convDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(newPath, &convDB), SQLITE_OK)
        try exec(convDB, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER); CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);")
        sqlite3_close_v2(convDB)

        reader.poll(forceScan: false, now: base.addingTimeInterval(5))
        XCTAssertEqual(reader.fullDirectoryScanCount, 2,
                       "New file in conversations/ must trigger an immediate directory rescan")

        // Advancing 30s triggers the periodic safety rescan.
        reader.poll(forceScan: false, now: base.addingTimeInterval(36))
        XCTAssertEqual(reader.fullDirectoryScanCount, 3,
                       "Periodic 30s interval must trigger a directory rescan")
    }
}
