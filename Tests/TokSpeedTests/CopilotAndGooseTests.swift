import AppKit
import Foundation
import SQLite3
@testable import TokSpeedApp
import XCTest

final class CopilotAndGooseTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJSONLines(_ rows: [Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var lines: [String] = []
        lines.reserveCapacity(rows.count)
        for row in rows {
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            lines.append(String(decoding: data, as: UTF8.self))
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func writeText(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let text = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            sqlite3_free(errMsg)
            throw NSError(domain: "CopilotAndGooseTests", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: text])
        }
    }

    private func openReadWriteSQLite(at url: URL) throws -> OpaquePointer {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw NSError(domain: "CopilotAndGooseTests", code: Int(rc))
        }
        return db
    }

    // MARK: - 1. Copilot CLI Home, workspace.yaml Priority & session.shutdown Multi-Model Parsing

    func testCopilotShutdownMultiModelAndWorkspacePriority() throws {
        let root = try makeTempDir("TokSpeedCopilotShutdown")
        defer { try? FileManager.default.removeItem(at: root) }

        // Verify CopilotHome path resolution and COPILOT_HOME override.
        XCTAssertEqual(
            CopilotHome.path(environment: [:], home: root.path),
            root.appendingPathComponent(".copilot").path
        )
        XCTAssertEqual(
            CopilotHome.path(environment: ["COPILOT_HOME": root.appendingPathComponent("custom-cp").path], home: root.path),
            root.appendingPathComponent("custom-cp").path
        )
        XCTAssertEqual(
            CopilotHome.sessionStateDir(environment: [:], home: root.path),
            root.appendingPathComponent(".copilot/session-state").path
        )

        // Verify workspace.yaml extraction priority: git_root -> cwd -> repository.
        XCTAssertEqual(
            CopilotParser.parseWorkspaceProject(yamlText: """
            id: s-1
            cwd: /Users/dev/work/app/subdir
            git_root: "/Users/dev/work/app/" # comment
            repository: owner/app
            """),
            "/Users/dev/work/app"
        )
        XCTAssertEqual(
            CopilotParser.parseWorkspaceProject(yamlText: """
            git_root: null
            cwd: '/Users/dev/work/fallback-cwd'
            repository: owner/fallback
            """),
            "/Users/dev/work/fallback-cwd"
        )
        XCTAssertEqual(
            CopilotParser.parseWorkspaceProject(yamlText: """
            git_root: ~
            cwd: ""
            repository: octocat/hello-world
            """),
            "octocat/hello-world"
        )

        let copilotRoot = root.appendingPathComponent(".copilot")
        let sessionDir = copilotRoot.appendingPathComponent("session-state/11111111-aaaa-bbbb-cccc-222222222222")
        try writeText("""
        id: 11111111-aaaa-bbbb-cccc-222222222222
        cwd: /Users/demo/projects/tokspeed/Sources
        git_root: /Users/demo/projects/tokspeed
        repository: thinkofuture/TokSpeed
        """, to: sessionDir.appendingPathComponent("workspace.yaml"))

        try writeJSONLines([
            [
                "id": "ev-start",
                "type": "session.start",
                "timestamp": "2026-06-01T10:00:00Z",
                "data": ["sessionId": "11111111-aaaa-bbbb-cccc-222222222222"]
            ],
            [
                "id": "ev-shut-1",
                "type": "session.shutdown",
                "timestamp": "2026-06-01T10:15:00Z",
                "data": [
                    "totalApiDurationMs": 24500,
                    "modelMetrics": [
                        // Standard nested entry.usage with cacheRead + cacheWrite
                        "claude-sonnet-4.5": [
                            "requests": ["count": 4, "cost": 0.12],
                            "usage": [
                                "inputTokens": 12000,
                                "outputTokens": 1800,
                                "cacheReadTokens": 7000,
                                "cacheWriteTokens": 1200
                            ]
                        ],
                        // Flat promptTokens / completionTokens fallback with no cache keys
                        "gpt-5": [
                            "promptTokens": 4000,
                            "completionTokens": 600
                        ],
                        // Missing model name stays "" (never "unknown")
                        "": [
                            "usage": [
                                "inputTokens": 300,
                                "outputTokens": 50
                            ]
                        ]
                    ]
                ]
            ]
        ], to: sessionDir.appendingPathComponent("events.jsonl"))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CopilotUsageCollector(root: copilotRoot.path)
        let now = Date(timeIntervalSince1970: 1_780_310_000)

        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 3)
        XCTAssertEqual(collector.filesReadCount, 1)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(buckets.count, 3)
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })

        let sonnet = try XCTUnwrap(byScope["copilot:11111111-aaaa-bbbb-cccc-222222222222:shutdown:ev-shut-1:claude-sonnet-4.5"])
        XCTAssertEqual(sonnet.kind, .summary)
        XCTAssertEqual(sonnet.model, "claude-sonnet-4.5")
        XCTAssertEqual(sonnet.input, 12000)
        XCTAssertTrue(sonnet.inputReported)
        XCTAssertEqual(sonnet.cachedInput, 8200, "cacheRead (7000) + cacheWrite (1200) must combine")
        XCTAssertEqual(sonnet.output, 1800)
        XCTAssertEqual(sonnet.reasoning, 0)
        XCTAssertEqual(sonnet.project, "/Users/demo/projects/tokspeed")

        let gpt5 = try XCTUnwrap(byScope["copilot:11111111-aaaa-bbbb-cccc-222222222222:shutdown:ev-shut-1:gpt-5"])
        XCTAssertEqual(gpt5.kind, .summary)
        XCTAssertEqual(gpt5.model, "gpt-5")
        XCTAssertEqual(gpt5.input, 4000)
        XCTAssertNil(gpt5.cachedInput, "Missing cache tokens must remain nil")
        XCTAssertEqual(gpt5.output, 600)
        XCTAssertEqual(gpt5.project, "/Users/demo/projects/tokspeed")

        let emptyModel = try XCTUnwrap(byScope["copilot:11111111-aaaa-bbbb-cccc-222222222222:shutdown:ev-shut-1:"])
        XCTAssertEqual(emptyModel.model, "", "Missing model name must remain empty string, never 'unknown'")
        XCTAssertEqual(emptyModel.input, 300)
        XCTAssertEqual(emptyModel.output, 50)
        XCTAssertNil(emptyModel.cachedInput)

        // Idle second pass: zero file reads, zero DB writes.
        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 0)
        XCTAssertEqual(collector.filesReadCount, 1, "Unchanged Copilot session must not be re-read on idle poll")
    }

    // MARK: - 2. Copilot Anti-2x Rule (assistant.usage Ignores session.shutdown)

    func testCopilotPerCallAssistantUsageIgnoresSessionShutdownToPreventDoubleCounting() throws {
        let root = try makeTempDir("TokSpeedCopilotAnti2x")
        defer { try? FileManager.default.removeItem(at: root) }

        let copilotRoot = root.appendingPathComponent(".copilot")
        let sessionDir = copilotRoot.appendingPathComponent("session-state/sess-anti-2x")
        try writeJSONLines([
            [
                "id": "call-1",
                "type": "assistant.usage",
                "timestamp": "2026-06-02T11:00:01Z",
                "data": [
                    "model": "claude-sonnet-4.5",
                    "inputTokens": 2000,
                    "outputTokens": 400,
                    "cacheReadTokens": 1000,
                    "cacheWriteTokens": 200
                ]
            ],
            [
                "id": "call-2",
                "type": "assistant.usage",
                "timestamp": "2026-06-02T11:00:15Z",
                "data": [
                    "model": "gpt-5",
                    "promptTokens": 1500,
                    "completionTokens": 300
                ]
            ],
            // Shutdown summary repeats totals -> MUST be completely ignored because assistant.usage exists.
            [
                "id": "shut-dup",
                "type": "session.shutdown",
                "timestamp": "2026-06-02T11:01:00Z",
                "data": [
                    "totalApiDurationMs": 9800,
                    "modelMetrics": [
                        "claude-sonnet-4.5": [
                            "usage": [
                                "inputTokens": 2000,
                                "outputTokens": 400,
                                "cacheReadTokens": 1000,
                                "cacheWriteTokens": 200
                            ]
                        ],
                        "gpt-5": [
                            "usage": [
                                "inputTokens": 1500,
                                "outputTokens": 300
                            ]
                        ]
                    ]
                ]
            ]
        ], to: sessionDir.appendingPathComponent("events.jsonl"))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CopilotUsageCollector(root: copilotRoot.path)
        let report = collector.collectWithReport(store: store, now: Date())

        XCTAssertEqual(report.usagePhase, .ok)
        XCTAssertEqual(report.usageRecordsWritten, 2)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(buckets.count, 2, "Must emit ONLY per-call assistant.usage and ignore session.shutdown")
        XCTAssertTrue(buckets.allSatisfy { $0.kind == .call })
        XCTAssertTrue(buckets.allSatisfy { $0.scope.contains(":usage:") })

        let summary = store.usageSummary(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(summary.input, 3500)
        XCTAssertEqual(summary.output, 700)
        XCTAssertEqual(summary.cachedInput, 1200)
    }

    // MARK: - 3. Copilot --resume Multi-Shutdown, Duplicate event.id Dedup, Oversized Line Skip & Workspace Backfill

    func testCopilotResumeMultipleShutdownsOversizedLineAndWorkspaceUpdate() throws {
        let root = try makeTempDir("TokSpeedCopilotResume")
        defer { try? FileManager.default.removeItem(at: root) }

        let copilotRoot = root.appendingPathComponent(".copilot")
        let sessionDir = copilotRoot.appendingPathComponent("session-state/sess-resume")
        let eventsURL = sessionDir.appendingPathComponent("events.jsonl")

        let hugeLine = "{\"id\":\"huge\",\"type\":\"assistant.message\",\"data\":{\"content\":\"" +
            String(repeating: "X", count: 8192) + "\"}}"
        let seg1 = "{\"id\":\"shut-seg-1\",\"type\":\"session.shutdown\",\"timestamp\":\"2026-06-03T09:00:00Z\",\"data\":{\"modelMetrics\":{\"claude-sonnet-4.5\":{\"usage\":{\"inputTokens\":1000,\"outputTokens\":200}}}}}"
        // Duplicate event.id for seg1 -> must merge/deduplicate instead of double counting.
        let seg1Dup = "{\"id\":\"shut-seg-1\",\"type\":\"session.shutdown\",\"timestamp\":\"2026-06-03T09:00:05Z\",\"data\":{\"modelMetrics\":{\"claude-sonnet-4.5\":{\"usage\":{\"inputTokens\":1000,\"outputTokens\":200}}}}}"
        // Distinct event.id after --resume -> separate segment counted independently.
        let seg2 = "{\"id\":\"shut-seg-2\",\"type\":\"session.shutdown\",\"timestamp\":\"2026-06-03T10:30:00Z\",\"data\":{\"modelMetrics\":{\"claude-sonnet-4.5\":{\"usage\":{\"inputTokens\":600,\"outputTokens\":150}}}}}"
        try writeText([seg1, hugeLine, seg1Dup, seg2].joined(separator: "\n") + "\n", to: eventsURL)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CopilotUsageCollector(root: copilotRoot.path, maxLineBytes: 2048, readChunkBytes: 512)
        let now = Date()

        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 2)

        let buckets1 = store.usageBuckets(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(buckets1.count, 2)
        XCTAssertTrue(buckets1.allSatisfy { $0.project == nil })
        let sum1 = store.usageSummary(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(sum1.input, 1600)
        XCTAssertEqual(sum1.output, 350)

        // Adding workspace.yaml changes combined (events.jsonl, workspace.yaml) stamp and backfills project.
        try writeText("git_root: /Users/demo/repos/copilot-app\n", to: sessionDir.appendingPathComponent("workspace.yaml"))
        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(collector.filesReadCount, 2)

        let buckets2 = store.usageBuckets(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(buckets2.count, 2)
        XCTAssertTrue(buckets2.allSatisfy { $0.project == "/Users/demo/repos/copilot-app" })
    }

    // MARK: - 4. Copilot Honest Usage-Only Reader Boundary

    func testCopilotReaderNeverFabricatesSpeedSamples() throws {
        let root = try makeTempDir("TokSpeedCopilotNoSpeed")
        defer { try? FileManager.default.removeItem(at: root) }

        let copilotRoot = root.appendingPathComponent(".copilot")
        let reader = CopilotReader(root: copilotRoot.path)
        let now = Date()

        reader.poll(forceScan: true, now: now)
        let emptySnap = reader.snapshot(now: now)
        XCTAssertNil(emptySnap.summary.last)
        XCTAssertNil(emptySnap.summary.live)
        XCTAssertTrue(reader.completedSpeedSamples(now: now).isEmpty)
        XCTAssertEqual(emptySnap.diagnostic.status, "No Copilot CLI sessions yet")
        XCTAssertEqual(emptySnap.diagnostic.sampleCount, 0)

        let sessionDir = copilotRoot.appendingPathComponent("session-state/sess-diag")
        try writeJSONLines([
            [
                "id": "s1",
                "type": "session.shutdown",
                "timestamp": "2026-06-04T08:00:00Z",
                "data": [
                    "totalApiDurationMs": 5000,
                    "modelMetrics": [
                        "claude-sonnet-4.5": [
                            "usage": ["inputTokens": 5000, "outputTokens": 1000]
                        ]
                    ]
                ]
            ]
        ], to: sessionDir.appendingPathComponent("events.jsonl"))

        reader.poll(forceScan: true, now: now)
        let snap = reader.snapshot(now: now)
        XCTAssertEqual(reader.completedSpeedSamples(now: now), [], "CopilotReader must never fabricate speed samples")
        XCTAssertNil(snap.summary.last)
        XCTAssertNil(snap.summary.live)
        XCTAssertFalse(snap.summary.active)
        XCTAssertTrue(snap.summary.history.isEmpty)
        XCTAssertEqual(snap.summary.model, "claude-sonnet-4.5")
        XCTAssertEqual(snap.diagnostic.sampleCount, 0)
        XCTAssertEqual(snap.activityDate, .distantPast)

        // Idle poll must not re-read unchanged session.
        XCTAssertEqual(reader.fileReadCount, 1)
        reader.poll(forceScan: false, now: now.addingTimeInterval(5))
        XCTAssertEqual(reader.fileReadCount, 1)

        // Registry check: Copilot CLI has no speed backfiller.
        XCTAssertNil(SourceRegistry.descriptor(for: .copilot)?.makeSpeedBackfiller)
        XCTAssertFalse(SourceRegistry.makeDefaultSpeedBackfillers().contains { $0.source == .copilot })
    }

    // MARK: - 5. Goose SQLite WAL, In-Place Growth Upsert (Zero Duplicate Rows) & Model/Project/Snapshot Rules

    func testGooseSQLiteWALGrowthUpsertAndTokenRules() throws {
        let root = try makeTempDir("TokSpeedGooseWAL")
        defer { try? FileManager.default.removeItem(at: root) }

        // Verify GooseHome discovery with and without GOOSE_PATH_ROOT.
        XCTAssertEqual(
            GooseHome.sessionsDirectories(environment: [:], home: root.path),
            [
                root.appendingPathComponent(".local/share/goose/sessions").path,
                root.appendingPathComponent("Library/Application Support/Block/goose/data/sessions").path
            ]
        )
        XCTAssertEqual(
            GooseHome.sessionsDirectories(
                environment: ["GOOSE_PATH_ROOT": root.appendingPathComponent("custom-goose").path],
                home: root.path
            ),
            [root.appendingPathComponent("custom-goose/data/sessions").path]
        )

        let sessionsDir = root.appendingPathComponent("sessions")
        let dbURL = sessionsDir.appendingPathComponent("sessions.db")
        let db = try openReadWriteSQLite(at: dbURL)
        defer { sqlite3_close_v2(db) }

        try execSQL(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY,
                working_dir TEXT,
                model_config_json TEXT,
                provider_name TEXT,
                created_at TEXT,
                updated_at TEXT,
                accumulated_input_tokens INTEGER,
                accumulated_output_tokens INTEGER,
                accumulated_total_tokens INTEGER,
                accumulated_cache_read_tokens INTEGER,
                accumulated_cache_write_tokens INTEGER,
                input_tokens INTEGER,
                output_tokens INTEGER
            );
            INSERT INTO sessions VALUES (
                'g-grow',
                '/Users/demo/dev/goose-repo/',
                '{"model_name":"claude-sonnet-4-5","temperature":0.1}',
                'anthropic',
                '2026-06-05 09:00:00',
                '2026-06-05 09:05:00',
                4000, 800, 4800, 2000, 500,
                999, 111
            );
            -- Fallback to snapshot input_tokens/output_tokens ONLY when BOTH accumulated_* are NULL
            INSERT INTO sessions VALUES (
                'g-fallback',
                '/Users/demo/dev/legacy-proj',
                '{"model":"gpt-5"}',
                'openai',
                '2026-06-05T10:00:00Z',
                '2026-06-05T10:02:00Z',
                NULL, NULL, NULL, NULL, NULL,
                1200, 300
            );
            -- Missing model_config_json stays "" (never "unknown" or provider_name)
            INSERT INTO sessions VALUES (
                'g-nomodel',
                NULL,
                NULL,
                'openai',
                1780657200,
                1780657500,
                500, 100, 600, NULL, NULL,
                NULL, NULL
            );
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GooseUsageCollector(sessionsDirectory: sessionsDir.path)
        let now = Date()

        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 3)
        XCTAssertEqual(collector.databaseReadCount, 1)

        let initialBuckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(initialBuckets.count, 3)
        let byScope1 = Dictionary(uniqueKeysWithValues: initialBuckets.map { ($0.scope, $0) })

        let grow1 = try XCTUnwrap(byScope1["goose:session:g-grow"])
        XCTAssertEqual(grow1.kind, .summary)
        XCTAssertEqual(grow1.model, "claude-sonnet-4-5")
        XCTAssertEqual(grow1.input, 4000, "Must use accumulated_input_tokens, not snapshot input_tokens")
        XCTAssertEqual(grow1.output, 800, "Must use accumulated_output_tokens, not snapshot output_tokens")
        XCTAssertEqual(grow1.cachedInput, 2500, "cache_read (2000) + cache_write (500)")
        XCTAssertEqual(grow1.project, "/Users/demo/dev/goose-repo")

        let fallback = try XCTUnwrap(byScope1["goose:session:g-fallback"])
        XCTAssertEqual(fallback.model, "gpt-5")
        XCTAssertEqual(fallback.input, 1200)
        XCTAssertEqual(fallback.output, 300)
        XCTAssertNil(fallback.cachedInput)
        XCTAssertEqual(fallback.project, "/Users/demo/dev/legacy-proj")

        let noModel = try XCTUnwrap(byScope1["goose:session:g-nomodel"])
        XCTAssertEqual(noModel.model, "", "Missing model_config_json must normalize to empty string")
        XCTAssertEqual(noModel.input, 500)
        XCTAssertEqual(noModel.output, 100)
        XCTAssertNil(noModel.cachedInput)
        XCTAssertNil(noModel.project)

        // Idle second pass: WAL stamp unchanged -> zero DB reads, zero writes.
        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 0)
        XCTAssertEqual(collector.databaseReadCount, 1, "Idle poll with unchanged sessions.db/WAL must not re-open DB")

        // Mutate session g-grow in WAL (grow accumulated tokens AND bump updated_at):
        // Fixed created_at + scope must UPSERT in place with ZERO duplicate rows!
        try execSQL(db, """
            UPDATE sessions
            SET accumulated_input_tokens = 9500,
                accumulated_output_tokens = 2100,
                accumulated_cache_read_tokens = 5000,
                accumulated_cache_write_tokens = 1000,
                updated_at = '2026-06-05 11:30:00'
            WHERE id = 'g-grow';
            """)

        let r3 = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(r3.usagePhase, .ok)
        XCTAssertEqual(r3.usageRecordsWritten, 1)
        XCTAssertEqual(collector.databaseReadCount, 2)

        let updatedBuckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(updatedBuckets.count, 3, "Growing session must update in place without creating duplicate rows")
        let grow2 = try XCTUnwrap(updatedBuckets.first { $0.scope == "goose:session:g-grow" })
        XCTAssertEqual(grow2.input, 9500)
        XCTAssertEqual(grow2.output, 2100)
        XCTAssertEqual(grow2.cachedInput, 6000)
        XCTAssertEqual(grow2.start, grow1.start, "Immutable created_at must remain unchanged across updates")
    }

    // MARK: - 6. Goose Older Schema Compatibility (Missing Cache / Model Columns) & SQLITE_BUSY Recovery

    func testGooseOlderSchemaAndSQLiteBusyRecovery() throws {
        let root = try makeTempDir("TokSpeedGooseSchemaBusy")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("sessions")
        let dbURL = sessionsDir.appendingPathComponent("sessions.db")
        let db = try openReadWriteSQLite(at: dbURL)
        defer { sqlite3_close_v2(db) }

        // Minimal old Goose schema: omits cache columns, model_config_json, provider_name, updated_at.
        try execSQL(db, """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY,
                working_dir TEXT,
                created_at INTEGER,
                accumulated_input_tokens INTEGER,
                accumulated_output_tokens INTEGER
            );
            INSERT INTO sessions VALUES ('old-1', '/Users/demo/old-repo', 1780700000000, 3000, 600);
            """)

        // Hold an EXCLUSIVE transaction lock on the rollback-journal DB to force SQLITE_BUSY.
        try execSQL(db, "BEGIN EXCLUSIVE;")

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GooseUsageCollector(sessionsDirectory: sessionsDir.path, busyTimeoutMs: 20)
        let now = Date()

        let busyReport = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(busyReport.usagePhase, .error, "SQLITE_BUSY must return .error")
        XCTAssertEqual(busyReport.usageRecordsWritten, 0)
        XCTAssertNil(
            store.checkpoint(source: GooseUsageCollector.checkpointSource, location: dbURL.path),
            "SQLITE_BUSY must never advance or commit a stable checkpoint"
        )

        // Release exclusive lock -> next poll succeeds and ingests old-schema row cleanly.
        try execSQL(db, "COMMIT;")

        let recovered = collector.collectWithReport(store: store, now: now.addingTimeInterval(10))
        XCTAssertEqual(recovered.usagePhase, .ok)
        XCTAssertEqual(recovered.usageRecordsWritten, 1)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets[0].scope, "goose:session:old-1")
        XCTAssertEqual(buckets[0].input, 3000)
        XCTAssertEqual(buckets[0].output, 600)
        XCTAssertNil(buckets[0].cachedInput)
        XCTAssertEqual(buckets[0].model, "")
        XCTAssertEqual(buckets[0].project, "/Users/demo/old-repo")
        XCTAssertEqual(buckets[0].start.timeIntervalSince1970, 1_780_700_000.0, accuracy: 1e-3)

        let cp = try XCTUnwrap(store.checkpoint(source: GooseUsageCollector.checkpointSource, location: dbURL.path))
        XCTAssertTrue(cp.complete)
    }

    // MARK: - 7. Goose Legacy *.jsonl Compatibility & Anti-2x Guard Against sessions.db

    func testGooseLegacyJSONLAndAntiDoubleCountWithSessionsDB() throws {
        let root = try makeTempDir("TokSpeedGooseLegacy")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("sessions")
        let dbURL = sessionsDir.appendingPathComponent("sessions.db")
        let db = try openReadWriteSQLite(at: dbURL)
        defer { sqlite3_close_v2(db) }

        try execSQL(db, """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY,
                working_dir TEXT,
                model_config_json TEXT,
                created_at TEXT,
                accumulated_input_tokens INTEGER,
                accumulated_output_tokens INTEGER
            );
            INSERT INTO sessions VALUES (
                'migrated-1',
                '/Users/demo/migrated',
                '{"model_name":"claude-opus-4"}',
                '2026-05-10T08:00:00Z',
                5000, 1200
            );
            """)

        // Legacy file with the SAME id as sessions.db (even with a different model/timestamp) -> MUST be skipped!
        try writeJSONLines([
            [
                "id": "migrated-1",
                "working_dir": "/Users/demo/migrated",
                "created_at": "2026-05-10T08:00:05Z",
                "accumulated_input_tokens": 5000,
                "accumulated_output_tokens": 1200,
                "model_config": ["model_name": "legacy-model-name"]
            ],
            ["role": "user", "content": "ignored body line"]
        ], to: sessionsDir.appendingPathComponent("migrated-1.jsonl"))

        // Legacy-only file NOT in sessions.db -> MUST be ingested cleanly.
        try writeJSONLines([
            [
                "id": "legacy-only-2",
                "working_dir": "/Users/demo/legacy-only",
                "created_at": "2026-05-01T14:30:00Z",
                "accumulated_input_tokens": 2200,
                "accumulated_output_tokens": 450,
                "model_config": ["model_name": "claude-sonnet-4"]
            ],
            ["role": "assistant", "content": "done"]
        ], to: sessionsDir.appendingPathComponent("legacy-only-2.jsonl"))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GooseUsageCollector(sessionsDirectory: sessionsDir.path)
        let now = Date()

        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 2)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(buckets.count, 2, "Migrated session must be counted once from sessions.db, never 2x from legacy jsonl")
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })
        XCTAssertEqual(byScope["goose:session:migrated-1"]?.model, "claude-opus-4")
        XCTAssertEqual(byScope["goose:session:legacy-only-2"]?.model, "claude-sonnet-4")
        XCTAssertEqual(byScope["goose:session:legacy-only-2"]?.input, 2200)
        XCTAssertEqual(byScope["goose:session:legacy-only-2"]?.output, 450)
        XCTAssertEqual(byScope["goose:session:legacy-only-2"]?.project, "/Users/demo/legacy-only")

        // Second pass: unchanged DB & legacy files -> 0 reads.
        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 0)
        XCTAssertEqual(collector.databaseReadCount, 1)
        XCTAssertEqual(collector.legacyFilesReadCount, 2)

        // Third pass: a NEW backup legacy file for already-migrated ID appears while sessions.db is unchanged -> still skipped!
        try writeJSONLines([
            [
                "id": "migrated-1",
                "created_at": "2026-05-10T08:00:09Z",
                "accumulated_input_tokens": 5000,
                "accumulated_output_tokens": 1200,
                "model_config": ["model_name": "another-legacy-copy"]
            ]
        ], to: sessionsDir.appendingPathComponent("migrated-1-copy.jsonl"))

        let r3 = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(r3.usagePhase, .ok)
        XCTAssertEqual(r3.usageRecordsWritten, 0)
        XCTAssertEqual(store.usageBuckets(query: UsageQuery(sources: [.goose])).count, 2)
    }

    // MARK: - 8. Goose Honest Usage-Only Reader Boundary

    func testGooseReaderNeverFabricatesSpeedSamples() throws {
        let root = try makeTempDir("TokSpeedGooseNoSpeed")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("sessions")
        let reader = GooseReader(sessionsDirectory: sessionsDir.path)
        let now = Date()

        reader.poll(forceScan: true, now: now)
        let emptySnap = reader.snapshot(now: now)
        XCTAssertNil(emptySnap.summary.last)
        XCTAssertNil(emptySnap.summary.live)
        XCTAssertTrue(reader.completedSpeedSamples(now: now).isEmpty)
        XCTAssertEqual(emptySnap.diagnostic.status, "No Goose sessions yet")
        XCTAssertEqual(emptySnap.diagnostic.sampleCount, 0)

        let dbURL = sessionsDir.appendingPathComponent("sessions.db")
        let db = try openReadWriteSQLite(at: dbURL)
        defer { sqlite3_close_v2(db) }
        try execSQL(db, """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY,
                model_config_json TEXT,
                created_at TEXT,
                updated_at TEXT,
                accumulated_input_tokens INTEGER,
                accumulated_output_tokens INTEGER
            );
            INSERT INTO sessions VALUES (
                'diag-1',
                '{"model_name":"claude-sonnet-4-5"}',
                '2026-06-06T09:00:00Z',
                '2026-06-06T09:10:00Z',
                4200, 900
            );
            """)

        reader.poll(forceScan: true, now: now)
        let snap = reader.snapshot(now: now)
        XCTAssertEqual(reader.completedSpeedSamples(now: now), [], "GooseReader must never fabricate speed samples")
        XCTAssertNil(snap.summary.last)
        XCTAssertNil(snap.summary.live)
        XCTAssertFalse(snap.summary.active)
        XCTAssertTrue(snap.summary.history.isEmpty)
        XCTAssertEqual(snap.summary.model, "claude-sonnet-4-5")
        XCTAssertEqual(snap.diagnostic.sampleCount, 0)
        XCTAssertEqual(snap.activityDate, .distantPast)

        // Idle poll must not re-read unchanged DB.
        XCTAssertEqual(reader.databaseReadCount, 1)
        reader.poll(forceScan: false, now: now.addingTimeInterval(5))
        XCTAssertEqual(reader.databaseReadCount, 1)

        // Registry check: Goose has no speed backfiller.
        XCTAssertNil(SourceRegistry.descriptor(for: .goose)?.makeSpeedBackfiller)
        XCTAssertFalse(SourceRegistry.makeDefaultSpeedBackfillers().contains { $0.source == .goose })
    }

    // MARK: - 9. SVG Logos, 8-Locale Localizable.strings & Install Detection

    func testProviderLogosAndLocalizationsForCopilotAndGoose() throws {
        for source in [SourceMode.copilot, .goose] {
            let image = ProviderLogo.image(source)
            XCTAssertNotNil(image, "ProviderLogo.image(.\(source.rawValue)) must not be nil")
            XCTAssertEqual(image?.isTemplate, true, "ProviderLogo.image(.\(source.rawValue)) must be template")
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let logosRoot = repoRoot.appendingPathComponent("Resources/Logos")
        for (fileName, expectedViewBox, minBound) in [
            ("copilot.svg", "0 0 24 24", CGFloat(18)),
            ("goose.svg", "0 0 45 45", CGFloat(35))
        ] {
            let svg = try String(contentsOf: logosRoot.appendingPathComponent(fileName), encoding: .utf8)
            let parsed = ProviderLogo.parsePath(svg)
            XCTAssertNotNil(parsed, "\(fileName) must parse cleanly with ProviderLogo.parsePath")
            XCTAssertGreaterThan(parsed?.bounds.width ?? 0, minBound)
            XCTAssertGreaterThan(parsed?.bounds.height ?? 0, minBound)
            XCTAssertTrue(svg.contains(#"viewBox="\#(expectedViewBox)""#), "\(fileName) must use \(expectedViewBox) viewBox")
            XCTAssertTrue(svg.contains(#"fill="white""#), "\(fileName) must use fill=\"white\"")
            XCTAssertFalse(svg.contains("stroke"), "\(fileName) must not use stroke")
            XCTAssertFalse(svg.contains("transform"), "\(fileName) must not use transform")
            XCTAssertFalse(svg.contains("<style"), "\(fileName) must not use <style>")
            XCTAssertFalse(svg.contains("<defs"), "\(fileName) must not use <defs>")
            XCTAssertFalse(svg.contains("<circle"), "\(fileName) must not use <circle>")
            XCTAssertFalse(svg.contains("<rect"), "\(fileName) must not use <rect>")
            let dRegex = try NSRegularExpression(pattern: #"\bd="([^"]+)""#)
            let matches = dRegex.matches(in: svg, range: NSRange(svg.startIndex..., in: svg))
            XCTAssertFalse(matches.isEmpty)
            for match in matches {
                let d = String(svg[Range(match.range(at: 1), in: svg)!])
                XCTAssertFalse(d.contains("A") || d.contains("a"), "\(fileName) path must not contain arc commands A/a")
            }
        }

        // Verify all 8 .lproj Localizable.strings contain both M4.1 Copilot & Goose keys.
        let requiredKeys = [
            "Copilot CLI logs only record cumulative session API duration, not per-call generation speed. Token usage is tracked in History.",
            "Goose sessions record cumulative token usage only, without per-call response timing. Token usage is tracked in History."
        ]
        let locales = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"]
        for locale in locales {
            let url = repoRoot.appendingPathComponent("Resources/\(locale).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String], "Invalid strings file for \(locale)")
            for key in requiredKeys {
                let value = dict[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                XCTAssertFalse(value.isEmpty, "Missing localization key '\(key)' in \(locale).lproj")
            }
        }
    }

    func testInstallDetectionForCopilotAndGoose() throws {
        let fm = FileManager.default
        let root = try makeTempDir("TokSpeedInstallCopilotGoose")
        defer { try? fm.removeItem(at: root) }

        func write(_ relative: String, executable: Bool = false) throws {
            let url = root.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url)
            if executable {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }

        func writeAppBundle(at relative: String, execName: String, bundleID: String) throws -> URL {
            let appURL = root.appendingPathComponent(relative)
            try write("\(relative)/Contents/MacOS/\(execName)", executable: true)
            let plist = try PropertyListSerialization.data(
                fromPropertyList: [
                    "CFBundleExecutable": execName,
                    "CFBundleIdentifier": bundleID,
                    "CFBundlePackageType": "APPL"
                ],
                format: .xml,
                options: 0
            )
            try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
            return appURL
        }

        func detect(path: String = "", bundleLookup: (String) -> URL? = { _ in nil }) -> Set<SourceMode> {
            InstalledTools.detect(
                environment: ["PATH": path],
                home: root.path,
                systemBinDirectories: [],
                applicationDirectories: [root.appendingPathComponent("Applications").path],
                applicationURL: bundleLookup
            )
        }

        // Residual ~/.copilot, ~/.config/goose, ~/.local/share/goose MUST return empty set.
        try write(".copilot/session-state/old-session/events.jsonl")
        try write(".copilot/session-state/old-session/workspace.yaml")
        try write(".config/goose/config.yaml")
        try write(".local/share/goose/sessions/sessions.db")
        XCTAssertTrue(detect().isEmpty, "Residual ~/.copilot, ~/.config/goose, ~/.local/share/goose must not count as installed")

        // copilot CLI detection
        try write(".local/bin/copilot", executable: true)
        XCTAssertEqual(detect(), [.copilot])

        // goose CLI detection
        try write(".local/bin/goose", executable: true)
        XCTAssertEqual(detect(), [.copilot, .goose])

        // Remove goose CLI -> install Goose.app (com.electron.goose)
        try fm.removeItem(at: root.appendingPathComponent(".local/bin/goose"))
        XCTAssertEqual(detect(), [.copilot])

        let electronApp = try writeAppBundle(
            at: "Applications/Goose.app",
            execName: "Goose",
            bundleID: "com.electron.goose"
        )
        XCTAssertEqual(detect(), [.copilot, .goose])

        // Move Goose.app outside Applications -> Launch Services lookup by com.electron.goose still detects it.
        let elsewhere = root.appendingPathComponent("CustomApps/Goose.app")
        try fm.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: electronApp, to: elsewhere)
        XCTAssertEqual(detect(), [.copilot])
        XCTAssertTrue(detect { $0 == "com.electron.goose" ? elsewhere : nil }.contains(.goose))

        // Verify customDetector also detects com.block.goose bundle ID in ~/Applications.
        let userBlockApp = try writeAppBundle(
            at: "Applications/BlockGoose.app",
            execName: "Goose",
            bundleID: "com.block.goose"
        )
        XCTAssertTrue(detect().contains(.goose), "customDetector must detect com.block.goose desktop bundle")
        try fm.removeItem(at: userBlockApp)
        XCTAssertFalse(detect().contains(.goose))

        // Verify customDetector scans injected system /Applications directories (outside home/Applications).
        let systemAppsDir = root.appendingPathComponent("SystemApplications", isDirectory: true)
        try fm.createDirectory(at: systemAppsDir, withIntermediateDirectories: true)
        let systemBlockApp = try writeAppBundle(
            at: "SystemApplications/BlockGoose.app",
            execName: "Goose",
            bundleID: "com.block.goose"
        )
        let systemDetected = InstalledTools.detect(
            environment: ["PATH": ""],
            home: root.path,
            systemBinDirectories: [],
            applicationDirectories: [systemAppsDir.path],
            applicationURL: { _ in nil }
        )
        XCTAssertTrue(systemDetected.contains(.goose), "customDetector must inspect injected /Applications directories")

        // Move com.block.goose outside Applications -> Launch Services lookup detects it cleanly.
        let customBlockApp = root.appendingPathComponent("CustomApps/BlockGoose.app")
        try fm.moveItem(at: systemBlockApp, to: customBlockApp)
        XCTAssertFalse(detect().contains(.goose))
        XCTAssertTrue(
            detect { $0 == "com.block.goose" ? customBlockApp : nil }.contains(.goose),
            "customDetector must detect com.block.goose via Launch Services lookup"
        )

        // Bundles located inside .Trash must never count as installed (via Launch Services or directory scan).
        let trashedApp = try writeAppBundle(
            at: ".Trash/BlockGoose.app",
            execName: "Goose",
            bundleID: "com.block.goose"
        )
        XCTAssertFalse(
            detect { $0 == "com.block.goose" ? trashedApp : nil }.contains(.goose),
            "Trashed com.block.goose app must be ignored"
        )
    }

    // MARK: - 10. Anti-2x Regression: Copilot Shutdown->Usage Upgrade & Goose Delayed/Switched Model

    func testCopilotShutdownUpgradeToAssistantUsageCleansStaleShutdownRowsAtomically() throws {
        let root = try makeTempDir("TokSpeedCopilotUpgradeAnti2x")
        defer { try? FileManager.default.removeItem(at: root) }

        let copilotRoot = root.appendingPathComponent(".copilot")
        // Include SQL LIKE metacharacters (_ and %) in session ID to verify ESCAPE '\' isolation.
        let targetSessionID = "sess_1%target"
        let siblingSessionID = "sessX1Xtarget"

        let targetDir = copilotRoot.appendingPathComponent("session-state/\(targetSessionID)")
        let siblingDir = copilotRoot.appendingPathComponent("session-state/\(siblingSessionID)")
        let targetEvents = targetDir.appendingPathComponent("events.jsonl")
        let siblingEvents = siblingDir.appendingPathComponent("events.jsonl")

        let initialTargetShutdown: [String: Any] = [
            "id": "shut-1",
            "type": "session.shutdown",
            "timestamp": "2026-06-10T10:00:00Z",
            "data": [
                "modelMetrics": [
                    "claude-sonnet-4.5": [
                        "usage": ["inputTokens": 3000, "outputTokens": 500, "cacheReadTokens": 1000]
                    ]
                ]
            ]
        ]
        try writeJSONLines([initialTargetShutdown], to: targetEvents)

        let siblingShutdown: [String: Any] = [
            "id": "shut-sib",
            "type": "session.shutdown",
            "timestamp": "2026-06-10T10:01:00Z",
            "data": [
                "modelMetrics": [
                    "gpt-5": [
                        "usage": ["inputTokens": 2000, "outputTokens": 300]
                    ]
                ]
            ]
        ]
        try writeJSONLines([siblingShutdown], to: siblingEvents)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CopilotUsageCollector(root: copilotRoot.path)
        let now = Date()

        // Pass 1: Both sessions ingest session.shutdown summaries.
        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 2)
        XCTAssertEqual(store.usageBuckets(query: UsageQuery(sources: [.copilot])).count, 2)

        // Pass 2: Target session resumes and records per-call assistant.usage events.
        // Its stale :shutdown: row must be deleted atomically in the same transaction,
        // while siblingSessionID (which would match an unescaped LIKE) must remain intact!
        let call1: [String: Any] = [
            "id": "call-1",
            "type": "assistant.usage",
            "timestamp": "2026-06-10T09:58:00Z",
            "data": [
                "model": "claude-sonnet-4.5",
                "inputTokens": 3000,
                "outputTokens": 500,
                "cacheReadTokens": 1000
            ]
        ]
        let call2: [String: Any] = [
            "id": "call-2",
            "type": "assistant.usage",
            "timestamp": "2026-06-10T10:20:00Z",
            "data": [
                "model": "claude-sonnet-4.5",
                "inputTokens": 1200,
                "outputTokens": 250
            ]
        ]
        try writeJSONLines([initialTargetShutdown, call1, call2], to: targetEvents)

        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 2)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(buckets.count, 3, "Target shutdown row must be replaced by 2 per-call rows, plus 1 untouched sibling shutdown row")
        XCTAssertFalse(
            buckets.contains { $0.scope.hasPrefix("copilot:\(targetSessionID):shutdown:") },
            "Stale target :shutdown: rows must be cleaned when upgrading to assistant.usage"
        )
        XCTAssertEqual(
            buckets.filter { $0.scope.hasPrefix("copilot:\(targetSessionID):usage:") }.count,
            2
        )
        XCTAssertEqual(
            buckets.filter { $0.scope.hasPrefix("copilot:\(siblingSessionID):shutdown:") }.count,
            1,
            "SQL LIKE wildcard escaping must protect sibling sessions from accidental deletion"
        )

        let summary = store.usageSummary(query: UsageQuery(sources: [.copilot]))
        XCTAssertEqual(summary.input, 3000 + 1200 + 2000)
        XCTAssertEqual(summary.output, 500 + 250 + 300)
    }

    func testGooseDelayedModelAndMidSessionModelSwitchDoNotDoubleCount() throws {
        let root = try makeTempDir("TokSpeedGooseModelSwitchAnti2x")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("sessions")
        let dbURL = sessionsDir.appendingPathComponent("sessions.db")
        let db = try openReadWriteSQLite(at: dbURL)
        defer { sqlite3_close_v2(db) }

        try execSQL(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY,
                working_dir TEXT,
                model_config_json TEXT,
                created_at TEXT,
                updated_at TEXT,
                accumulated_input_tokens INTEGER,
                accumulated_output_tokens INTEGER
            );
            INSERT INTO sessions VALUES (
                'g-switch',
                '/Users/demo/dev/goose-switch',
                NULL,
                '2026-06-11 08:00:00',
                '2026-06-11 08:01:00',
                1000, 200
            );
            """)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GooseUsageCollector(sessionsDirectory: sessionsDir.path)
        let now = Date()

        // Pass 1: initial row with NULL model_config_json -> model == ""
        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 1)
        var buckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets[0].model, "")
        XCTAssertEqual(buckets[0].input, 1000)
        XCTAssertEqual(buckets[0].output, 200)

        // Pass 2: real model_config_json appears later -> replaces model="" row without 2x counting.
        try execSQL(db, """
            UPDATE sessions
            SET model_config_json = '{"model_name":"claude-sonnet-4-5"}',
                accumulated_input_tokens = 3500,
                accumulated_output_tokens = 700,
                updated_at = '2026-06-11 08:05:00'
            WHERE id = 'g-switch';
            """)
        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 1)
        buckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(buckets.count, 1, "Filling real model name must clean old empty-model summary row")
        XCTAssertEqual(buckets[0].model, "claude-sonnet-4-5")
        XCTAssertEqual(buckets[0].input, 3500)
        XCTAssertEqual(buckets[0].output, 700)

        // Pass 3: user switches model mid-session to gpt-5 -> replaces previous model row without 2x counting.
        try execSQL(db, """
            UPDATE sessions
            SET model_config_json = '{"model_name":"gpt-5"}',
                accumulated_input_tokens = 8200,
                accumulated_output_tokens = 1650,
                updated_at = '2026-06-11 08:15:00'
            WHERE id = 'g-switch';
            """)
        let r3 = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(r3.usagePhase, .ok)
        XCTAssertEqual(r3.usageRecordsWritten, 1)
        buckets = store.usageBuckets(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(buckets.count, 1, "Mid-session model switch must replace prior model summary row without 2x counting")
        XCTAssertEqual(buckets[0].model, "gpt-5")
        XCTAssertEqual(buckets[0].input, 8200)
        XCTAssertEqual(buckets[0].output, 1650)

        let summary = store.usageSummary(query: UsageQuery(sources: [.goose]))
        XCTAssertEqual(summary.input, 8200)
        XCTAssertEqual(summary.output, 1650)
    }
}
