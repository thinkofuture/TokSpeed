import AppKit
import Foundation
@testable import TokSpeedApp
import XCTest

final class ClineFamilyTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJSON(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url)
    }

    private func jsonString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func taskDir(
        appSupport: URL,
        editorFolder: String,
        config: ClineFamilyConfig,
        taskID: String
    ) -> URL {
        appSupport
            .appendingPathComponent(editorFolder, isDirectory: true)
            .appendingPathComponent("User/globalStorage/\(config.extensionID)/tasks/\(taskID)", isDirectory: true)
    }

    // MARK: - 1. Cline: ui_messages + task_metadata Mid-Task Model Switch + Conversation CWD

    func testClineMidTaskModelSwitchConversationCWDAndMultiEditorIsolation() throws {
        let root = try makeTempDir("TokSpeedClineEndToEnd")
        defer { try? FileManager.default.removeItem(at: root) }

        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        let vscodeTask = taskDir(appSupport: appSupport, editorFolder: "Code", config: .cline, taskID: "task-shared-1")
        let t0: Int64 = 1_745_000_000_500 // before first model_usage entry -> falls back to first entry
        let t1: Int64 = 1_745_000_002_000 // matches first model_usage entry
        let t2: Int64 = 1_745_000_020_000 // after mid-task switch to gpt-5

        let uiMessages: [[String: Any]] = [
            ["ts": t0 - 100, "type": "say", "say": "task", "text": "Refactor parser module"],
            [
                "ts": t0,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "request": "SUPER_SECRET_USER_PROMPT_MUST_NOT_LEAK",
                    "tokensIn": 500,
                    "tokensOut": 120,
                    "cacheReads": 1500,
                    "cost": 0.008
                ])
            ],
            ["ts": t0 + 200, "type": "say", "say": "text", "text": "Reading files..."],
            [
                "ts": t1,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 800,
                    "tokensOut": 240,
                    "cacheReads": 1000,
                    "cacheWrites": 200,
                    "cost": 0.015
                ])
            ],
            // Entry without valid ts must be skipped (never fabricated from mtime)
            [
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString(["tokensIn": 999, "tokensOut": 111, "cost": 0.01])
            ],
            // Zero-token entry must be skipped
            [
                "ts": t1 + 500,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString(["tokensIn": 0, "tokensOut": 0])
            ],
            [
                "ts": t2,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 1200,
                    "tokensOut": 350,
                    "cost": 0.022
                ])
            ]
        ]
        try writeJSON(uiMessages, to: vscodeTask.appendingPathComponent("ui_messages.json"))

        // Unsorted model_usage array to verify chronological sorting & mid-task model switch.
        let metadata: [String: Any] = [
            "model_usage": [
                ["ts": 1_745_000_015_000, "model_id": "gpt-5", "model_provider_id": "openai"],
                ["ts": 1_745_000_001_000, "model_id": "claude-sonnet-4-20250514", "model_provider_id": "anthropic"]
            ]
        ]
        try writeJSON(metadata, to: vscodeTask.appendingPathComponent("task_metadata.json"))

        // No workspace in task_metadata/history_item -> must fall back to user <environment_details> CWD,
        // ignoring spoofed assistant message and paths outside <environment_details>.
        let conversationHistory: [[String: Any]] = [
            [
                "role": "assistant",
                "content": "<environment_details>\n# Current Working Directory (/spoof/assistant/path) Files\n</environment_details>"
            ],
            [
                "role": "user",
                "content": [
                    ["type": "text", "text": "<task>\n# Current Working Directory (/spoof/outside/tag)\n</task>"],
                    [
                        "type": "text",
                        "text": "<environment_details>\n# VSCode Visible Files\nSources/App.swift\n\n# Current Working Directory (/Users/alice/dev/my-app (v2)/) Files\nREADME.md\n</environment_details>"
                    ]
                ]
            ]
        ]
        try writeJSON(conversationHistory, to: vscodeTask.appendingPathComponent("api_conversation_history.json"))

        // Second editor (Cursor) with the EXACT SAME taskID + missing model/cache to test isolation & honest defaults.
        let cursorTask = taskDir(appSupport: appSupport, editorFolder: "Cursor", config: .cline, taskID: "task-shared-1")
        try writeJSON([
            [
                "ts": t0,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 300,
                    "tokensOut": 90,
                    "cost": 0.004
                ])
            ]
        ], to: cursorTask.appendingPathComponent("ui_messages.json"))

        let beforeFiles = Set(try FileManager.default.contentsOfDirectory(atPath: vscodeTask.path))

        let collector = ClineFamilyUsageCollector(config: .cline, appSupportRoot: appSupport.path)
        let report = collector.collectWithReport(store: store, now: Date())
        XCTAssertEqual(report.usagePhase, .ok)
        XCTAssertEqual(report.usageRecordsWritten, 4)
        XCTAssertEqual(collector.tasksReadCount, 2)

        // Strictly read-only: no .lock or extra files created inside task directory.
        let afterFiles = Set(try FileManager.default.contentsOfDirectory(atPath: vscodeTask.path))
        XCTAssertEqual(beforeFiles, afterFiles, "Collector must never create lock files or modify task directory")

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.cline]))
        XCTAssertEqual(buckets.count, 4)
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })

        let b0 = try XCTUnwrap(byScope["cline:vscode|task-shared-1|req|\(t0)|0"])
        XCTAssertEqual(b0.model, "claude-sonnet-4-20250514", "Request before first model_usage entry must pick first entry")
        XCTAssertEqual(b0.input, 500)
        XCTAssertTrue(b0.inputReported)
        XCTAssertEqual(b0.cachedInput, 1500)
        XCTAssertEqual(b0.output, 120)
        XCTAssertEqual(b0.reasoning, 0)
        XCTAssertTrue(b0.complete)
        XCTAssertEqual(b0.project, "/Users/alice/dev/my-app (v2)")
        XCTAssertEqual(b0.start.timeIntervalSince1970, Double(t0) / 1000.0, accuracy: 0.001)

        let b1 = try XCTUnwrap(byScope["cline:vscode|task-shared-1|req|\(t1)|0"])
        XCTAssertEqual(b1.model, "claude-sonnet-4-20250514")
        XCTAssertEqual(b1.input, 800)
        XCTAssertEqual(b1.cachedInput, 1200) // cacheReads 1000 + cacheWrites 200
        XCTAssertEqual(b1.output, 240)
        XCTAssertEqual(b1.project, "/Users/alice/dev/my-app (v2)")

        let b2 = try XCTUnwrap(byScope["cline:vscode|task-shared-1|req|\(t2)|0"])
        XCTAssertEqual(b2.model, "gpt-5", "Mid-task model switch must apply to subsequent api_req_started calls")
        XCTAssertEqual(b2.input, 1200)
        XCTAssertNil(b2.cachedInput, "Omitted cacheReads/cacheWrites must remain nil")
        XCTAssertEqual(b2.output, 350)
        XCTAssertEqual(b2.project, "/Users/alice/dev/my-app (v2)")

        let cursorBucket = try XCTUnwrap(byScope["cline:cursor|task-shared-1|req|\(t0)|0"])
        XCTAssertEqual(cursorBucket.model, "", "Missing model must stay empty string, never 'unknown'")
        XCTAssertNil(cursorBucket.cachedInput)
        XCTAssertNil(cursorBucket.project, "Missing workspace/conversation history must keep project nil")
        XCTAssertNil(PricingCatalog().pricing(for: cursorBucket.model, source: .cline), "Empty model must be unpriced")
    }

    // MARK: - 2. Roo Code & Kilo Code: history_item, Separate Cache Hit Rate, Nil Cache & Quality Overwrite

    func testRooCodeAndKiloCodeSeparateCacheAccountingAndInPlaceQualityOverwrite() throws {
        let root = try makeTempDir("TokSpeedRooKilo")
        defer { try? FileManager.default.removeItem(at: root) }

        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // Roo Code: history_item.json supplies workspace & modelId; cacheWrites + cacheReads with separateFromInput accounting.
        let rooTask = taskDir(appSupport: appSupport, editorFolder: "Windsurf", config: .roocode, taskID: "roo-42")
        let rooTs1: Int64 = 1_745_100_000_000
        let rooTs2: Int64 = 1_745_100_005_000
        let rooTs3: Int64 = 1_745_100_010_000

        try writeJSON([
            "id": "roo-42",
            "workspace": "/Users/bob/work/backend/",
            "modelId": "claude-opus-4-6"
        ], to: rooTask.appendingPathComponent("history_item.json"))

        // Pass 1: req1 is in-flight streaming (tokensIn only, no tokensOut/cost -> complete=false);
        // req2 is cancelled (complete=false); req3 failed streaming (complete=false).
        try writeJSON([
            [
                "ts": rooTs1,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 200,
                    "cacheReads": 600,
                    "cacheWrites": 200
                ])
            ],
            [
                "ts": rooTs2,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 100,
                    "tokensOut": 25,
                    "cost": 0.002,
                    "cancelReason": "user_cancelled"
                ])
            ],
            [
                "ts": rooTs3,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 150,
                    "tokensOut": 10,
                    "streamingFailedMessage": "stream disconnected"
                ])
            ]
        ], to: rooTask.appendingPathComponent("ui_messages.json"))

        let rooCollector = ClineFamilyUsageCollector(config: .roocode, appSupportRoot: appSupport.path)
        let r1 = rooCollector.collectWithReport(store: store, now: Date())
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 3)

        var rooByScope = Dictionary(uniqueKeysWithValues: store.usageBuckets(query: UsageQuery(sources: [.roocode])).map { ($0.scope, $0) })
        XCTAssertEqual(rooByScope["roocode:windsurf|roo-42|req|\(rooTs1)|0"]?.complete, false)
        XCTAssertEqual(rooByScope["roocode:windsurf|roo-42|req|\(rooTs1)|0"]?.output, 0)
        XCTAssertEqual(rooByScope["roocode:windsurf|roo-42|req|\(rooTs2)|0"]?.complete, false)
        XCTAssertEqual(rooByScope["roocode:windsurf|roo-42|req|\(rooTs3)|0"]?.complete, false)

        // Verify separateFromInput cache hit rate on req1 alone: cached=800, input=200 -> 800 / (200 + 800) = 0.80.
        // req2 and req3 have cachedInput == nil, so SQLite excludes them from cache hit denominator.
        let rooSummaryPass1 = store.usageSummary(query: UsageQuery(sources: [.roocode]))
        XCTAssertEqual(rooSummaryPass1.cacheHitRate ?? -1, 800.0 / 1000.0, accuracy: 0.0001)

        // Pass 2: Roo Code finishes streaming req1 and updates ui_messages.json in place with final tokensOut & cost.
        try writeJSON([
            [
                "ts": rooTs1,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 200,
                    "tokensOut": 450,
                    "cacheReads": 600,
                    "cacheWrites": 200,
                    "cost": 0.031
                ])
            ],
            [
                "ts": rooTs2,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 100,
                    "tokensOut": 25,
                    "cost": 0.002,
                    "cancelReason": "user_cancelled"
                ])
            ],
            [
                "ts": rooTs3,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 150,
                    "tokensOut": 10,
                    "streamingFailedMessage": "stream disconnected"
                ])
            ]
        ], to: rooTask.appendingPathComponent("ui_messages.json"))

        let r2 = rooCollector.collectWithReport(store: store, now: Date().addingTimeInterval(5))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 1, "Only upgraded req1 should update in place")

        let rooBucketsAfter = store.usageBuckets(query: UsageQuery(sources: [.roocode]))
        XCTAssertEqual(rooBucketsAfter.count, 3, "In-place quality overwrite must not duplicate rows")
        rooByScope = Dictionary(uniqueKeysWithValues: rooBucketsAfter.map { ($0.scope, $0) })
        let upgraded = try XCTUnwrap(rooByScope["roocode:windsurf|roo-42|req|\(rooTs1)|0"])
        XCTAssertTrue(upgraded.complete)
        XCTAssertEqual(upgraded.output, 450)
        XCTAssertEqual(upgraded.cachedInput, 800)
        XCTAssertEqual(upgraded.model, "claude-opus-4-6")
        XCTAssertEqual(upgraded.project, "/Users/bob/work/backend")

        // Pass 3: An inferior/partial copy of req1 must NEVER downgrade the completed record.
        let downgradeAttempt = UsageBucket(
            source: .roocode,
            scope: upgraded.scope,
            model: upgraded.model,
            kind: .call,
            start: upgraded.start,
            input: 9_999,
            inputReported: true,
            cachedInput: nil,
            output: 9_999,
            reasoning: 0,
            total: nil,
            complete: false,
            project: upgraded.project
        )
        XCTAssertEqual(store.saveUsage([downgradeAttempt]), 0)
        let afterDowngrade = store.usageBuckets(query: UsageQuery(sources: [.roocode]))
            .first { $0.scope == upgraded.scope }
        XCTAssertEqual(afterDowngrade?.complete, true)
        XCTAssertEqual(afterDowngrade?.output, 450)

        // Kilo Code: missing cacheReads/cacheWrites stays nil; missing tokensIn keeps inputReported == false.
        let kiloTask = taskDir(appSupport: appSupport, editorFolder: "Trae CN", config: .kilocode, taskID: "kilo-9")
        let kiloTs: Int64 = 1_745_200_000_000
        try writeJSON([
            "workspaceRoot": "/Users/carol/projects/kilo-demo",
            "model": "gemini-2.5-pro"
        ], to: kiloTask.appendingPathComponent("history_item.json"))
        try writeJSON([
            [
                "ts": kiloTs,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensOut": 210,
                    "cost": 0.005
                ])
            ]
        ], to: kiloTask.appendingPathComponent("ui_messages.json"))

        let kiloCollector = ClineFamilyUsageCollector(config: .kilocode, appSupportRoot: appSupport.path)
        let k1 = kiloCollector.collectWithReport(store: store, now: Date())
        XCTAssertEqual(k1.usagePhase, .ok)
        XCTAssertEqual(k1.usageRecordsWritten, 1)

        let kiloBuckets = store.usageBuckets(query: UsageQuery(sources: [.kilocode]))
        XCTAssertEqual(kiloBuckets.count, 1)
        let kb = try XCTUnwrap(kiloBuckets.first)
        XCTAssertEqual(kb.scope, "kilocode:trae-cn|kilo-9|req|\(kiloTs)|0")
        XCTAssertEqual(kb.model, "gemini-2.5-pro")
        XCTAssertEqual(kb.project, "/Users/carol/projects/kilo-demo")
        XCTAssertFalse(kb.inputReported)
        XCTAssertEqual(kb.input, 0)
        XCTAssertNil(kb.cachedInput)
        XCTAssertEqual(kb.output, 210)
        XCTAssertTrue(kb.complete)
        XCTAssertNil(store.usageSummary(query: UsageQuery(sources: [.kilocode])).cacheHitRate)
    }

    // MARK: - 3. Stable Scope Under Message Insertion, Idempotency, Oversized >64 MiB Skip & Idle Zero Reads

    func testStableScopeInsertionIdempotencyOversizedSkipAndIdleZeroReads() throws {
        let root = try makeTempDir("TokSpeedClineStability")
        defer { try? FileManager.default.removeItem(at: root) }

        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let task = taskDir(appSupport: appSupport, editorFolder: "Code - Insiders", config: .cline, taskID: "t-stable")
        let sameTs: Int64 = 1_745_300_000_000

        // Two api_req_started sharing the exact same millisecond timestamp.
        let initialMessages: [[String: Any]] = [
            [
                "ts": sameTs,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString(["tokensIn": 400, "tokensOut": 100, "cost": 0.005])
            ],
            [
                "ts": sameTs,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString(["tokensIn": 600, "tokensOut": 150, "cost": 0.008])
            ]
        ]
        try writeJSON(initialMessages, to: task.appendingPathComponent("ui_messages.json"))
        try writeJSON(["modelId": "gpt-5"], to: task.appendingPathComponent("history_item.json"))

        // Also place an oversized task (> 2048 B custom limit) alongside the normal task.
        let hugeTask = taskDir(appSupport: appSupport, editorFolder: "Code - Insiders", config: .cline, taskID: "t-huge")
        try writeJSON([
            [
                "ts": sameTs + 1000,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "request": String(repeating: "X", count: 4096),
                    "tokensIn": 500,
                    "tokensOut": 100,
                    "cost": 0.01
                ])
            ]
        ], to: hugeTask.appendingPathComponent("ui_messages.json"))

        let collector = ClineFamilyUsageCollector(
            config: .cline,
            appSupportRoot: appSupport.path,
            maxJSONFileBytes: 2048
        )
        let now = Date()
        let first = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(first.usagePhase, .ok)
        XCTAssertEqual(first.usageRecordsWritten, 2)
        XCTAssertEqual(collector.tasksReadCount, 1, "Oversized task must be skipped before opening")
        XCTAssertTrue(first.detail?.contains("Skipped 1 oversized") == true)

        let hugeCP = try XCTUnwrap(store.checkpoint(source: "cline", location: hugeTask.path))
        XCTAssertTrue(hugeCP.complete, "Oversized JSON must record complete=true skip checkpoint")

        let scopesBefore = Set(store.usageBuckets(query: UsageQuery(sources: [.cline])).map(\.scope))
        XCTAssertEqual(scopesBefore, [
            "cline:vscode-insiders|t-stable|req|\(sameTs)|0",
            "cline:vscode-insiders|t-stable|req|\(sameTs)|1"
        ])

        // Idle second pass: zero files read, zero rows written, oversized task never retried.
        let idle = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(idle.usagePhase, .ok)
        XCTAssertEqual(idle.usageRecordsWritten, 0)
        XCTAssertEqual(collector.tasksReadCount, 1, "Idle scan must perform zero disk reads")

        // Insert extra non-api_req_started messages before and between the two api_req_started rows.
        // Scopes MUST remain identical and SQLite MUST stay at 2 rows (zero double counting).
        let mutatedMessages: [[String: Any]] = [
            ["ts": sameTs - 50, "type": "say", "say": "task", "text": "Inserted header"],
            ["ts": sameTs, "type": "say", "say": "checkpoint_created", "text": "cp-1"],
            initialMessages[0],
            ["ts": sameTs, "type": "say", "say": "text", "text": "Inserted mid-message"],
            ["ts": sameTs, "type": "ask", "ask": "tool", "text": "Approve write"],
            initialMessages[1]
        ]
        try writeJSON(mutatedMessages, to: task.appendingPathComponent("ui_messages.json"))

        let third = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(third.usagePhase, .ok)
        XCTAssertEqual(third.usageRecordsWritten, 0, "Idempotent rescan after message insertion must write zero new rows")
        XCTAssertEqual(collector.tasksReadCount, 2)

        let bucketsAfter = store.usageBuckets(query: UsageQuery(sources: [.cline]))
        XCTAssertEqual(bucketsAfter.count, 2)
        XCTAssertEqual(Set(bucketsAfter.map(\.scope)), scopesBefore)
    }

    // MARK: - 4. Usage-Only Reader Honesty (Never Fabricates Speed) & Registry Invariants

    func testAllThreeReadersNeverFabricateSpeedAndIdleZeroReads() throws {
        let root = try makeTempDir("TokSpeedClineNoSpeed")
        defer { try? FileManager.default.removeItem(at: root) }

        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let now = Date()

        for config in ClineFamilyConfig.all {
            let descriptor = try XCTUnwrap(SourceRegistry.descriptor(for: config.source))
            XCTAssertNil(descriptor.makeSpeedBackfiller, "\(config.displayName) must never register a speed backfiller")
            XCTAssertEqual(descriptor.cacheAccounting, .separateFromInput)
            XCTAssertEqual(descriptor.reasoningAccounting, .includedInOutput)
            XCTAssertFalse(
                SourceRegistry.makeDefaultSpeedBackfillers().contains { $0.source == config.source },
                "\(config.displayName) must be absent from default speed backfillers"
            )

            let reader = ClineFamilyReader(config: config, appSupportRoot: appSupport.path)
            reader.poll(forceScan: true, now: now)
            let emptySnap = reader.snapshot(now: now)
            XCTAssertNil(emptySnap.summary.last)
            XCTAssertNil(emptySnap.summary.live)
            XCTAssertFalse(emptySnap.summary.active)
            XCTAssertTrue(emptySnap.summary.history.isEmpty)
            XCTAssertTrue(reader.completedSpeedSamples(now: now).isEmpty)
            XCTAssertEqual(emptySnap.diagnostic.status, "No \(config.displayName) tasks yet")
            XCTAssertEqual(emptySnap.diagnostic.sampleCount, 0)
            XCTAssertFalse(reader.hasOnceData)

            // Populate one task with valid token usage.
            let dir = taskDir(appSupport: appSupport, editorFolder: "Code", config: config, taskID: "diag-task")
            try writeJSON([
                [
                    "ts": 1_745_400_000_000,
                    "type": "say",
                    "say": "api_req_started",
                    "text": try jsonString(["tokensIn": 900, "tokensOut": 250, "cost": 0.01])
                ]
            ], to: dir.appendingPathComponent("ui_messages.json"))
            try writeJSON(["modelId": "claude-sonnet-4-20250514"], to: dir.appendingPathComponent("history_item.json"))

            reader.poll(forceScan: true, now: now.addingTimeInterval(2))
            let snap = reader.snapshot(now: now.addingTimeInterval(2))
            XCTAssertEqual(reader.completedSpeedSamples(now: now), [], "\(config.displayName) must never fabricate speed samples")
            XCTAssertNil(snap.summary.last)
            XCTAssertNil(snap.summary.live)
            XCTAssertFalse(snap.summary.active)
            XCTAssertTrue(snap.summary.history.isEmpty)
            XCTAssertNil(snap.inFlightStart)
            XCTAssertEqual(snap.activityDate, .distantPast)
            XCTAssertFalse(snap.hasData)
            XCTAssertEqual(snap.summary.model, "claude-sonnet-4-20250514")
            XCTAssertEqual(snap.diagnostic.status, "Usage only (no timing in logs)")
            XCTAssertEqual(snap.diagnostic.sampleCount, 0)
            XCTAssertTrue(reader.hasOnceData)
            XCTAssertTrue(reader.onceLines(now: now).contains("speed:     unavailable (no timing in logs)"))

            // Idle poll must not re-read unchanged task directory.
            XCTAssertEqual(reader.taskReadCount, 1)
            reader.poll(forceScan: false, now: now.addingTimeInterval(10))
            XCTAssertEqual(reader.taskReadCount, 1, "Idle poll must perform zero disk reads")
        }
    }

    // MARK: - 5. SVG Logos Compliance (ProviderLogo.parsePath Strict Rules)

    func testClineFamilySVGLogosAndLocalization() throws {
        for config in ClineFamilyConfig.all {
            let image = ProviderLogo.image(config.source)
            XCTAssertNotNil(image, "ProviderLogo.image(.\(config.source.rawValue)) must not be nil")
            XCTAssertEqual(image?.isTemplate, true)
        }

        let logosRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Logos")

        for (fileName, expectedViewBox) in [
            ("cline.svg", "0 0 113 113"),
            ("roocode.svg", "0 0 96 96"),
            ("kilocode.svg", "0 0 100 100")
        ] {
            let svg = try String(contentsOf: logosRoot.appendingPathComponent(fileName), encoding: .utf8)
            let parsed = try XCTUnwrap(ProviderLogo.parsePath(svg), "\(fileName) must parse cleanly")
            XCTAssertGreaterThan(parsed.bounds.width, 0)
            XCTAssertGreaterThan(parsed.bounds.height, 0)
            XCTAssertTrue(svg.contains(#"viewBox="\#(expectedViewBox)""#), "\(fileName) must use viewBox \(expectedViewBox)")
            XCTAssertTrue(svg.contains(#"fill="white""#), "\(fileName) must set fill=white")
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
                XCTAssertFalse(d.contains("A") || d.contains("a"), "\(fileName) must not contain arc commands A/a")
            }
        }

        // Verify new M4.1 localization key exists across all 8 languages with exact %@ placeholder.
        let key = "%@ logs do not include response timing. Token usage is tracked in History."
        for language in L10n.languages {
            let table = L10n.table(language)
            let value = try XCTUnwrap(table[key], "Missing key in \(language)")
            XCTAssertTrue(value.contains("%@"), "Placeholder %@ missing in \(language)")
        }
    }

    // MARK: - 6. Strict VS Code Extension Install Detection (Zero False Positives)

    func testClineFamilyInstallDetectionAndResidualLogGuards() throws {
        let fm = FileManager.default
        let root = try makeTempDir("TokSpeedClineInstall")
        defer { try? fm.removeItem(at: root) }

        func write(_ relative: String) throws {
            let url = root.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }

        func detect() -> Set<SourceMode> {
            InstalledTools.detect(
                environment: ["PATH": ""],
                home: root.path,
                systemBinDirectories: [],
                applicationDirectories: [root.appendingPathComponent("Applications").path],
                applicationURL: { _ in nil }
            )
        }

        // Residual globalStorage, ~/.roo, ~/.kilocode, and extension dirs missing package.json MUST NOT trigger detection.
        try write("Library/Application Support/Code/User/globalStorage/saoudrizwan.claude-dev/tasks/t1/ui_messages.json")
        try write("Library/Application Support/Cursor/User/globalStorage/rooveterinaryinc.roo-cline/tasks/t2/ui_messages.json")
        try write("Library/Application Support/Windsurf/User/globalStorage/kilocode.kilo-code/tasks/t3/ui_messages.json")
        try write(".roo/rules/rule.md")
        try write(".kilocode/rules/rule.md")
        // Extension directory without package.json
        try fm.createDirectory(
            at: root.appendingPathComponent(".vscode/extensions/saoudrizwan.claude-dev-3.15.0"),
            withIntermediateDirectories: true
        )
        // Extension directory where package.json is a directory instead of a regular file
        try fm.createDirectory(
            at: root.appendingPathComponent(".cursor/extensions/rooveterinaryinc.roo-cline-3.18.0/package.json"),
            withIntermediateDirectories: true
        )
        // Matching prefix without "-<version>" suffix
        try write(".windsurf/extensions/kilocode.kilo-code/package.json")

        XCTAssertTrue(detect().isEmpty, "Residual storage, dotdirs, and invalid extension folders must return empty set")

        // Valid case-insensitive extension directory with regular package.json across different editor roots.
        try write(".vscode-oss/extensions/SaoudRizwan.claude-dev-3.16.0/package.json")
        XCTAssertEqual(detect(), [.cline])

        try write(".antigravity-ide/extensions/rooveterinaryinc.roo-cline-3.19.0/package.json")
        XCTAssertEqual(detect(), [.cline, .roocode])

        try write(".trae/extensions/kilocode.kilo-code-4.3.1/package.json")
        XCTAssertEqual(detect(), [.cline, .roocode, .kilocode])

        // Verify .positron/extensions and .trae-cn/extensions are also detected cleanly.
        let positronRoot = try makeTempDir("TokSpeedClinePositronInstall")
        defer { try? fm.removeItem(at: positronRoot) }
        let positronPkg = positronRoot.appendingPathComponent(".positron/extensions/saoudrizwan.claude-dev-3.20.0/package.json")
        try fm.createDirectory(at: positronPkg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: positronPkg)
        XCTAssertEqual(
            InstalledTools.detect(
                environment: ["PATH": ""],
                home: positronRoot.path,
                systemBinDirectories: [],
                applicationDirectories: [positronRoot.appendingPathComponent("Applications").path],
                applicationURL: { _ in nil }
            ),
            [.cline]
        )

        let traeCNRoot = try makeTempDir("TokSpeedClineTraeCNInstall")
        defer { try? fm.removeItem(at: traeCNRoot) }
        let traeCNPkg = traeCNRoot.appendingPathComponent(".trae-cn/extensions/rooveterinaryinc.roo-cline-3.21.0/package.json")
        try fm.createDirectory(at: traeCNPkg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: traeCNPkg)
        XCTAssertEqual(
            InstalledTools.detect(
                environment: ["PATH": ""],
                home: traeCNRoot.path,
                systemBinDirectories: [],
                applicationDirectories: [traeCNRoot.appendingPathComponent("Applications").path],
                applicationURL: { _ in nil }
            ),
            [.roocode]
        )
    }

    // MARK: - 7. Env Var Roots, Symlink Deduplication, Retry Upgrade & Oversized Conversation Fallback

    func testEnvVarRootsSymlinkDedupRetryUpgradeAndOversizedConversationHistory() throws {
        let fm = FileManager.default
        let root = try makeTempDir("TokSpeedClineEdgeCases")
        defer { try? fm.removeItem(at: root) }

        // Environment variable root resolution for both direct tasks dir and custom AppSupport root.
        let customTasks = root.appendingPathComponent("custom-cline-tasks", isDirectory: true)
        let envDirect = ClineFamilyParser.defaultTaskRoots(
            for: .cline,
            environment: ["CLINE_TASKS_DIR": customTasks.path],
            userHome: root.path
        )
        XCTAssertEqual(envDirect, [ClineFamilyParser.TaskRoot(editorID: "custom", path: customTasks.path)])

        let customAppSupport = root.appendingPathComponent("CustomSupport", isDirectory: true)
        let envAppSupport = ClineFamilyParser.defaultTaskRoots(
            for: .roocode,
            environment: ["TOKSPEED_VSCODE_APP_SUPPORT_DIR": customAppSupport.path],
            userHome: root.path
        )
        XCTAssertEqual(envAppSupport.count, 9)
        XCTAssertTrue(envAppSupport.contains { $0.editorID == "positron" && $0.path.contains("Positron/User/globalStorage/rooveterinaryinc.roo-cline/tasks") })

        // Task with top-level task_metadata.json fallback, retryStatus upgrade, oversized conversation history,
        // and symlinked duplicate root deduplication.
        let task1 = customTasks.appendingPathComponent("edge-task", isDirectory: true)
        let ts: Int64 = 1_745_500_000_000
        try writeJSON([
            [
                "ts": ts,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 500,
                    "tokensOut": 20,
                    "retryStatus": ["attempt": 1, "maxAttempts": 3]
                ])
            ]
        ], to: task1.appendingPathComponent("ui_messages.json"))
        try writeJSON(["modelId": "claude-sonnet-4-20250514"], to: task1.appendingPathComponent("task_metadata.json"))
        // Oversized api_conversation_history.json (> 2048 B) must NOT fail parsing ui_messages.json.
        try writeJSON([
            [
                "role": "user",
                "content": "<environment_details>\n# Current Working Directory (/Users/demo/huge)\n" + String(repeating: "A", count: 4096) + "\n</environment_details>"
            ]
        ], to: task1.appendingPathComponent("api_conversation_history.json"))

        // Symlink a second root pointing to the same tasks directory -> must deduplicate canonically.
        let symlinkRoot = root.appendingPathComponent("symlink-tasks")
        try fm.createSymbolicLink(at: symlinkRoot, withDestinationURL: customTasks)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = ClineFamilyUsageCollector(
            config: .cline,
            taskRoots: [
                ClineFamilyParser.TaskRoot(editorID: "vscode", path: customTasks.path),
                ClineFamilyParser.TaskRoot(editorID: "cursor", path: symlinkRoot.path)
            ],
            maxJSONFileBytes: 2048
        )

        let r1 = collector.collectWithReport(store: store, now: Date())
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 1, "Symlinked duplicate root must be deduplicated")
        XCTAssertEqual(collector.tasksReadCount, 1)

        var bucket = try XCTUnwrap(store.usageBuckets(query: UsageQuery(sources: [.cline])).first)
        XCTAssertEqual(bucket.model, "claude-sonnet-4-20250514")
        XCTAssertNil(bucket.project, "Oversized api_conversation_history.json should degrade gracefully to nil project")
        XCTAssertFalse(bucket.complete, "Active retryStatus without cost must be marked incomplete")
        XCTAssertEqual(bucket.output, 20)

        // Retry completes with final tokensOut & cost -> upgrades in place to complete=true.
        try writeJSON([
            [
                "ts": ts,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 500,
                    "tokensOut": 310,
                    "cost": 0.011
                ])
            ]
        ], to: task1.appendingPathComponent("ui_messages.json"))

        let r2 = collector.collectWithReport(store: store, now: Date().addingTimeInterval(5))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 1)
        let allBuckets = store.usageBuckets(query: UsageQuery(sources: [.cline]))
        XCTAssertEqual(allBuckets.count, 1)
        bucket = try XCTUnwrap(allBuckets.first)
        XCTAssertTrue(bucket.complete)
        XCTAssertEqual(bucket.output, 310)
    }

    // MARK: - 8. Anti-2x Delayed Model Metadata Backfill & UsageBucket.isValid Alignment

    func testDelayedTaskMetadataModelBackfillDoesNotDoubleCountAndCacheOnlyRowIgnored() throws {
        let root = try makeTempDir("TokSpeedClineDelayedModel")
        defer { try? FileManager.default.removeItem(at: root) }

        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let task = taskDir(appSupport: appSupport, editorFolder: "Code", config: .cline, taskID: "delayed-meta-1")
        let ts1: Int64 = 1_745_600_000_000
        let ts2: Int64 = 1_745_600_005_000

        // Pass 1: ui_messages.json lands before task_metadata.json exists.
        // Also include a cache-only row (tokensIn == 0, tokensOut == 0, cacheReads > 0),
        // which must be skipped to align with UsageBucket.isValid.
        try writeJSON([
            [
                "ts": ts1,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 650,
                    "tokensOut": 180,
                    "cacheReads": 400,
                    "cost": 0.009
                ])
            ],
            [
                "ts": ts2,
                "type": "say",
                "say": "api_req_started",
                "text": try jsonString([
                    "tokensIn": 0,
                    "tokensOut": 0,
                    "cacheReads": 900
                ])
            ]
        ], to: task.appendingPathComponent("ui_messages.json"))

        let reader = ClineFamilyReader(config: .cline, appSupportRoot: appSupport.path)
        reader.poll(forceScan: true, now: Date())
        XCTAssertEqual(reader.latestUsageCallCount, 1, "Cache-only row with 0 input & 0 output must not count as a valid call")

        let collector = ClineFamilyUsageCollector(config: .cline, appSupportRoot: appSupport.path)
        let r1 = collector.collectWithReport(store: store, now: Date())
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 1)

        let pass1Buckets = store.usageBuckets(query: UsageQuery(sources: [.cline]))
        XCTAssertEqual(pass1Buckets.count, 1)
        XCTAssertEqual(pass1Buckets[0].model, "")
        XCTAssertEqual(pass1Buckets[0].input, 650)
        XCTAssertEqual(pass1Buckets[0].output, 180)

        // Pass 2: task_metadata.json lands later with real model_id -> old model="" row must be replaced, never 2x counted.
        try writeJSON([
            "model_usage": [
                ["ts": ts1, "model_id": "claude-sonnet-4-5"]
            ]
        ], to: task.appendingPathComponent("task_metadata.json"))

        let r2 = collector.collectWithReport(store: store, now: Date().addingTimeInterval(5))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 1)

        let pass2Buckets = store.usageBuckets(query: UsageQuery(sources: [.cline]))
        XCTAssertEqual(pass2Buckets.count, 1, "Delayed task_metadata.json model enrichment must replace empty-model row without 2x double counting")
        XCTAssertEqual(pass2Buckets[0].model, "claude-sonnet-4-5")
        XCTAssertEqual(pass2Buckets[0].input, 650)
        XCTAssertEqual(pass2Buckets[0].output, 180)
        let summary = store.usageSummary(query: UsageQuery(sources: [.cline]))
        XCTAssertEqual(summary.input, 650)
        XCTAssertEqual(summary.output, 180)
    }
}
