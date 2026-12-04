import Foundation
import SQLite3
import XCTest
@testable import TokSpeedApp
@testable import TokSpeedHookCore

final class SpeedBackfillTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func jsonLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func writeLines(_ lines: [String], to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func execSQL(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite error"
            throw NSError(domain: "SpeedBackfillTests", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func runSQL(at path: String, _ sql: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            throw NSError(domain: "SpeedBackfillTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "open failed"])
        }
        try execSQL(db, sql)
    }

    private func canonicalTuples(_ samples: [SpeedHistorySample]) -> [(SourceMode, String, SpeedHistorySample.Basis, Int64)] {
        samples
            .sorted { lhs, rhs in
                if lhs.sampleID != rhs.sampleID { return lhs.sampleID < rhs.sampleID }
                return lhs.completedAt < rhs.completedAt
            }
            .map { ($0.source, $0.sampleID, $0.basis, $0.output) }
    }

    private func assertEquivalentSamples(
        live: [SpeedHistorySample],
        backfilled: [SpeedHistorySample],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let lhs = canonicalTuples(live)
        let rhs = canonicalTuples(backfilled)
        XCTAssertEqual(lhs.count, rhs.count, "Sample counts must match between live and backfill", file: file, line: line)
        for (a, b) in zip(lhs, rhs) {
            XCTAssertEqual(a.0, b.0, "source mismatch", file: file, line: line)
            XCTAssertEqual(a.1, b.1, "sampleID mismatch", file: file, line: line)
            XCTAssertEqual(a.2, b.2, "basis mismatch for \(a.1)", file: file, line: line)
            XCTAssertEqual(a.3, b.3, "output mismatch for \(a.1)", file: file, line: line)
        }
        let liveByID = Dictionary(uniqueKeysWithValues: live.map { ($0.sampleID, $0) })
        for sample in backfilled {
            if let liveSample = liveByID[sample.sampleID] {
                XCTAssertEqual(sample.duration, liveSample.duration, accuracy: 1e-6, "duration mismatch for \(sample.sampleID)", file: file, line: line)
                XCTAssertEqual(sample.speed, liveSample.speed, accuracy: 1e-6, "speed mismatch for \(sample.sampleID)", file: file, line: line)
                if let liveTTFT = liveSample.firstToken, let backTTFT = sample.firstToken {
                    XCTAssertEqual(backTTFT, liveTTFT, accuracy: 1e-6, "ttft mismatch for \(sample.sampleID)", file: file, line: line)
                } else {
                    XCTAssertEqual(sample.firstToken == nil, liveSample.firstToken == nil, "ttft presence mismatch for \(sample.sampleID)", file: file, line: line)
                }
            }
        }
    }

    // Protobuf fixture helpers matching Antigravity schema.
    private func pbVarint(_ input: UInt64) -> Data {
        var value = input
        var bytes = Data()
        while value >= 128 {
            bytes.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }

    private func pbInt(_ field: UInt64, _ value: UInt64) -> Data {
        pbVarint(field << 3) + pbVarint(value)
    }

    private func pbMsg(_ field: UInt64, _ value: Data) -> Data {
        pbVarint(field << 3 | 2) + pbVarint(UInt64(value.count)) + value
    }

    private func pbHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func agStepMeta(start: UInt64? = nil, end: UInt64? = nil) -> String {
        var payload = Data()
        if let start { payload += pbMsg(1, pbInt(1, start)) }
        if let end { payload += pbMsg(7, pbInt(1, end)) }
        return "X'\(pbHex(payload))'"
    }

    private func agGeneration(output: UInt64, step: UInt64, ttftSecs: UInt64 = 1, streamNanos: UInt64? = 1_000_000_000, model: String = "gemini-pro") -> String {
        let stream = streamNanos.map {
            pbMsg(12, pbInt(1, $0 / 1_000_000_000) + pbInt(2, $0 % 1_000_000_000))
        } ?? Data()
        let chat = pbMsg(4, pbInt(3, output)) + pbMsg(11, pbInt(1, ttftSecs)) + stream + pbMsg(21, Data(model.utf8))
        return "X'\(pbHex(pbMsg(1, chat) + pbMsg(2, pbVarint(step))))'"
    }

    // MARK: - 1. Codex Backfill (unbounded >300, archived, .zst skip, sub-agent replay, oversized line, idle zero reads)

    func testCodexBackfillUnboundedReplayOversizedAndIdleZeroReads() throws {
        let root = try makeTempDir("TokSpeedCodexBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let codexHome = root.appendingPathComponent("codex").path
        let sessionsDir = "\(codexHome)/sessions/2026/02/01"
        let archivedDir = "\(codexHome)/archived_sessions"
        try FileManager.default.createDirectory(atPath: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: archivedDir, withIntermediateDirectories: true)

        // 1) Main session with 320 calls (exceeds live 300 cap) + duplicate cumulative snapshot.
        let mainUUID = "11111111-1111-4111-8111-111111111111"
        let mainPath = "\(sessionsDir)/rollout-2026-02-01T00-00-00-\(mainUUID).jsonl"
        let baseEpoch: TimeInterval = 1_770_000_000
        var mainLines: [String] = [
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: baseEpoch)),
                          "type": "session_meta", "payload": ["id": mainUUID]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: baseEpoch)),
                          "type": "turn_context", "payload": ["model": "gpt-5-codex"]])
        ]
        var runningCum = 0
        for i in 1...320 {
            let t0 = baseEpoch + Double(i * 4)
            let t1 = t0 + 2
            let t2 = t0 + 3
            let out = 50 + (i % 20)
            let inp = 100
            runningCum += inp + out
            mainLines.append(try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: t0)),
                                           "type": "event_msg", "payload": ["type": "task_started"]]))
            mainLines.append(try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: t1)),
                                           "type": "response_item", "payload": ["type": "message", "role": "assistant"]]))
            mainLines.append(try jsonLine([
                "timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: t2)),
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": ["input_tokens": inp, "output_tokens": out, "total_tokens": inp + out],
                        "total_token_usage": ["total_tokens": runningCum]
                    ]
                ]
            ]))
            if i == 10 {
                // Re-emitted duplicate cumulative snapshot after a spurious assistant response_item must be ignored.
                mainLines.append(try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: t2 + 0.2)),
                                               "type": "response_item", "payload": ["type": "message", "role": "assistant"]]))
                mainLines.append(try jsonLine([
                    "timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: t2 + 0.5)),
                    "type": "event_msg",
                    "payload": [
                        "type": "token_count",
                        "info": [
                            "last_token_usage": ["input_tokens": inp, "output_tokens": out, "total_tokens": inp + out],
                            "total_token_usage": ["total_tokens": runningCum]
                        ]
                    ]
                ]))
            }
        }
        try writeLines(mainLines, to: mainPath)

        // 2) Sub-agent rollout in archived_sessions with replayed parent prefix + own child call.
        let childUUID = "22222222-2222-4222-8222-222222222222"
        let childPath = "\(archivedDir)/rollout-2026-02-01T01-00-00-\(childUUID).jsonl"
        let childBase = baseEpoch + 5000
        let childLines: [String] = [
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: childBase)),
                          "type": "session_meta",
                          "payload": ["id": childUUID, "source": ["subagent": "review"]]]),
            // Replayed parent history earlier than childStartTimestamp.
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: baseEpoch)),
                          "type": "session_meta", "payload": ["id": mainUUID]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: baseEpoch + 10)),
                          "type": "event_msg", "payload": ["type": "task_started"]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: baseEpoch + 12)),
                          "type": "response_item", "payload": ["type": "message", "role": "assistant"]]),
            try jsonLine([
                "timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: baseEpoch + 13)),
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": ["input_tokens": 999, "output_tokens": 999, "total_tokens": 1998],
                        "total_token_usage": ["total_tokens": 1998]
                    ]
                ]
            ]),
            // Actual child turn.
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: childBase + 1)),
                          "type": "turn_context", "payload": ["model": "gpt-5-codex"]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: childBase + 2)),
                          "type": "event_msg", "payload": ["type": "task_started"]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: childBase + 4)),
                          "type": "response_item", "payload": ["type": "message", "role": "assistant"]]),
            try jsonLine([
                "timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: childBase + 5)),
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": ["input_tokens": 40, "output_tokens": 88, "total_tokens": 128],
                        "total_token_usage": ["total_tokens": 128]
                    ]
                ]
            ])
        ]
        try writeLines(childLines, to: childPath)

        // 3) Oversized >4 MiB single line followed by a valid call.
        let oversizedUUID = "33333333-3333-4333-8333-333333333333"
        let oversizedPath = "\(sessionsDir)/rollout-2026-02-01T02-00-00-\(oversizedUUID).jsonl"
        let oversizedBase = baseEpoch + 9000
        let hugeBlob = String(repeating: "x", count: 4_500_000)
        let oversizedLines: [String] = [
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: oversizedBase)),
                          "type": "session_meta", "payload": ["id": oversizedUUID]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: oversizedBase + 1)),
                          "type": "turn_context", "payload": ["model": "gpt-5-codex"]]),
            "{\"timestamp\":\"\(ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: oversizedBase + 2)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"huge\",\"blob\":\"\(hugeBlob)\"}}",
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: oversizedBase + 3)),
                          "type": "event_msg", "payload": ["type": "task_started"]]),
            try jsonLine(["timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: oversizedBase + 5)),
                          "type": "response_item", "payload": ["type": "message", "role": "assistant"]]),
            try jsonLine([
                "timestamp": ISO8601DateFormatter.codex.string(from: Date(timeIntervalSince1970: oversizedBase + 6)),
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": ["input_tokens": 20, "output_tokens": 77, "total_tokens": 97],
                        "total_token_usage": ["total_tokens": 97]
                    ]
                ]
            ])
        ]
        try writeLines(oversizedLines, to: oversizedPath)

        // 4) Compressed .jsonl.zst file must be skipped silently.
        let zstPath = "\(archivedDir)/rollout-2026-02-01T03-00-00-44444444-4444-4444-8444-444444444444.jsonl.zst"
        try Data([0x28, 0xb5, 0x2f, 0xfd]).write(to: URL(fileURLWithPath: zstPath))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let backfiller = CodexSpeedBackfiller(home: codexHome)
        let now = Date(timeIntervalSince1970: baseEpoch + 20_000)

        let report = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(report.speedBackfillPhase, .ok)
        XCTAssertEqual(report.speedSamplesWritten, 322)
        let stored = store.speedSamples(query: .init(sources: [.codex]))
        XCTAssertEqual(stored.count, 322, "All 320 main + 1 child + 1 post-oversized calls must backfill without 300 cap")
        XCTAssertFalse(stored.contains { $0.output == 999 }, "Replayed parent token_count must not enter speed_samples")
        XCTAssertTrue(stored.contains { $0.output == 88 }, "Sub-agent own call must enter speed_samples")
        XCTAssertTrue(stored.contains { $0.output == 77 }, "Call after >4 MiB line must enter speed_samples")

        // Idle second pass must perform zero file reads and write zero samples.
        let readsAfterFirst = backfiller.filesReadCount
        let idleReport = backfiller.backfill(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(idleReport.speedBackfillPhase, .ok)
        XCTAssertEqual(idleReport.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, readsAfterFirst, "Unchanged Codex rollouts must do zero file reads")
    }

    // MARK: - 2. Claude Code Backfill (unbounded >300, skip subagents/sidechain/error, first block only, oversized line, idle zero reads)

    func testClaudeBackfillUnboundedFiltersOversizedAndIdleZeroReads() throws {
        let root = try makeTempDir("TokSpeedClaudeBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let claudeHome = root.appendingPathComponent("claude").path
        let projectDir = "\(claudeHome)/projects/demo"
        let subagentsDir = "\(projectDir)/subagents"
        try FileManager.default.createDirectory(atPath: subagentsDir, withIntermediateDirectories: true)

        let baseEpoch: TimeInterval = 1_771_000_000
        let fmt = ISO8601DateFormatter.codex

        // Subagents file must be skipped.
        try writeLines([
            try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: baseEpoch)), "type": "api-request", "id": "sub-req"]),
            try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: baseEpoch + 2)), "type": "assistant", "requestRef": "sub-req",
                          "message": ["id": "sub-msg", "model": "claude-sonnet", "usage": ["input_tokens": 10, "output_tokens": 999]]])
        ], to: "\(subagentsDir)/sub.jsonl")

        // Main transcript with 320 valid calls + duplicate second block + sidechain + api error + assistant error + >4 MiB oversized line.
        var lines: [String] = []
        for i in 1...320 {
            let tStart = baseEpoch + Double(i * 5)
            let tFirst = tStart + 2
            let tSecond = tStart + 4
            lines.append(try jsonLine([
                "timestamp": fmt.string(from: Date(timeIntervalSince1970: tStart)),
                "type": "api-request",
                "id": "req-\(i)",
                "sessionId": "claude-sess-1"
            ]))
            lines.append(try jsonLine([
                "timestamp": fmt.string(from: Date(timeIntervalSince1970: tFirst)),
                "type": "assistant",
                "requestRef": "req-\(i)",
                "sessionId": "claude-sess-1",
                "message": [
                    "id": "msg-\(i)",
                    "model": "claude-opus-4",
                    "usage": ["input_tokens": 100, "output_tokens": 120 + (i % 10)]
                ]
            ]))
            if i == 1 {
                // Second block for msg-1 with different timing/output must be ignored (first block wins).
                lines.append(try jsonLine([
                    "timestamp": fmt.string(from: Date(timeIntervalSince1970: tSecond)),
                    "type": "assistant",
                    "requestRef": "req-\(i)",
                    "sessionId": "claude-sess-1",
                    "message": [
                        "id": "msg-\(i)",
                        "model": "claude-opus-4",
                        "usage": ["input_tokens": 100, "output_tokens": 9999]
                    ]
                ]))
            }
        }
        // Ignored sidechain / error / isApiErrorMessage rows.
        let extraBase = baseEpoch + 3000
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase)), "type": "api-request", "id": "req-side"]))
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 1)), "type": "assistant",
                                   "requestRef": "req-side", "isSidechain": true,
                                   "message": ["id": "msg-side", "model": "claude-opus-4", "usage": ["input_tokens": 10, "output_tokens": 50]]]))
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 2)), "type": "api-request", "id": "req-err"]))
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 3)), "type": "assistant",
                                   "requestRef": "req-err", "error": "rate_limit",
                                   "message": ["id": "msg-err", "model": "claude-opus-4", "usage": ["input_tokens": 10, "output_tokens": 50]]]))
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 4)), "type": "api-request", "id": "req-apierr"]))
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 5)), "type": "assistant",
                                   "requestRef": "req-apierr", "isApiErrorMessage": true,
                                   "message": ["id": "msg-apierr", "model": "claude-opus-4", "usage": ["input_tokens": 10, "output_tokens": 50]]]))

        // Oversized >4 MiB line placed between api-request and assistant response.
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 10)), "type": "api-request", "id": "req-after-huge"]))
        lines.append("{\"timestamp\":\"\(fmt.string(from: Date(timeIntervalSince1970: extraBase + 11)))\",\"type\":\"user\",\"blob\":\"\(String(repeating: "z", count: 4_500_000))\"}")
        lines.append(try jsonLine(["timestamp": fmt.string(from: Date(timeIntervalSince1970: extraBase + 13)), "type": "assistant",
                                   "requestRef": "req-after-huge",
                                   "message": ["id": "msg-after-huge", "model": "claude-opus-4", "usage": ["input_tokens": 30, "output_tokens": 90]]]))

        try writeLines(lines, to: "\(projectDir)/session-main.jsonl")

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let backfiller = ClaudeSpeedBackfiller(home: claudeHome)
        let now = Date(timeIntervalSince1970: extraBase + 100)

        let report = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(report.speedBackfillPhase, .ok)
        XCTAssertEqual(report.speedSamplesWritten, 321)

        let stored = store.speedSamples(query: .init(sources: [.claude]))
        XCTAssertEqual(stored.count, 321)
        XCTAssertTrue(stored.allSatisfy { $0.basis == .e2e && $0.sampleID.hasPrefix("claude:") })
        XCTAssertEqual(stored.first { $0.sampleID == "claude:msg-1" }?.output, 121, "First block must win for msg-1")
        XCTAssertEqual(stored.first { $0.sampleID == "claude:msg-after-huge" }?.duration ?? 0, 3.0, accuracy: 1e-6)
        XCTAssertNil(stored.first { $0.sampleID == "claude:sub-msg" })
        XCTAssertNil(stored.first { $0.sampleID == "claude:msg-side" })
        XCTAssertNil(stored.first { $0.sampleID == "claude:msg-err" })
        XCTAssertNil(stored.first { $0.sampleID == "claude:msg-apierr" })

        let readsAfterFirst = backfiller.filesReadCount
        let idleReport = backfiller.backfill(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(idleReport.speedBackfillPhase, .ok)
        XCTAssertEqual(idleReport.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, readsAfterFirst, "Unchanged Claude transcript must do zero file reads")
    }

    // MARK: - 3. OpenCode Backfill (V2 before V1 preserves .stream, multi-batch pagination, independent checkpoints, idle zero open)

    func testOpenCodeBackfillV2PriorityOverV1MultiBatchAndCheckpoints() throws {
        let root = try makeTempDir("TokSpeedOpenCodeBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbPath = root.appendingPathComponent("opencode.db").path
        try runSQL(at: dbPath, """
            CREATE TABLE session_v2 (id TEXT, directory TEXT, time_updated INTEGER);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
            CREATE TABLE session (id TEXT, directory TEXT, time_updated INTEGER);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, data TEXT);
            CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, data TEXT);
            """)

        let tBase: Int64 = 1_772_000_000_000
        // 5 V2 rows: 3 overlap with V1, including same-millisecond boundary rows to test tie-breaking.
        try runSQL(at: dbPath, """
            INSERT INTO session_message VALUES
                ('overlap-1', 's2', 'assistant', \(tBase), '{"model":{"id":"claude-v2"},"tokens":{"input":100,"output":200,"reasoning":0},"time":{"created":\(tBase),"firstToken":\(tBase + 500),"streamed":\(tBase + 2500),"completed":\(tBase + 3000)}}'),
                ('overlap-2', 's2', 'assistant', \(tBase + 100), '{"model":{"id":"claude-v2"},"tokens":{"input":100,"output":150,"reasoning":0},"time":{"created":\(tBase + 100),"firstToken":\(tBase + 600),"streamed":\(tBase + 2100),"completed":\(tBase + 3000)}}'),
                ('overlap-3', 's2', 'assistant', \(tBase + 200), '{"model":{"id":"claude-v2"},"tokens":{"input":100,"output":180,"reasoning":0},"time":{"created":\(tBase + 200),"firstToken":\(tBase + 700),"streamed":\(tBase + 2500),"completed":\(tBase + 3000)}}'),
                ('v2-e2e-fallback', 's2', 'assistant', \(tBase + 4000), '{"model":{"id":"claude-v2"},"tokens":{"input":50,"output":100,"reasoning":0},"time":{"created":\(tBase + 4000),"firstToken":\(tBase + 4100),"streamed":\(tBase + 4150),"completed":\(tBase + 6000)}}'),
                ('v2-only', 's2', 'assistant', \(tBase + 7000), '{"model":{"id":"claude-v2"},"tokens":{"input":50,"output":240,"reasoning":0},"time":{"created":\(tBase + 7000),"firstToken":\(tBase + 7500),"streamed":\(tBase + 9500),"completed":\(tBase + 10000)}}');
            INSERT INTO message VALUES
                ('overlap-1', 's1', '{"role":"assistant","modelID":"claude-v1","tokens":{"input":100,"output":200,"reasoning":0},"time":{"created":\(tBase),"completed":\(tBase + 3000)}}'),
                ('overlap-2', 's1', '{"role":"assistant","modelID":"claude-v1","tokens":{"input":100,"output":150,"reasoning":0},"time":{"created":\(tBase + 100),"completed":\(tBase + 3000)}}'),
                ('overlap-3', 's1', '{"role":"assistant","modelID":"claude-v1","tokens":{"input":100,"output":180,"reasoning":0},"time":{"created":\(tBase + 200),"completed":\(tBase + 3000)}}'),
                ('v1-only', 's1', '{"role":"assistant","modelID":"claude-v1","tokens":{"input":80,"output":120,"reasoning":0},"time":{"created":\(tBase + 20000),"completed":\(tBase + 24000)}}');
            INSERT INTO part VALUES
                ('p1', 'v1-only', '{"type":"text","time":{"start":\(tBase + 21000)}}');
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        // Small batchLimit = 2 forces multiple V2 batches before V1 is allowed to run.
        let backfiller = OpenCodeSpeedBackfiller(path: dbPath, batchLimit: 2)
        let now = Date(timeIntervalSince1970: Double(tBase) / 1000 + 60)

        let pass1 = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(pass1.speedBackfillPhase, .ok)
        XCTAssertEqual(pass1.speedSamplesWritten, 2)
        XCTAssertNil(store.checkpoint(source: "opencode:speed", location: "\(dbPath)#v1"),
                     "V1 must not run while V2 still has pending batches")

        let pass2 = backfiller.backfill(store: store, now: now.addingTimeInterval(1))
        XCTAssertEqual(pass2.speedBackfillPhase, .ok)
        XCTAssertEqual(pass2.speedSamplesWritten, 2)
        XCTAssertNil(store.checkpoint(source: "opencode:speed", location: "\(dbPath)#v1"),
                     "V1 must still wait until V2 reaches end")

        // Pass 3 drains the last V2 row (1 new) AND runs the first V1 batch (2 overlapping rows -> 0 newly inserted).
        let pass3 = backfiller.backfill(store: store, now: now.addingTimeInterval(2))
        XCTAssertEqual(pass3.speedBackfillPhase, .ok)
        XCTAssertEqual(pass3.speedSamplesWritten, 1, "Overlapping V1 rows already written by V2 must report 0 new inserts")
        // Pass 4 drains remaining V1 rows (1 overlap -> 0 new, 1 v1-only -> 1 new).
        let pass4 = backfiller.backfill(store: store, now: now.addingTimeInterval(3))
        XCTAssertEqual(pass4.speedBackfillPhase, .ok)
        XCTAssertEqual(pass4.speedSamplesWritten, 1, "Only the genuinely new v1-only row counts as written")
        // Pass 5 finishes V1 end check if previous batch was exact size 2.
        let pass5 = backfiller.backfill(store: store, now: now.addingTimeInterval(4))
        XCTAssertEqual(pass5.speedBackfillPhase, .ok)
        XCTAssertEqual(pass5.speedSamplesWritten, 0)

        let stored = Dictionary(uniqueKeysWithValues: store.speedSamples(query: .init(sources: [.opencode])).map { ($0.sampleID, $0) })
        XCTAssertEqual(stored.count, 6)
        for id in ["opencode:overlap-1", "opencode:overlap-2", "opencode:overlap-3", "opencode:v2-only"] {
            XCTAssertEqual(stored[id]?.basis, .stream, "V2 overlapping ID \(id) must retain .stream basis")
        }
        XCTAssertEqual(stored["opencode:v2-e2e-fallback"]?.basis, .e2e, "Sub-120ms stream must fall back to .e2e")
        XCTAssertEqual(stored["opencode:v1-only"]?.basis, .e2e)
        XCTAssertEqual(stored["opencode:v1-only"]?.firstToken ?? -1, 1.0, accuracy: 1e-6, "V1 must attach part TTFT")

        // Independent checkpoints must exist under opencode:speed with #v2 and #v1 locations.
        let cps = store.checkpoints(source: "opencode:speed")
        XCTAssertEqual(cps["\(dbPath)#v2"]?.complete, true)
        XCTAssertEqual(cps["\(dbPath)#v1"]?.complete, true)

        // Idle pass must not reopen SQLite.
        let readsAfterDone = backfiller.databaseReadCount
        let idle = backfiller.backfill(store: store, now: now.addingTimeInterval(10))
        XCTAssertEqual(idle.speedBackfillPhase, .ok)
        XCTAssertEqual(idle.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.databaseReadCount, readsAfterDone, "Unchanged OpenCode DB must skip reopening")
    }

    // MARK: - 4. Antigravity Backfill (WAL update rescan, unchanged skip, pending deferral, SQLITE_BUSY resilience)

    func testAntigravityBackfillWALUpdatesUnchangedSkipAndBusyResilience() throws {
        let root = try makeTempDir("TokSpeedAntigravityBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let convID = "55555555-5555-4555-8555-555555555555"
        let convPath = root.appendingPathComponent("conversations/\(convID).db").path
        try FileManager.default.createDirectory(atPath: (convPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)

        var writer: OpaquePointer?
        defer { sqlite3_close_v2(writer) }
        XCTAssertEqual(sqlite3_open(convPath, &writer), SQLITE_OK)
        try execSQL(writer, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            INSERT INTO steps VALUES
                (0, \(agStepMeta(start: 1_773_000_000, end: 1_773_000_005)), 15, 3),
                (1, \(agStepMeta(start: 1_773_000_010, end: nil)), 15, 3),
                (2, \(agStepMeta(start: 1_773_000_020, end: nil)), 15, 1);
            INSERT INTO gen_metadata VALUES
                (0, \(agGeneration(output: 200, step: 0, ttftSecs: 1, streamNanos: 2_000_000_000))),
                (1, \(agGeneration(output: 150, step: 1, ttftSecs: 1, streamNanos: 1_000_000_000))),
                (2, \(agGeneration(output: 300, step: 2, ttftSecs: 1, streamNanos: 3_000_000_000)));
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let backfiller = AntigravitySpeedBackfiller(roots: { [root.path] })
        let now = Date(timeIntervalSince1970: 1_773_000_100)

        // Pass 1: idx 0 is completed; idx 1 has no recordedCompletion (skip); idx 2 is pending (defer without advancing past 2).
        let report1 = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(report1.speedBackfillPhase, .ok)
        XCTAssertEqual(report1.speedSamplesWritten, 1)
        let samples1 = store.speedSamples(query: .init(sources: [.antigravity]))
        XCTAssertEqual(samples1.map(\.sampleID), ["antigravity:\(convID):0:0"])
        XCTAssertEqual(samples1.first?.basis, .stream)

        // Pass 2: unchanged DB+WAL must skip without opening SQLite.
        let readsAfterPass1 = backfiller.databaseReadCount
        let report2 = backfiller.backfill(store: store, now: now.addingTimeInterval(5))
        XCTAssertEqual(report2.speedBackfillPhase, .ok)
        XCTAssertEqual(report2.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.databaseReadCount, readsAfterPass1, "Unchanged Antigravity DB must not reopen")

        // Pass 3: WAL commit completes pending step 2 and adds step 3 -> incremental rescan picks up both 2 and 3.
        try execSQL(writer, """
            BEGIN;
            UPDATE steps SET metadata = \(agStepMeta(start: 1_773_000_020, end: 1_773_000_024)), status = 3 WHERE idx = 2;
            INSERT INTO steps VALUES (3, \(agStepMeta(start: 1_773_000_030, end: 1_773_000_033)), 15, 3);
            INSERT INTO gen_metadata VALUES (3, \(agGeneration(output: 50, step: 3, ttftSecs: 1, streamNanos: 50_000_000)));
            COMMIT;
            """)
        let report3 = backfiller.backfill(store: store, now: now.addingTimeInterval(10))
        XCTAssertEqual(report3.speedBackfillPhase, .ok)
        XCTAssertEqual(report3.speedSamplesWritten, 2)
        XCTAssertEqual(backfiller.databaseReadCount, readsAfterPass1 + 1)

        let samples3 = Dictionary(uniqueKeysWithValues: store.speedSamples(query: .init(sources: [.antigravity])).map { ($0.sampleID, $0) })
        XCTAssertEqual(samples3.count, 3)
        XCTAssertEqual(samples3["antigravity:\(convID):2:2"]?.basis, .stream)
        XCTAssertEqual(samples3["antigravity:\(convID):3:3"]?.basis, .e2e, "50ms stream must fall back to .e2e")

        // Pass 4: simulate transient SQLITE_BUSY by holding an EXCLUSIVE lock on another new conversation DB.
        let busyID = "66666666-6666-4666-8666-666666666666"
        let busyPath = root.appendingPathComponent("conversations/\(busyID).db").path
        var busyWriter: OpaquePointer?
        defer { sqlite3_close_v2(busyWriter) }
        XCTAssertEqual(sqlite3_open(busyPath, &busyWriter), SQLITE_OK)
        try execSQL(busyWriter, """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            INSERT INTO steps VALUES (0, \(agStepMeta(start: 1_773_000_040, end: 1_773_000_045)), 15, 3);
            INSERT INTO gen_metadata VALUES (0, \(agGeneration(output: 100, step: 0, ttftSecs: 1, streamNanos: 1_000_000_000)));
            BEGIN EXCLUSIVE;
            """)
        let busyReport = backfiller.backfill(store: store, now: now.addingTimeInterval(20))
        XCTAssertEqual(busyReport.speedBackfillPhase, .error)
        XCTAssertNil(store.checkpoint(source: "antigravity:speed", location: busyPath),
                     "Transient SQLITE_BUSY must not advance checkpoint or cache a stable stamp")

        // Releasing the exclusive lock allows recovery on the next run.
        try execSQL(busyWriter, "COMMIT;")
        let recoveredReport = backfiller.backfill(store: store, now: now.addingTimeInterval(25))
        XCTAssertEqual(recoveredReport.speedBackfillPhase, .ok)
        XCTAssertEqual(recoveredReport.speedSamplesWritten, 1)
        XCTAssertEqual(store.speedSamples(query: .init(sources: [.antigravity])).count, 4)
    }

    // MARK: - 5. Hermes Backfill (unbounded >2 MiB & >300 calls, rotated files, hook+log dedupe, idle skip)

    func testHermesBackfillUnboundedRotatedAndIdleSkip() throws {
        let root = try makeTempDir("TokSpeedHermesBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let hermesHome = root.appendingPathComponent("hermes").path
        let logsDir = "\(hermesHome)/logs"
        let hookURL = HermesReader.logURL(home: hermesHome)
        try FileManager.default.createDirectory(atPath: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hookURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"

        let base = Date(timeIntervalSince1970: 1_774_000_000)
        // agent.log.1 has an early record before >2.1 MiB of padding (outside live 2 MiB tail).
        let earlyTime = formatter.string(from: base)
        let earlyLog = "\(earlyTime) INFO [sess-hist] agent.conversation_loop: API call #1: model=hermes-pro provider=local in=20 out=120 total=140 latency=2.0s\n"
        let padding = String(repeating: "2026-01-01 00:00:00,000 DEBUG filler \(String(repeating: "p", count: 200))\n", count: 10_000)
        try (earlyLog + padding).write(toFile: "\(logsDir)/agent.log.1", atomically: true, encoding: .utf8)

        // agent.log has 320 calls (exceeds live 300 cap) + 1 call duplicated in calls.jsonl.
        var activeLogLines: [String] = []
        for i in 2...321 {
            let t = formatter.string(from: base.addingTimeInterval(Double(i * 3)))
            activeLogLines.append("\(t) INFO [sess-hist] agent.conversation_loop: API call #\(i): model=hermes-pro provider=local in=20 out=\(100 + i) total=\(120 + i) latency=2.0s")
        }
        try writeLines(activeLogLines, to: "\(logsDir)/agent.log")

        // Hook calls.jsonl duplicates call #321 with streaming estimate + adds a rotated hook-only call in calls.jsonl.1.
        let sessionHash = HermesReader.digest("sess-hist")
        let dupEnd = base.addingTimeInterval(Double(321 * 3)).timeIntervalSince1970
        let dupHook = try jsonLine([
            "v": 1,
            "session": sessionHash,
            "request": String(repeating: "a", count: 64),
            "model": "hermes-pro",
            "provider": "local",
            "started_at": dupEnd - 2.0,
            "ended_at": dupEnd,
            "first_chunk_at": dupEnd - 1.0,
            "input": 20,
            "output": 421
        ])
        let rotatedHook = try jsonLine([
            "v": 1,
            "session": sessionHash,
            "request": String(repeating: "b", count: 64),
            "model": "hermes-pro",
            "provider": "local",
            "started_at": base.timeIntervalSince1970 - 10.0,
            "ended_at": base.timeIntervalSince1970 - 8.0,
            "input": 10,
            "output": 80
        ])
        try writeLines([rotatedHook], to: hookURL.appendingPathExtension("1").path)
        try writeLines([dupHook], to: hookURL.path)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let backfiller = HermesSpeedBackfiller(home: hermesHome)
        let now = base.addingTimeInterval(2000)

        let report = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(report.speedBackfillPhase, .ok)
        // 1 early log + 319 unique active logs + 1 deduped hook (replaces call #321) + 1 rotated hook = 322
        XCTAssertEqual(report.speedSamplesWritten, 322)
        let stored = store.speedSamples(query: .init(sources: [.hermes]))
        XCTAssertEqual(stored.count, 322)
        XCTAssertEqual(stored.first { $0.sampleID == "hermes:\(sessionHash)\(String(repeating: "a", count: 64))" }?.basis, .streamEstimate)
        XCTAssertEqual(stored.first { $0.sampleID == "hermes:\(sessionHash)\(String(repeating: "b", count: 64))" }?.basis, .hook)
        XCTAssertTrue(stored.contains { $0.output == 120 && $0.basis == .log }, "Early pre-2MiB historical log call must be backfilled")

        let readsAfterFirst = backfiller.filesReadCount
        let idle = backfiller.backfill(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(idle.speedBackfillPhase, .ok)
        XCTAssertEqual(idle.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, readsAfterFirst, "Unchanged Hermes files must skip reading")
    }

    // MARK: - 6. Cursor Backfill (old >60 min pairs, >200 calls, rotated .1 + active pairing, overwrite old pending, idle skip)

    func testCursorBackfillHistoricalOldPairsRotatedAndUnbounded() throws {
        let root = try makeTempDir("TokSpeedCursorBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let logPath = root.appendingPathComponent("events.jsonl").path
        let rotatedPath = logPath + ".1"
        // Set events 3 hours before `now` (>60 min live pendingLifetime).
        let now = Date(timeIntervalSince1970: 1_775_000_000)
        let oldBaseNs = Int64((now.timeIntervalSince1970 - 3 * 3600) * 1_000_000_000)

        var rotatedLines: [String] = []
        // 1) 120 historical pairs in rotated backup (.1).
        for i in 1...120 {
            let startNs = oldBaseNs + Int64(i * 10) * 1_000_000_000
            let stopNs = startNs + 2_000_000_000
            rotatedLines.append(try jsonLine(CursorHook.record(
                event: "beforeSubmitPrompt",
                payload: ["conversation_id": "conv-hist", "generation_id": "g-\(i)", "model": "cursor-fast"],
                wallNs: startNs, monotonicNs: Int64(i * 2)
            )))
            rotatedLines.append(try jsonLine(CursorHook.record(
                event: "stop",
                payload: ["conversation_id": "conv-hist", "generation_id": "g-\(i)", "status": "completed", "output_tokens": 50 + i],
                wallNs: stopNs, monotonicNs: Int64(i * 2 + 1)
            )))
        }
        // 2) Cross-rotation turn: beforeSubmitPrompt in .1, stop in active events.jsonl.
        let crossStartNs = oldBaseNs + 2000 * 1_000_000_000
        rotatedLines.append(try jsonLine(CursorHook.record(
            event: "beforeSubmitPrompt",
            payload: ["conversation_id": "conv-cross", "generation_id": "g-cross", "model": "cursor-fast"],
            wallNs: crossStartNs, monotonicNs: 9000
        )))
        try writeLines(rotatedLines, to: rotatedPath)

        var activeLines: [String] = [
            try jsonLine(CursorHook.record(
                event: "stop",
                payload: ["conversation_id": "conv-cross", "generation_id": "g-cross", "status": "completed", "output_tokens": 222],
                wallNs: crossStartNs + 4_000_000_000, monotonicNs: 9001
            ))
        ]
        // 3) 130 more pairs in active log (total > 200 live cap) + one without generation_id + superseded pending.
        for i in 121...250 {
            let startNs = oldBaseNs + Int64((2100 + i * 10)) * 1_000_000_000
            let stopNs = startNs + 2_000_000_000
            activeLines.append(try jsonLine(CursorHook.record(
                event: "beforeSubmitPrompt",
                payload: ["conversation_id": "conv-hist", "generation_id": "g-\(i)", "model": "cursor-fast"],
                wallNs: startNs, monotonicNs: Int64(10_000 + i * 2)
            )))
            activeLines.append(try jsonLine(CursorHook.record(
                event: "stop",
                payload: ["conversation_id": "conv-hist", "generation_id": "g-\(i)", "status": "completed", "output_tokens": 50 + i],
                wallNs: stopNs, monotonicNs: Int64(10_000 + i * 2 + 1)
            )))
        }
        // Abandoned pending superseded by a newer beforeSubmitPrompt in the same conversation, without generation_id.
        let noGenAbandonedNs = oldBaseNs + 6000 * 1_000_000_000
        let noGenRealStartNs = oldBaseNs + 6050 * 1_000_000_000
        let noGenStopNs = oldBaseNs + 6055 * 1_000_000_000
        activeLines.append(try jsonLine(CursorHook.record(
            event: "beforeSubmitPrompt",
            payload: ["conversation_id": "conv-nogen", "model": "cursor-fast"],
            wallNs: noGenAbandonedNs, monotonicNs: 20_000
        )))
        activeLines.append(try jsonLine(CursorHook.record(
            event: "beforeSubmitPrompt",
            payload: ["conversation_id": "conv-nogen", "model": "cursor-fast"],
            wallNs: noGenRealStartNs, monotonicNs: 20_001
        )))
        activeLines.append(try jsonLine(CursorHook.record(
            event: "stop",
            payload: ["conversation_id": "conv-nogen", "status": "completed", "output_tokens": 100],
            wallNs: noGenStopNs, monotonicNs: 20_002
        )))
        try writeLines(activeLines, to: logPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let backfiller = CursorSpeedBackfiller(logPath: logPath)
        let report = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(report.speedBackfillPhase, .ok)
        XCTAssertEqual(report.speedSamplesWritten, 252)

        let stored = Dictionary(uniqueKeysWithValues: store.speedSamples(query: .init(sources: [.cursor])).map { ($0.sampleID, $0) })
        XCTAssertEqual(stored.count, 252)
        XCTAssertTrue(stored.values.allSatisfy { $0.basis == .turn })
        XCTAssertEqual(stored["cursor:conv-cross|g-cross"]?.output, 222)
        XCTAssertEqual(stored["cursor:conv-cross|g-cross"]?.duration ?? 0, 4.0, accuracy: 1e-6)
        let noGenID = "cursor:conv-nogen|stop|\(noGenStopNs)"
        XCTAssertEqual(stored[noGenID]?.duration ?? 0, 5.0, accuracy: 1e-6, "Newer submit must supersede stale pending in same conversation")

        let readsAfterFirst = backfiller.filesReadCount
        let idle = backfiller.backfill(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(idle.speedBackfillPhase, .ok)
        XCTAssertEqual(idle.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, readsAfterFirst, "Unchanged Cursor logs must skip reading")
    }

    // MARK: - 7. 100% Live vs Backfill Sample ID Equivalence & Zero Duplication Across All 6 Platforms

    func testLiveVsBackfillEquivalenceZeroDuplicationAndNamespaceIsolationAcrossAllSixSources() throws {
        let root = try makeTempDir("TokSpeedLiveVsBackfill")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let fmt = ISO8601DateFormatter.codex

        // --- Fixture 1: Codex ---
        let codexHome = root.appendingPathComponent("codex").path
        let codexUUID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let codexFile = "\(codexHome)/sessions/2026/05/01/rollout-2026-05-01T00-00-00-\(codexUUID).jsonl"
        try writeLines([
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-30)), "type": "session_meta", "payload": ["id": codexUUID]]),
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-29)), "type": "turn_context", "payload": ["model": "gpt-5-codex"]]),
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-28)), "type": "event_msg", "payload": ["type": "task_started"]]),
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-25)), "type": "response_item", "payload": ["type": "message", "role": "assistant"]]),
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-24)), "type": "event_msg", "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 100, "output_tokens": 150, "total_tokens": 250],
                    "total_token_usage": ["total_tokens": 250]
                ]
            ]])
        ], to: codexFile)

        // --- Fixture 2: Claude ---
        let claudeHome = root.appendingPathComponent("claude").path
        let claudeFile = "\(claudeHome)/projects/app/s1.jsonl"
        try writeLines([
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-20)), "type": "api-request", "id": "c-req-1", "sessionId": "c-s1"]),
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-17)), "type": "assistant", "requestRef": "c-req-1", "sessionId": "c-s1",
                          "message": ["id": "c-msg-1", "model": "claude-opus-4", "stop_reason": "end_turn",
                                      "usage": ["input_tokens": 80, "output_tokens": 180]]])
        ], to: claudeFile)

        // --- Fixture 3: OpenCode ---
        let ocDB = root.appendingPathComponent("opencode.db").path
        let ocNowMs = Int64(now.timeIntervalSince1970 * 1000)
        try runSQL(at: ocDB, """
            CREATE TABLE session_v2 (id TEXT, directory TEXT, time_updated INTEGER);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session_v2 VALUES ('oc-s1', '/work', \(ocNowMs));
            INSERT INTO session_message VALUES
                ('oc-m1', 'oc-s1', 'assistant', \(ocNowMs - 10_000),
                 '{"model":{"id":"sonnet"},"tokens":{"input":90,"output":240,"reasoning":0},"time":{"created":\(ocNowMs - 10_000),"firstToken":\(ocNowMs - 9000),"streamed":\(ocNowMs - 7000),"completed":\(ocNowMs - 6500)}}'),
                ('oc-m2', 'oc-s1', 'assistant', \(ocNowMs - 5000),
                 '{"model":{"id":"sonnet"},"tokens":{"input":40,"output":100,"reasoning":0},"time":{"created":\(ocNowMs - 5000),"completed":\(ocNowMs - 3000)}}');
            """)

        // --- Fixture 4: Antigravity ---
        let agRoot = root.appendingPathComponent("antigravity").path
        let agID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        try runSQL(at: "\(agRoot)/conversation_summaries.db", """
            CREATE TABLE conversation_summaries (conversation_id TEXT, status TEXT, last_modified_time INTEGER);
            INSERT INTO conversation_summaries VALUES ('\(agID)', 'CASCADE_RUN_STATUS_IDLE', \(Int64(now.timeIntervalSince1970)));
            """)
        try runSQL(at: "\(agRoot)/conversations/\(agID).db", """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            INSERT INTO steps VALUES
                (0, \(agStepMeta(start: UInt64(now.timeIntervalSince1970 - 40), end: UInt64(now.timeIntervalSince1970 - 35))), 15, 3),
                (1, \(agStepMeta(start: UInt64(now.timeIntervalSince1970 - 30), end: UInt64(now.timeIntervalSince1970 - 25))), 15, 3);
            INSERT INTO gen_metadata VALUES
                (0, \(agGeneration(output: 180, step: 0, ttftSecs: 1, streamNanos: 1_500_000_000, model: "gemini-2.5-pro"))),
                (1, \(agGeneration(output: 60, step: 1, ttftSecs: 1, streamNanos: 50_000_000, model: "gemini-2.5-pro")));
            """)

        // --- Fixture 5: Hermes ---
        let hermesHome = root.appendingPathComponent("hermes").path
        let hermesHookURL = HermesReader.logURL(home: hermesHome)
        let hermesLogPath = "\(hermesHome)/logs/agent.log"
        let hSess = HermesReader.digest("h-session-1")
        let hReq = String(repeating: "c", count: 64)
        let hEnd = now.addingTimeInterval(-15).timeIntervalSince1970
        try writeLines([
            try jsonLine([
                "v": 1, "session": hSess, "request": hReq, "model": "hermes-4", "provider": "local",
                "started_at": hEnd - 3.0, "ended_at": hEnd, "first_chunk_at": hEnd - 2.0, "input": 30, "output": 200
            ])
        ], to: hermesHookURL.path)
        let localFmt = DateFormatter()
        localFmt.locale = Locale(identifier: "en_US_POSIX")
        localFmt.calendar = Calendar(identifier: .gregorian)
        localFmt.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        let logOnlyStamp = localFmt.string(from: now.addingTimeInterval(-5))
        try writeLines([
            "\(logOnlyStamp) INFO [h-session-1] agent.conversation_loop: API call #2: model=hermes-4 provider=local in=15 out=90 total=105 latency=1.5s"
        ], to: hermesLogPath)

        // --- Fixture 6: Cursor ---
        let cursorLog = root.appendingPathComponent("cursor/events.jsonl").path
        let cStartNs = Int64((now.timeIntervalSince1970 - 12) * 1_000_000_000)
        let cStopNs = Int64((now.timeIntervalSince1970 - 8) * 1_000_000_000)
        try writeLines([
            try jsonLine(CursorHook.record(event: "beforeSubmitPrompt",
                payload: ["conversation_id": "cur-1", "generation_id": "gen-1", "model": "claude-cursor"],
                wallNs: cStartNs, monotonicNs: 1)),
            try jsonLine(CursorHook.record(event: "stop",
                payload: ["conversation_id": "cur-1", "generation_id": "gen-1", "status": "completed", "output_tokens": 160],
                wallNs: cStopNs, monotonicNs: 2))
        ], to: cursorLog)

        // Poll all 6 live readers.
        let liveReaders: [any SpeedSourceReader] = [
            CodexMultiReader(home: codexHome),
            ClaudeReader(home: claudeHome),
            OpenCodeReader(dbPath: ocDB),
            AntigravityReader(root: agRoot),
            HermesReader(home: hermesHome),
            CursorReader(logPath: cursorLog)
        ]
        var liveBySource: [SourceMode: [SpeedHistorySample]] = [:]
        for reader in liveReaders {
            reader.poll(forceScan: true, now: now)
            let samples = reader.completedSpeedSamples(now: now)
            XCTAssertFalse(samples.isEmpty, "Live reader for \(reader.source.rawValue) must produce fixture samples")
            liveBySource[reader.source] = samples
        }

        // Order A: backfill first, then write live samples -> total rows must stay identical.
        let storeA = HistoryStore(path: root.appendingPathComponent("storeA.sqlite").path)
        let usageCollectors: [UsageSourceCollector] = [
            CodexUsageCollector(home: codexHome),
            ClaudeUsageCollector(home: claudeHome),
            OpenCodeUsageCollector(path: ocDB),
            AntigravityUsageCollector(roots: { [agRoot] }),
            HermesUsageCollector(home: hermesHome),
            CursorUsageCollector(path: cursorLog)
        ]
        let backfillersA: [any SpeedBackfillSource] = [
            CodexSpeedBackfiller(home: codexHome),
            ClaudeSpeedBackfiller(home: claudeHome),
            OpenCodeSpeedBackfiller(path: ocDB),
            AntigravitySpeedBackfiller(roots: { [agRoot] }),
            HermesSpeedBackfiller(home: hermesHome),
            CursorSpeedBackfiller(logPath: cursorLog)
        ]
        let orchestratorA = UsageCollector(store: storeA, interval: 60, collectors: usageCollectors, speedBackfillers: backfillersA)
        orchestratorA.collect(now: now)

        let snapA = orchestratorA.statusSnapshot()
        XCTAssertFalse(snapA.isRunning)
        XCTAssertNotNil(snapA.lastRunAt)
        XCTAssertNotNil(snapA.lastCompletedAt)

        for source in [SourceMode.codex, .claude, .opencode, .antigravity, .hermes, .cursor] {
            let live = liveBySource[source] ?? []
            let backfilled = storeA.speedSamples(query: .init(sources: [source]))
            assertEquivalentSamples(live: live, backfilled: backfilled)

            let status = snapA.sources[source]
            XCTAssertEqual(status?.speedBackfillPhase, .ok, "statusSnapshot speedBackfillPhase for \(source.rawValue)")
            XCTAssertEqual(status?.speedSamplesWrittenLastRun, backfilled.count, "statusSnapshot written count for \(source.rawValue)")
            XCTAssertNotNil(status?.speedBackfillLastScanAt)
            XCTAssertNil(status?.speedBackfillLastError)

            // Writing live samples on top of backfilled store must insert 0 duplicates.
            let insertedOnTop = storeA.saveSpeedSamples(live)
            XCTAssertEqual(insertedOnTop, 0, "Live samples after backfill must not duplicate for \(source.rawValue)")
            XCTAssertEqual(storeA.speedSamples(query: .init(sources: [source])).count, backfilled.count)

            // Checkpoint namespace isolation: "<tool>:speed" must exist independently from "<tool>".
            let speedCPs = storeA.checkpoints(source: "\(source.rawValue):speed")
            let usageCPs = storeA.checkpoints(source: source.rawValue)
            XCTAssertFalse(speedCPs.isEmpty, "Expected speed checkpoints under \(source.rawValue):speed")
            XCTAssertFalse(usageCPs.isEmpty, "Expected usage checkpoints under \(source.rawValue)")
            XCTAssertTrue(speedCPs.values.allSatisfy { $0.source == "\(source.rawValue):speed" })
            XCTAssertTrue(usageCPs.values.allSatisfy { $0.source == source.rawValue })
        }

        // Second idle pass through UsageCollector reports 0 written and .ok for all 6 sources.
        orchestratorA.collect(now: now.addingTimeInterval(60))
        let idleSnap = orchestratorA.statusSnapshot()
        for source in [SourceMode.codex, .claude, .opencode, .antigravity, .hermes, .cursor] {
            XCTAssertEqual(idleSnap.sources[source]?.speedBackfillPhase, .ok)
            XCTAssertEqual(idleSnap.sources[source]?.speedSamplesWrittenLastRun, 0)
        }

        // Order B: live samples written first, then backfill runs -> total rows must stay identical.
        let storeB = HistoryStore(path: root.appendingPathComponent("storeB.sqlite").path)
        for source in [SourceMode.codex, .claude, .opencode, .antigravity, .hermes, .cursor] {
            let live = liveBySource[source] ?? []
            XCTAssertEqual(storeB.saveSpeedSamples(live), live.count)
        }
        let backfillersB: [any SpeedBackfillSource] = [
            CodexSpeedBackfiller(home: codexHome),
            ClaudeSpeedBackfiller(home: claudeHome),
            OpenCodeSpeedBackfiller(path: ocDB),
            AntigravitySpeedBackfiller(roots: { [agRoot] }),
            HermesSpeedBackfiller(home: hermesHome),
            CursorSpeedBackfiller(logPath: cursorLog)
        ]
        let orchestratorB = UsageCollector(store: storeB, interval: 60, collectors: [], speedBackfillers: backfillersB)
        orchestratorB.collect(now: now)
        let snapB = orchestratorB.statusSnapshot()
        for source in [SourceMode.codex, .claude, .opencode, .antigravity, .hermes, .cursor] {
            let live = liveBySource[source] ?? []
            let totalAfterBackfill = storeB.speedSamples(query: .init(sources: [source]))
            XCTAssertEqual(totalAfterBackfill.count, live.count,
                           "Backfill after live write must not duplicate rows for \(source.rawValue)")
            XCTAssertEqual(snapB.sources[source]?.speedBackfillPhase, .ok)
            XCTAssertEqual(snapB.sources[source]?.speedSamplesWrittenLastRun, 0,
                           "Backfill after live write must report 0 newly inserted samples for \(source.rawValue)")
        }

        // Re-running backfill after deleting checkpoints against already-ingested samples must also report 0 inserted.
        var resetDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(storeB.path, &resetDB), SQLITE_OK)
        defer { sqlite3_close_v2(resetDB) }
        try execSQL(resetDB, "DELETE FROM ingest_checkpoints;")
        let orchestratorBRescan = UsageCollector(store: storeB, interval: 60, collectors: [], speedBackfillers: backfillersB)
        orchestratorBRescan.collect(now: now.addingTimeInterval(120))
        let snapBRescan = orchestratorBRescan.statusSnapshot()
        for source in [SourceMode.codex, .claude, .opencode, .antigravity, .hermes, .cursor] {
            XCTAssertEqual(snapBRescan.sources[source]?.speedBackfillPhase, .ok)
            XCTAssertEqual(snapBRescan.sources[source]?.speedSamplesWrittenLastRun, 0,
                           "Rescanning already-ingested samples must report 0 newly inserted rows for \(source.rawValue)")
        }
    }

    // MARK: - 8. UsageCollector default wiring & isolated `collectors: []` guard

    func testUsageCollectorDefaultMountingAndIsolationGuard() throws {
        let root = try makeTempDir("TokSpeedCollectorDefaultWiring")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // Default production init mounts all 6 tools.
        let prod = UsageCollector(store: store)
        let prodSnapshot = prod.statusSnapshot()
        XCTAssertEqual(Set(prodSnapshot.sources.keys), Set(SourceMode.allTools))
        for source in SourceMode.allTools {
            XCTAssertEqual(prodSnapshot.sources[source]?.speedBackfillPhase, .idle)
        }

        // Isolated test init (`collectors: []`) must not implicitly scan real host files.
        let isolated = UsageCollector(store: store, interval: 60, collectors: [])
        isolated.collect(now: Date())
        XCTAssertTrue(isolated.statusSnapshot().sources.isEmpty)
        XCTAssertTrue(store.speedSamples().isEmpty)
        XCTAssertTrue(store.checkpointSummaries().isEmpty)
    }

    // MARK: - 9. Cross-4MiB Chunk State Persistence (Codex & Claude) + Multi-Root Antigravity & OpenCode Recreate

    func testCodexAndClaudeCross4MiBChunkStatePersistence() throws {
        let root = try makeTempDir("TokSpeedCrossChunk")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_781_000_000)
        let fmt = ISO8601DateFormatter.codex
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // Codex: task_started + response_item sit at the end of chunk 1; token_count lands in chunk 2.
        let codexHome = root.appendingPathComponent("codex").path
        let codexUUID = "77777777-7777-4777-8777-777777777777"
        let codexPath = "\(codexHome)/sessions/rollout-2026-06-01T00-00-00-\(codexUUID).jsonl"
        let fillerLine = "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-100)))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"pad\",\"data\":\"\(String(repeating: "a", count: 950))\"}}"
        var codexLines: [String] = [
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-120)), "type": "session_meta", "payload": ["id": codexUUID]]),
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-119)), "type": "turn_context", "payload": ["model": "gpt-5-codex"]])
        ]
        codexLines.append(contentsOf: Array(repeating: fillerLine, count: 4000)) // ~4.1 MiB before turn
        let tStart = now.addingTimeInterval(-20)
        let tGen = now.addingTimeInterval(-17)
        let tTok = now.addingTimeInterval(-16)
        codexLines.append(try jsonLine(["timestamp": fmt.string(from: tStart), "type": "event_msg", "payload": ["type": "task_started"]]))
        codexLines.append(try jsonLine(["timestamp": fmt.string(from: tGen), "type": "response_item", "payload": ["type": "message", "role": "assistant"]]))
        // Force enough bytes before token_count so task_started/response_item and token_count split across a 4 MiB pass boundary.
        codexLines.append(contentsOf: Array(repeating: fillerLine, count: 400))
        codexLines.append(try jsonLine([
            "timestamp": fmt.string(from: tTok),
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 50, "output_tokens": 120, "total_tokens": 170],
                    "total_token_usage": ["total_tokens": 170]
                ]
            ]
        ]))
        try writeLines(codexLines, to: codexPath)

        let codexBackfiller = CodexSpeedBackfiller(home: codexHome, maxBytesPerPass: 4 * 1024 * 1024)
        _ = codexBackfiller.backfill(store: store, now: now)
        _ = codexBackfiller.backfill(store: store, now: now.addingTimeInterval(1))
        let codexSamples = store.speedSamples(query: .init(sources: [.codex]))
        XCTAssertEqual(codexSamples.count, 1)
        XCTAssertEqual(codexSamples.first?.output, 120)
        XCTAssertEqual(codexSamples.first?.duration ?? 0, 3.0, accuracy: 1e-6)
        XCTAssertEqual(codexSamples.first?.model, "gpt-5-codex")

        // Claude: api-request sits in chunk 1; matching assistant block sits in chunk 2.
        let claudeHome = root.appendingPathComponent("claude").path
        let claudePath = "\(claudeHome)/projects/chunk/s.jsonl"
        let claudePad = "{\"timestamp\":\"\(fmt.string(from: now.addingTimeInterval(-90)))\",\"type\":\"progress\",\"data\":\"\(String(repeating: "b", count: 950))\"}"
        var claudeLines: [String] = [
            try jsonLine(["timestamp": fmt.string(from: now.addingTimeInterval(-50)), "type": "api-request", "id": "cross-req", "sessionId": "cs"])
        ]
        claudeLines.append(contentsOf: Array(repeating: claudePad, count: 4400)) // >4.4 MiB
        claudeLines.append(try jsonLine([
            "timestamp": fmt.string(from: now.addingTimeInterval(-46)),
            "type": "assistant",
            "requestRef": "cross-req",
            "sessionId": "cs",
            "message": ["id": "cross-msg", "model": "claude-sonnet-4", "usage": ["input_tokens": 60, "output_tokens": 200]]
        ]))
        try writeLines(claudeLines, to: claudePath)

        let claudeBackfiller = ClaudeSpeedBackfiller(home: claudeHome, maxBytesPerPass: 4 * 1024 * 1024)
        _ = claudeBackfiller.backfill(store: store, now: now)
        _ = claudeBackfiller.backfill(store: store, now: now.addingTimeInterval(1))
        let claudeSamples = store.speedSamples(query: .init(sources: [.claude]))
        XCTAssertEqual(claudeSamples.count, 1)
        XCTAssertEqual(claudeSamples.first?.sampleID, "claude:cross-msg")
        XCTAssertEqual(claudeSamples.first?.duration ?? 0, 4.0, accuracy: 1e-6)
    }

    func testAntigravityMultiRootAndOpenCodeRecreatedDatabase() throws {
        let root = try makeTempDir("TokSpeedMultiRootAndRecreate")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_782_000_000)
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // Antigravity across two distinct roots (desktop + T3 ACP).
        let rootA = root.appendingPathComponent("gemini/antigravity").path
        let rootB = root.appendingPathComponent("t3/antigravity-acp").path
        let idA = "88888888-8888-4888-8888-888888888888"
        let idB = "99999999-9999-4999-8999-999999999999"
        try runSQL(at: "\(rootA)/conversations/\(idA).db", """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            INSERT INTO steps VALUES (0, \(agStepMeta(start: 1_781_999_000, end: 1_781_999_003)), 15, 3);
            INSERT INTO gen_metadata VALUES (0, \(agGeneration(output: 120, step: 0, ttftSecs: 1, streamNanos: 1_000_000_000)));
            """)
        try runSQL(at: "\(rootB)/conversations/\(idB).db", """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER, status INTEGER);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            INSERT INTO steps VALUES (0, \(agStepMeta(start: 1_781_999_100, end: 1_781_999_104)), 15, 3);
            INSERT INTO gen_metadata VALUES (0, \(agGeneration(output: 240, step: 0, ttftSecs: 1, streamNanos: 2_000_000_000)));
            """)
        let agBackfiller = AntigravitySpeedBackfiller(roots: { [rootA, rootB] })
        let agReport = agBackfiller.backfill(store: store, now: now)
        XCTAssertEqual(agReport.speedBackfillPhase, .ok)
        XCTAssertEqual(agReport.speedSamplesWritten, 2)
        XCTAssertEqual(Set(store.speedSamples(query: .init(sources: [.antigravity])).map(\.sampleID)),
                       Set(["antigravity:\(idA):0:0", "antigravity:\(idB):0:0"]))

        // OpenCode DB deleted and recreated with an earlier completed timestamp -> new inode resets cursor.
        let ocPath = root.appendingPathComponent("opencode.db").path
        let tHigh: Int64 = 1_782_000_000_000
        try runSQL(at: ocPath, """
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session_message VALUES ('m-old', 's1', 'assistant', \(tHigh - 5000),
                '{"model":{"id":"m"},"tokens":{"input":10,"output":100,"reasoning":0},"time":{"created":\(tHigh - 5000),"firstToken":\(tHigh - 4000),"streamed":\(tHigh - 2000),"completed":\(tHigh)}}');
            """)
        let ocBackfiller = OpenCodeSpeedBackfiller(path: ocPath)
        XCTAssertEqual(ocBackfiller.backfill(store: store, now: now).speedSamplesWritten, 1)

        try FileManager.default.removeItem(atPath: ocPath)
        let tEarlier: Int64 = tHigh - 50_000
        try runSQL(at: ocPath, """
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session_message VALUES ('m-recreated', 's2', 'assistant', \(tEarlier - 4000),
                '{"model":{"id":"m"},"tokens":{"input":10,"output":150,"reasoning":0},"time":{"created":\(tEarlier - 4000),"firstToken":\(tEarlier - 3000),"streamed":\(tEarlier - 1000),"completed":\(tEarlier)}}');
            """)
        let recreatedReport = ocBackfiller.backfill(store: store, now: now.addingTimeInterval(5))
        XCTAssertEqual(recreatedReport.speedBackfillPhase, .ok)
        XCTAssertEqual(recreatedReport.speedSamplesWritten, 1)
        XCTAssertEqual(Set(store.speedSamples(query: .init(sources: [.opencode])).map(\.sampleID)),
                       Set(["opencode:m-old", "opencode:m-recreated"]))
    }
}
