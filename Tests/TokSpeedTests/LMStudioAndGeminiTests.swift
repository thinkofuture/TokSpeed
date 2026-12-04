import AppKit
import Foundation
@testable import TokSpeedApp
import XCTest

final class LMStudioAndGeminiTests: XCTestCase {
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

    // MARK: - 1. LM Studio Schema Variants & Legacy Cache Compatibility

    func testLMStudioSchemaVariantsAndLegacyCacheDir() throws {
        let root = try makeTempDir("TokSpeedLMStudioSchema")
        defer { try? FileManager.default.removeItem(at: root) }

        let primaryDir = root.appendingPathComponent(".lmstudio/conversations")
        let legacyCacheDir = root.appendingPathComponent(".cache/lm-studio/conversations")

        // Verify default directory discovery and LMSTUDIO_HOME override.
        let defaults = LMStudioParser.defaultDirectories(environment: [:], userHome: root.path)
        XCTAssertEqual(defaults, [primaryDir.path, legacyCacheDir.path])
        let override = LMStudioParser.defaultDirectories(
            environment: ["LMSTUDIO_HOME": root.appendingPathComponent("custom-lms").path],
            userHome: root.path
        )
        XCTAssertEqual(override, [root.appendingPathComponent("custom-lms/conversations").path])

        // 0.3.x multiStep + debugInfoBlock (skipped) + regen multi-version + failed stopReason (skipped)
        let conv1URL = primaryDir.appendingPathComponent("folder-a/chat-01.conversation.json")
        let conv1: [String: Any] = [
            "name": "Multi-step & Regen Chat",
            "createdAt": 1_752_500_000_000,
            "userLastMessagedAt": 1_752_500_010_000,
            "assistantLastMessagedAt": 1_752_500_020_000,
            "lastUsedModel": [
                "identifier": "qwen2.5-coder-32b",
                "indexedModelIdentifier": "lmstudio-community/qwen2.5-coder-32b"
            ],
            "messages": [
                [
                    "versions": [
                        ["role": "user", "content": [["type": "text", "text": "Write Swift"]]]
                    ]
                ],
                [
                    "versions": [
                        // Version 0: multiStep with debugInfoBlock + contentBlock + failed contentBlock
                        [
                            "role": "assistant",
                            "type": "multiStep",
                            "senderInfo": ["senderName": "sender-fallback-model"],
                            "steps": [
                                [
                                    "type": "debugInfoBlock",
                                    "stepIdentifier": "1752500011000-0.111",
                                    "genInfo": [
                                        "identifier": "debug-ignored",
                                        "stats": ["predictedTokensCount": 999, "tokensPerSecond": 99.0]
                                    ]
                                ],
                                [
                                    "type": "contentBlock",
                                    "stepIdentifier": "1752500012000-0.222",
                                    "genInfo": [
                                        "identifier": "qwen2.5-coder-32b",
                                        "stats": [
                                            "promptTokensCount": 500,
                                            "predictedTokensCount": 200,
                                            "totalTokensCount": 700,
                                            "tokensPerSecond": 50.0,
                                            "timeToFirstTokenSec": 0.4,
                                            "totalTimeSec": 4.4,
                                            "stopReason": "eosFound"
                                        ]
                                    ]
                                ],
                                [
                                    "type": "contentBlock",
                                    "stepIdentifier": "1752500013000-0.333",
                                    "genInfo": [
                                        "identifier": "qwen2.5-coder-32b",
                                        "stats": [
                                            "promptTokensCount": 300,
                                            "predictedTokensCount": 0,
                                            "stopReason": "failed"
                                        ]
                                    ]
                                ]
                            ]
                        ],
                        // Version 1 (regenerated version): singleStep with genInfo on version, indexedModelIdentifier fallback
                        [
                            "role": "assistant",
                            "type": "singleStep",
                            "genInfo": [
                                "indexedModelIdentifier": "mlx-community/llama-3.3-70b",
                                "stats": [
                                    "promptTokensCount": 520,
                                    "predictedTokensCount": 180,
                                    "tokensPerSecond": 45.0,
                                    "timeToFirstTokenSec": 0.5,
                                    "stopReason": "eosFound"
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        try writeJSON(conv1, to: conv1URL)

        // Legacy flat genInfo stored in ~/.cache/lm-studio/conversations/*.json (model fallback to senderName / lastUsedModel / "")
        let conv2URL = legacyCacheDir.appendingPathComponent("legacy-flat.json")
        let conv2: [String: Any] = [
            "name": "Legacy Cache Chat",
            "createdAt": 1_752_500_050_000,
            "lastUsedModel": ["identifier": "mistral-nemo"],
            "messages": [
                [
                    "versions": [
                        [
                            "role": "assistant",
                            "senderInfo": ["senderName": "gemma-2-27b"],
                            "genInfo": [
                                "promptTokensCount": 400,
                                "predictedTokensCount": 120,
                                "tokensPerSecond": 60.0,
                                "timeToFirstTokenSec": 0.25
                            ]
                        ],
                        [
                            "role": "assistant",
                            "genInfo": [
                                "promptTokensCount": 300,
                                "predictedTokensCount": 100,
                                "tokensPerSecond": 0.0, // invalid TPS -> must fall back to totalTimeSec
                                "totalTimeSec": 2.0
                            ]
                        ]
                    ]
                ]
            ]
        ]
        try writeJSON(conv2, to: conv2URL)

        // Conversation with missing model metadata must normalize to "" (never "unknown").
        let convNoModelURL = primaryDir.appendingPathComponent("no-model.conversation.json")
        let convNoModel: [String: Any] = [
            "name": "No Model Chat",
            "createdAt": 1_752_500_060_000,
            "messages": [[
                "versions": [[
                    "role": "assistant",
                    "type": "singleStep",
                    "genInfo": [
                        "stats": [
                            "promptTokensCount": 120,
                            "predictedTokensCount": 40,
                            "tokensPerSecond": 40.0
                        ]
                    ]
                ]]
            ]]
        ]
        try writeJSON(convNoModel, to: convNoModelURL)

        // Non-conversation JSON in same directory must be ignored cleanly without error.
        try writeJSON(["theme": "dark"], to: primaryDir.appendingPathComponent("settings.json"))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = LMStudioUsageCollector(directories: [primaryDir.path, legacyCacheDir.path])
        let backfiller = LMStudioSpeedBackfiller(directories: [primaryDir.path, legacyCacheDir.path])
        let now = Date(timeIntervalSince1970: 1_752_500_100)

        let usageReport = collector.collectWithReport(store: store, now: now)
        let speedReport = backfiller.backfill(store: store, now: now)

        XCTAssertEqual(usageReport.usagePhase, .ok)
        XCTAssertEqual(usageReport.usageRecordsWritten, 5)
        XCTAssertEqual(speedReport.speedBackfillPhase, .ok)
        XCTAssertEqual(speedReport.speedSamplesWritten, 5)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.lmstudio]))
        XCTAssertEqual(buckets.count, 5)
        XCTAssertTrue(buckets.allSatisfy { $0.cachedInput == nil }, "LM Studio must honestly keep cachedInput == nil")

        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })
        let stepRec = byScope["lmstudio:folder-a/chat-01:1752500012000-0.222"]
        XCTAssertNotNil(stepRec)
        XCTAssertEqual(stepRec?.model, "qwen2.5-coder-32b")
        XCTAssertEqual(stepRec?.input, 500)
        XCTAssertEqual(stepRec?.output, 200)
        XCTAssertEqual(stepRec?.start.timeIntervalSince1970 ?? 0, 1_752_500_012.0, accuracy: 1e-6)

        let regenRec = byScope["lmstudio:folder-a/chat-01:m1:v1:s0"]
        XCTAssertNotNil(regenRec)
        XCTAssertEqual(regenRec?.model, "mlx-community/llama-3.3-70b")
        XCTAssertEqual(regenRec?.start.timeIntervalSince1970 ?? 0, 1_752_500_000.0, accuracy: 1e-6)

        let senderFallbackRec = byScope["lmstudio:legacy-flat:m0:v0:s0"]
        XCTAssertEqual(senderFallbackRec?.model, "gemma-2-27b")

        let lastUsedFallbackRec = byScope["lmstudio:legacy-flat:m0:v1:s0"]
        XCTAssertEqual(lastUsedFallbackRec?.model, "mistral-nemo")

        let noModelRec = byScope["lmstudio:no-model:m0:v0:s0"]
        XCTAssertEqual(noModelRec?.model, "", "Missing model name must normalize to empty string")
        let speedByID = Dictionary(uniqueKeysWithValues: store.speedSamples(query: SpeedHistoryQuery(sources: [.lmstudio])).map { ($0.sampleID, $0) })
        XCTAssertEqual(speedByID["lmstudio:no-model:m0:v0:s0"]?.model, "")
    }

    // MARK: - 2. LM Studio Deterministic Timestamps (No Drift / No Duplicate on Append)

    func testLMStudioDeterministicTimestampAndNoDuplicateOnAppend() throws {
        let root = try makeTempDir("TokSpeedLMStudioNoDrift")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("conversations")
        let convURL = dir.appendingPathComponent("conv-drift.conversation.json")
        let createdAtMs: Int64 = 1_752_600_000_000

        let initial: [String: Any] = [
            "name": "Drift Guard",
            "createdAt": createdAtMs,
            "assistantLastMessagedAt": createdAtMs + 5_000,
            "messages": [
                [
                    "versions": [
                        [
                            "role": "assistant",
                            "type": "multiStep",
                            "steps": [
                                [
                                    "type": "contentBlock",
                                    "stepIdentifier": "1752600002500-0.91",
                                    "genInfo": [
                                        "identifier": "qwen3-32b",
                                        "stats": [
                                            "promptTokensCount": 200,
                                            "predictedTokensCount": 100,
                                            "tokensPerSecond": 50.0
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                [
                    "versions": [
                        [
                            "role": "assistant",
                            "type": "singleStep",
                            "genInfo": [
                                "identifier": "qwen3-32b",
                                "stats": [
                                    "promptTokensCount": 300,
                                    "predictedTokensCount": 150,
                                    "tokensPerSecond": 75.0
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        try writeJSON(initial, to: convURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_752_600_010)],
            ofItemAtPath: convURL.path
        )

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = LMStudioUsageCollector(directories: [dir.path])
        let backfiller = LMStudioSpeedBackfiller(directories: [dir.path])
        let now1 = Date(timeIntervalSince1970: 1_752_600_020)

        let r1Usage = collector.collectWithReport(store: store, now: now1)
        let r1Speed = backfiller.backfill(store: store, now: now1)
        XCTAssertEqual(r1Usage.usageRecordsWritten, 2)
        XCTAssertEqual(r1Speed.speedSamplesWritten, 2)

        let initialBuckets = store.usageBuckets(query: UsageQuery(sources: [.lmstudio]))
        let initialSamples = store.speedSamples(query: SpeedHistoryQuery(sources: [.lmstudio]))
        XCTAssertEqual(initialBuckets.count, 2)
        XCTAssertEqual(initialSamples.count, 2)

        // Append a new message 1 hour later, mutating BOTH file mtime and assistantLastMessagedAt.
        let updated: [String: Any] = [
            "name": "Drift Guard",
            "createdAt": createdAtMs,
            "assistantLastMessagedAt": createdAtMs + 3_600_000,
            "messages": (initial["messages"] as! [[String: Any]]) + [
                [
                    "versions": [
                        [
                            "role": "assistant",
                            "type": "multiStep",
                            "steps": [
                                [
                                    "type": "contentBlock",
                                    "stepIdentifier": "1752603600000-0.55",
                                    "genInfo": [
                                        "identifier": "qwen3-32b",
                                        "stats": [
                                            "promptTokensCount": 600,
                                            "predictedTokensCount": 240,
                                            "tokensPerSecond": 80.0
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        try writeJSON(updated, to: convURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_752_603_610)],
            ofItemAtPath: convURL.path
        )

        let now2 = Date(timeIntervalSince1970: 1_752_603_620)
        let r2Usage = collector.collectWithReport(store: store, now: now2)
        let r2Speed = backfiller.backfill(store: store, now: now2)
        XCTAssertEqual(r2Usage.usageRecordsWritten, 1, "Only the newly appended message should be written")
        XCTAssertEqual(r2Speed.speedSamplesWritten, 1, "Only the newly appended speed sample should be inserted")

        let allBuckets = store.usageBuckets(query: UsageQuery(sources: [.lmstudio]))
        let allSamples = store.speedSamples(query: SpeedHistoryQuery(sources: [.lmstudio]))
        XCTAssertEqual(allBuckets.count, 3)
        XCTAssertEqual(allSamples.count, 3)

        // Old records retained exact original timestamps (never drifted to mtime or assistantLastMessagedAt).
        let byScope = Dictionary(uniqueKeysWithValues: allBuckets.map { ($0.scope, $0) })
        XCTAssertEqual(byScope["lmstudio:conv-drift:1752600002500-0.91"]?.start.timeIntervalSince1970 ?? 0, 1_752_600_002.5, accuracy: 1e-6)
        XCTAssertEqual(byScope["lmstudio:conv-drift:m1:v0:s0"]?.start.timeIntervalSince1970 ?? 0, 1_752_600_000.0, accuracy: 1e-6)
    }

    // MARK: - 3. LM Studio Speed Basis (.stream / TTFT / .e2e Fallback) & Live == Backfill Equivalence

    func testLMStudioSpeedBasisAndLiveBackfillEquivalence() throws {
        let root = try makeTempDir("TokSpeedLMStudioSpeedEquiv")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("conversations")
        let convURL = dir.appendingPathComponent("speed-cases.conversation.json")
        let conv: [String: Any] = [
            "name": "Speed Cases",
            "createdAt": 1_752_700_000_000,
            "messages": [
                // Case A: tokensPerSecond + timeToFirstTokenSec -> .stream, duration = predicted / tps
                [
                    "versions": [[
                        "role": "assistant",
                        "type": "multiStep",
                        "steps": [[
                            "type": "contentBlock",
                            "stepIdentifier": "1752700001000-0.1",
                            "genInfo": [
                                "identifier": "llama-3.2-3b",
                                "stats": [
                                    "promptTokensCount": 100,
                                    "predictedTokensCount": 250,
                                    "tokensPerSecond": 100.0,
                                    "timeToFirstTokenSec": 0.35
                                ]
                            ]
                        ]]
                    ]]
                ],
                // Case B: no tokensPerSecond, totalTimeSec - ttft >= 0.12 -> .stream
                [
                    "versions": [[
                        "role": "assistant",
                        "type": "multiStep",
                        "steps": [[
                            "type": "contentBlock",
                            "stepIdentifier": "1752700002000-0.2",
                            "genInfo": [
                                "identifier": "llama-3.2-3b",
                                "stats": [
                                    "promptTokensCount": 120,
                                    "predictedTokensCount": 200,
                                    "totalTimeSec": 4.5,
                                    "timeToFirstTokenSec": 0.5
                                ]
                            ]
                        ]]
                    ]]
                ],
                // Case C: no tokensPerSecond, streamSpan < 0.12 -> .e2e fallback
                [
                    "versions": [[
                        "role": "assistant",
                        "type": "multiStep",
                        "steps": [[
                            "type": "contentBlock",
                            "stepIdentifier": "1752700003000-0.3",
                            "genInfo": [
                                "identifier": "llama-3.2-3b",
                                "stats": [
                                    "promptTokensCount": 80,
                                    "predictedTokensCount": 60,
                                    "totalTimeSec": 1.0,
                                    "timeToFirstTokenSec": 0.95
                                ]
                            ]
                        ]]
                    ]]
                ],
                // Case D: no tokensPerSecond, no TTFT -> .e2e fallback
                [
                    "versions": [[
                        "role": "assistant",
                        "type": "multiStep",
                        "steps": [[
                            "type": "contentBlock",
                            "stepIdentifier": "1752700004000-0.4",
                            "genInfo": [
                                "identifier": "llama-3.2-3b",
                                "stats": [
                                    "promptTokensCount": 90,
                                    "predictedTokensCount": 150,
                                    "totalTimeSec": 3.0
                                ]
                            ]
                        ]]
                    ]]
                ]
            ]
        ]
        try writeJSON(conv, to: convURL)

        let now = Date(timeIntervalSince1970: 1_752_700_010)
        let reader = LMStudioReader(directories: [dir.path])
        reader.poll(forceScan: true, now: now)
        let liveSamples = reader.completedSpeedSamples(now: now).sorted { $0.sampleID < $1.sampleID }
        XCTAssertEqual(liveSamples.count, 4)

        let byID = Dictionary(uniqueKeysWithValues: liveSamples.map { ($0.sampleID, $0) })
        // Case A
        let caseA = byID["lmstudio:speed-cases:1752700001000-0.1"]!
        XCTAssertEqual(caseA.basis, .stream)
        XCTAssertEqual(caseA.duration, 2.5, accuracy: 1e-6)
        XCTAssertEqual(caseA.speed, 100.0, accuracy: 1e-6)
        XCTAssertEqual(caseA.firstToken ?? -1, 0.35, accuracy: 1e-6)
        // Case B
        let caseB = byID["lmstudio:speed-cases:1752700002000-0.2"]!
        XCTAssertEqual(caseB.basis, .stream)
        XCTAssertEqual(caseB.duration, 4.0, accuracy: 1e-6)
        XCTAssertEqual(caseB.speed, 50.0, accuracy: 1e-6)
        XCTAssertEqual(caseB.firstToken ?? -1, 0.5, accuracy: 1e-6)
        // Case C
        let caseC = byID["lmstudio:speed-cases:1752700003000-0.3"]!
        XCTAssertEqual(caseC.basis, .e2e)
        XCTAssertEqual(caseC.duration, 1.0, accuracy: 1e-6)
        XCTAssertEqual(caseC.speed, 60.0, accuracy: 1e-6)
        // Case D
        let caseD = byID["lmstudio:speed-cases:1752700004000-0.4"]!
        XCTAssertEqual(caseD.basis, .e2e)
        XCTAssertEqual(caseD.duration, 3.0, accuracy: 1e-6)
        XCTAssertEqual(caseD.speed, 50.0, accuracy: 1e-6)
        XCTAssertNil(caseD.firstToken)

        // Backfill into fresh store produces 100% identical samples & sampleIDs.
        let storeA = HistoryStore(path: root.appendingPathComponent("a.sqlite").path)
        let backfillerA = LMStudioSpeedBackfiller(directories: [dir.path])
        let reportA = backfillerA.backfill(store: storeA, now: now)
        XCTAssertEqual(reportA.speedSamplesWritten, 4)
        let backfilledSamples = storeA.speedSamples(query: SpeedHistoryQuery(sources: [.lmstudio]))
            .sorted { $0.sampleID < $1.sampleID }
        XCTAssertEqual(backfilledSamples, liveSamples)

        // Writing live samples first, then running backfiller inserts 0 duplicates.
        let storeB = HistoryStore(path: root.appendingPathComponent("b.sqlite").path)
        XCTAssertEqual(storeB.saveSpeedSamples(liveSamples), 4)
        let backfillerB = LMStudioSpeedBackfiller(directories: [dir.path])
        let reportB = backfillerB.backfill(store: storeB, now: now)
        XCTAssertEqual(reportB.speedBackfillPhase, .ok)
        XCTAssertEqual(reportB.speedSamplesWritten, 0)
        XCTAssertEqual(storeB.speedSamples(query: SpeedHistoryQuery(sources: [.lmstudio])).count, 4)
    }

    // MARK: - 4. LM Studio Honest Missing Cache & Idle Zero-Read

    func testLMStudioHonestMissingCacheAndIdleZeroRead() throws {
        let root = try makeTempDir("TokSpeedLMStudioIdle")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("conversations")
        let convURL = dir.appendingPathComponent("idle.conversation.json")
        let conv: [String: Any] = [
            "name": "Idle Test",
            "createdAt": 1_752_800_000_000,
            "messages": [[
                "versions": [[
                    "role": "assistant",
                    "type": "singleStep",
                    "genInfo": [
                        "identifier": "qwen2.5-7b",
                        "stats": [
                            "promptTokensCount": 400,
                            "predictedTokensCount": 120,
                            "tokensPerSecond": 60.0
                        ]
                    ]
                ]]
            ]]
        ]
        try writeJSON(conv, to: convURL)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = LMStudioUsageCollector(directories: [dir.path])
        let backfiller = LMStudioSpeedBackfiller(directories: [dir.path])
        let reader = LMStudioReader(directories: [dir.path])
        let now = Date(timeIntervalSince1970: 1_752_800_050)

        // First run reads the file once per component.
        _ = collector.collectWithReport(store: store, now: now)
        _ = backfiller.backfill(store: store, now: now)
        reader.poll(forceScan: true, now: now)
        XCTAssertEqual(collector.filesReadCount, 1)
        XCTAssertEqual(backfiller.filesReadCount, 1)
        XCTAssertEqual(reader.fileReadCount, 1)

        // Honest missing cache detail.
        let summary = store.usageSummary(query: UsageQuery(sources: [.lmstudio]))
        XCTAssertEqual(summary.count, 1)
        XCTAssertEqual(summary.input, 400)
        XCTAssertEqual(summary.output, 120)
        XCTAssertNil(summary.cachedInput)
        XCTAssertNil(summary.cacheHitRate)

        // Second run while idle performs ZERO file reads and ZERO DB writes.
        let r2Usage = collector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        let r2Speed = backfiller.backfill(store: store, now: now.addingTimeInterval(60))
        reader.poll(forceScan: false, now: now.addingTimeInterval(60))

        XCTAssertEqual(r2Usage.usagePhase, .ok)
        XCTAssertEqual(r2Usage.usageRecordsWritten, 0)
        XCTAssertEqual(r2Speed.speedBackfillPhase, .ok)
        XCTAssertEqual(r2Speed.speedSamplesWritten, 0)
        XCTAssertEqual(collector.filesReadCount, 1, "Idle usage collector must do zero redundant reads")
        XCTAssertEqual(backfiller.filesReadCount, 1, "Idle speed backfiller must do zero redundant reads")
        XCTAssertEqual(reader.fileReadCount, 1, "Idle live reader must skip unchanged files")
    }

    // MARK: - 5. LM Studio Live Active Detection, Multi-Session & 60-Point Chart Cap

    func testLMStudioLiveActiveMultiSessionAnd60Cap() throws {
        let root = try makeTempDir("TokSpeedLMStudioLive")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("conversations")
        let now = Date(timeIntervalSince1970: 1_752_900_000)

        // Active conversation with 75 completed records + pending user prompt 10s ago.
        var messages: [[String: Any]] = []
        for idx in 0..<75 {
            let tsMs = Int64((now.timeIntervalSince1970 - Double(80 - idx)) * 1000)
            messages.append([
                "versions": [[
                    "role": "assistant",
                    "type": "multiStep",
                    "steps": [[
                        "type": "contentBlock",
                        "stepIdentifier": "\(tsMs)-0.\(idx)",
                        "genInfo": [
                            "identifier": "qwen3-14b",
                            "stats": [
                                "promptTokensCount": 100,
                                "predictedTokensCount": 50 + idx,
                                "tokensPerSecond": 40.0 + Double(idx % 10)
                            ]
                        ]
                    ]]
                ]]
            ])
        }
        let convActive: [String: Any] = [
            "name": "Active Coding Session",
            "createdAt": Int64((now.timeIntervalSince1970 - 300) * 1000),
            "userLastMessagedAt": Int64((now.timeIntervalSince1970 - 10) * 1000),
            "assistantLastMessagedAt": Int64((now.timeIntervalSince1970 - 15) * 1000),
            "messages": messages
        ]
        try writeJSON(convActive, to: dir.appendingPathComponent("active.conversation.json"))

        // Second recent conversation within 5-minute multi-session window.
        let convRecent: [String: Any] = [
            "name": "Second Recent Chat",
            "createdAt": Int64((now.timeIntervalSince1970 - 120) * 1000),
            "userLastMessagedAt": Int64((now.timeIntervalSince1970 - 110) * 1000),
            "assistantLastMessagedAt": Int64((now.timeIntervalSince1970 - 100) * 1000),
            "messages": [[
                "versions": [[
                    "role": "assistant",
                    "type": "multiStep",
                    "steps": [[
                        "type": "contentBlock",
                        "stepIdentifier": "\(Int64((now.timeIntervalSince1970 - 100) * 1000))-0.1",
                        "genInfo": [
                            "identifier": "llama-3.1-8b",
                            "stats": [
                                "promptTokensCount": 90,
                                "predictedTokensCount": 110,
                                "tokensPerSecond": 85.0
                            ]
                        ]
                    ]]
                ]]
            ]]
        ]
        try writeJSON(convRecent, to: dir.appendingPathComponent("recent.conversation.json"))

        let reader = LMStudioReader(directories: [dir.path])
        reader.poll(forceScan: true, now: now)
        let snap = reader.snapshot(now: now)

        XCTAssertTrue(snap.summary.active)
        XCTAssertNotNil(snap.inFlightStart)
        XCTAssertEqual(snap.inFlightStart!.timeIntervalSince1970, now.timeIntervalSince1970 - 10, accuracy: 0.01)
        XCTAssertEqual(snap.summary.recent.count, SpeedSummary.historyLimit)
        XCTAssertEqual(snap.summary.visibleSessions(now: now).count, 2)
        XCTAssertEqual(snap.diagnostic.status, "active")

        // Stale > 120s without assistant reply must no longer show as active.
        reader.poll(forceScan: false, now: now.addingTimeInterval(200))
        let staleSnap = reader.snapshot(now: now.addingTimeInterval(200))
        XCTAssertFalse(staleSnap.summary.active)
        XCTAssertNil(staleSnap.inFlightStart)
    }

    // MARK: - 6. Gemini CLI Dual Format (.jsonl + legacy .json), Same-ID Dedupe, $rewindTo & logs.json Ignored

    func testGeminiJSONLAndLegacyJSONDeduplicationAndRewindAndLogsIgnored() throws {
        let root = try makeTempDir("TokSpeedGeminiDual")
        defer { try? FileManager.default.removeItem(at: root) }

        let geminiRoot = root.appendingPathComponent(".gemini")
        XCTAssertEqual(
            GeminiParser.defaultRoot(environment: ["GEMINI_CLI_HOME": root.path], userHome: "/ignored"),
            geminiRoot.path
        )

        let chatsDir = geminiRoot.appendingPathComponent("tmp/project-hash-1/chats")
        let jsonlURL = chatsDir.appendingPathComponent("session-2026-05-01T10-00-aaaa.jsonl")

        // New JSONL: metadata + tokenless precursor + initial tokens + tool-call updated tokens + $rewindTo + $set
        let initialRows: [[String: Any]] = [
            [
                "sessionId": "sess-jsonl-1",
                "startTime": "2026-05-01T10:00:00.000Z",
                "lastUpdated": "2026-05-01T10:00:10.000Z",
                "kind": "main"
            ],
            [
                "id": "u1",
                "type": "user",
                "timestamp": "2026-05-01T10:00:01.000Z",
                "content": "Explain Swift concurrency"
            ],
            [
                "id": "m1",
                "type": "gemini",
                "timestamp": "2026-05-01T10:00:02.000Z",
                "model": "gemini-2.5-pro",
                "content": "Streaming..."
                // No tokens field yet -> must be skipped
            ],
            [
                "id": "m1",
                "type": "gemini",
                "timestamp": "2026-05-01T10:00:05.000Z",
                "model": "gemini-2.5-pro",
                "tokens": [
                    "input": 1000,
                    "output": 120,
                    "cached": 400,
                    "thoughts": 80,
                    "tool": 50,
                    "total": 1250
                ]
            ],
            [
                "id": "m1",
                "type": "gemini",
                "timestamp": "2026-05-01T10:00:08.000Z",
                "model": "gemini-2.5-pro",
                "tokens": [
                    "input": 1000,
                    "output": 200,
                    "cached": 400,
                    "thoughts": 150,
                    "tool": 50,
                    "total": 1400
                ]
            ],
            [
                "$rewindTo": "u1"
            ],
            [
                "$set": ["lastUpdated": "2026-05-01T10:01:00.000Z"]
            ]
        ]
        try writeJSONLines(initialRows, to: jsonlURL)

        // Legacy monolithic session-*.json
        let legacyURL = chatsDir.appendingPathComponent("session-2026-04-01T09-00-legacy.json")
        let legacySession: [String: Any] = [
            "sessionId": "sess-legacy-1",
            "startTime": "2026-04-01T09:00:00.000Z",
            "lastUpdated": "2026-04-01T09:05:00.000Z",
            "messages": [
                [
                    "id": "lm0",
                    "type": "user",
                    "timestamp": "2026-04-01T09:00:01.000Z",
                    "content": "Hi"
                ],
                [
                    "id": "lm1",
                    "type": "gemini",
                    "timestamp": "2026-04-01T09:00:04.000Z",
                    "model": "gemini-2.5-flash",
                    "tokens": [
                        "input": 600,
                        "output": 100,
                        "cached": 200,
                        "thoughts": 40,
                        "total": 740
                    ]
                ]
            ]
        ]
        try writeJSON(legacySession, to: legacyURL)

        // Non-session JSON files (logs.json) must be completely ignored.
        try writeJSON(["messages": [["id": "fake", "type": "gemini", "timestamp": "2026-05-01T10:00:00.000Z", "tokens": ["input": 9999, "output": 9999]]]],
                      to: chatsDir.appendingPathComponent("logs.json"))
        try writeJSON(["logs": []], to: geminiRoot.appendingPathComponent("tmp/project-hash-1/logs.json"))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GeminiUsageCollector(root: geminiRoot.path)
        let now = Date(timeIntervalSince1970: 1_777_630_000)

        let report1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(report1.usagePhase, .ok)
        XCTAssertEqual(report1.usageRecordsWritten, 2)
        XCTAssertEqual(collector.filesReadCount, 2)

        let buckets1 = store.usageBuckets(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(buckets1.count, 2)
        let byScope1 = Dictionary(uniqueKeysWithValues: buckets1.map { ($0.scope, $0) })

        let m1 = byScope1["gemini:sess-jsonl-1:m1"]!
        XCTAssertEqual(m1.model, "gemini-2.5-pro")
        XCTAssertEqual(m1.input, 1050) // 1000 input + 50 tool
        XCTAssertEqual(m1.cachedInput, 400)
        XCTAssertEqual(m1.output, 350) // 200 output + 150 thoughts
        XCTAssertEqual(m1.reasoning, 150)
        XCTAssertEqual(m1.effectiveTotal, 1400)

        let lm1 = byScope1["gemini:sess-legacy-1:lm1"]!
        XCTAssertEqual(lm1.model, "gemini-2.5-flash")
        XCTAssertEqual(lm1.input, 600)
        XCTAssertEqual(lm1.cachedInput, 200)
        XCTAssertEqual(lm1.output, 140)
        XCTAssertEqual(lm1.reasoning, 40)
        XCTAssertEqual(lm1.effectiveTotal, 740)

        // Append a richer update line for the SAME id m1 + another $rewindTo in pass 2 -> must upsert in place (still 2 rows!).
        let updatedRows = initialRows + [
            [
                "id": "m1",
                "type": "gemini",
                "timestamp": "2026-05-01T10:00:12.000Z",
                "model": "gemini-2.5-pro",
                "tokens": [
                    "input": 1000,
                    "output": 260,
                    "cached": 400,
                    "thoughts": 180,
                    "tool": 50,
                    "total": 1490
                ]
            ],
            [
                "$rewindTo": "m0"
            ]
        ]
        try writeJSONLines(updatedRows, to: jsonlURL)

        let report2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(report2.usagePhase, .ok)
        let buckets2 = store.usageBuckets(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(buckets2.count, 2, "Appended same-id line must update in place without duplicating")
        let upgraded = buckets2.first { $0.scope == "gemini:sess-jsonl-1:m1" }!
        XCTAssertEqual(upgraded.output, 440) // 260 + 180
        XCTAssertEqual(upgraded.reasoning, 180)
        XCTAssertEqual(upgraded.effectiveTotal, 1490)

        // Idle pass 3: zero additional reads & zero writes.
        let readsBeforeIdle = collector.filesReadCount
        let report3 = collector.collectWithReport(store: store, now: now.addingTimeInterval(90))
        XCTAssertEqual(report3.usagePhase, .ok)
        XCTAssertEqual(report3.usageRecordsWritten, 0)
        XCTAssertEqual(collector.filesReadCount, readsBeforeIdle)
    }

    // MARK: - 7. Gemini Thoughts Normalization Anti-Double-Count & Cache Rate Accounting

    func testGeminiThoughtsNormalizationAndCacheHitRate() throws {
        let root = try makeTempDir("TokSpeedGeminiTokens")
        defer { try? FileManager.default.removeItem(at: root) }

        let chatsDir = root.appendingPathComponent(".gemini/tmp/proj/chats")
        let rows: [[String: Any]] = [
            ["sessionId": "norm-sess", "startTime": "2026-05-02T12:00:00Z"],
            // Case 1: thoughts separate from output (total == input + tool + output + thoughts)
            [
                "id": "t1", "type": "gemini", "timestamp": "2026-05-02T12:00:01Z", "model": "gemini-2.5-pro",
                "tokens": ["input": 1000, "tool": 50, "cached": 420, "output": 200, "thoughts": 150, "total": 1400]
            ],
            // Case 2: total omitted (0) -> thoughts added into output
            [
                "id": "t2", "type": "gemini", "timestamp": "2026-05-02T12:00:02Z", "model": "gemini-2.5-pro",
                "tokens": ["input": 800, "cached": 200, "output": 100, "thoughts": 50]
            ],
            // Case 3: future upstream already includes thoughts inside output (total == input + output) -> DO NOT double-add!
            [
                "id": "t3", "type": "gemini", "timestamp": "2026-05-02T12:00:03Z", "model": "gemini-2.5-pro",
                "tokens": ["input": 1000, "cached": 500, "output": 350, "thoughts": 150, "total": 1350]
            ],
            // Case 4: missing cached field stays nil
            [
                "id": "t4", "type": "gemini", "timestamp": "2026-05-02T12:00:04Z", "model": "gemini-2.5-flash",
                "tokens": ["input": 400, "output": 100]
            ],
            // Case 5: tool tokens without raw input field must still set inputReported = true so effectiveTotal retains tool tokens
            [
                "id": "t5", "type": "gemini", "timestamp": "2026-05-02T12:00:05Z", "model": "gemini-2.5-flash",
                "tokens": ["tool": 80, "output": 120]
            ]
        ]
        try writeJSONLines(rows, to: chatsDir.appendingPathComponent("session-norm.jsonl"))

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GeminiUsageCollector(root: root.appendingPathComponent(".gemini").path)
        _ = collector.collectWithReport(store: store, now: Date())

        let byScope = Dictionary(uniqueKeysWithValues: store.usageBuckets(query: UsageQuery(sources: [.gemini])).map { ($0.scope, $0) })
        XCTAssertEqual(byScope["gemini:norm-sess:t1"]?.output, 350)
        XCTAssertEqual(byScope["gemini:norm-sess:t1"]?.reasoning, 150)
        XCTAssertEqual(byScope["gemini:norm-sess:t1"]?.effectiveTotal, 1400)

        XCTAssertEqual(byScope["gemini:norm-sess:t2"]?.output, 150)
        XCTAssertEqual(byScope["gemini:norm-sess:t2"]?.reasoning, 50)
        XCTAssertEqual(byScope["gemini:norm-sess:t2"]?.effectiveTotal, 950)

        XCTAssertEqual(byScope["gemini:norm-sess:t3"]?.output, 350, "Must not double-add thoughts when output already includes them")
        XCTAssertEqual(byScope["gemini:norm-sess:t3"]?.reasoning, 150)
        XCTAssertEqual(byScope["gemini:norm-sess:t3"]?.effectiveTotal, 1350)

        XCTAssertNil(byScope["gemini:norm-sess:t4"]?.cachedInput)

        let t5 = try XCTUnwrap(byScope["gemini:norm-sess:t5"])
        XCTAssertEqual(t5.input, 80)
        XCTAssertTrue(t5.inputReported, "tool-only tokens must report input so effectiveTotal does not drop tool tokens")
        XCTAssertEqual(t5.output, 120)
        XCTAssertEqual(t5.effectiveTotal, 200)

        // Verify SQL cacheHitRate uses includedInInput: (420 + 200 + 500) / (1050 + 800 + 1000) = 1120 / 2850.
        let summary = store.usageSummary(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(summary.cacheHitRate ?? -1, 1120.0 / 2850.0, accuracy: 0.0001)
        // Verify SQL reasoningRate uses includedInOutput: (150 + 50 + 150) / (350 + 150 + 350 + 100 + 120) = 350 / 1070.
        XCTAssertEqual(summary.reasoningRate ?? -1, 350.0 / 1070.0, accuracy: 0.0001)
    }

    // MARK: - 8. Gemini Oversized Single-Line Stream Skip Without OOM (Single-Chunk & Multi-Chunk)

    func testGeminiOversizedLineStreamSkip() throws {
        let root = try makeTempDir("TokSpeedGeminiOversized")
        defer { try? FileManager.default.removeItem(at: root) }

        let chatsDir = root.appendingPathComponent(".gemini/tmp/proj/chats")
        try FileManager.default.createDirectory(at: chatsDir, withIntermediateDirectories: true)
        let jsonlURL = chatsDir.appendingPathComponent("session-huge.jsonl")

        let header = #"{"sessionId":"huge-sess","startTime":"2026-05-03T08:00:00Z"}"#
        // Valid "type":"gemini" rows with real tokens that exceed maxLineBytes must NEVER be ingested!
        let singleChunkOversizedGemini = #"{"id":"huge-gemini-1","type":"gemini","timestamp":"2026-05-03T08:00:02Z","model":"gemini-2.5-pro","content":""#
            + String(repeating: "A", count: 8_192)
            + #"","tokens":{"input":9999,"output":8888,"total":18887}}"#
        let crossChunkOversizedGemini = #"{"id":"huge-gemini-2","type":"gemini","timestamp":"2026-05-03T08:00:03Z","model":"gemini-2.5-pro","content":""#
            + String(repeating: "B", count: 24_576)
            + #"","tokens":{"input":7777,"output":6666,"total":14443}}"#
        // Oversized line ending mid-chunk right past maxLineBytes (2048 < ~2600 < 3072)
        let boundaryOversizedGemini = #"{"id":"huge-gemini-3","type":"gemini","timestamp":"2026-05-03T08:00:04Z","model":"gemini-2.5-pro","content":""#
            + String(repeating: "C", count: 2_500)
            + #"","tokens":{"input":3333,"output":2222,"total":5555}}"#
        let validMsg = #"{"id":"ok-1","type":"gemini","timestamp":"2026-05-03T08:00:05Z","model":"gemini-2.5-pro","tokens":{"input":500,"output":120,"cached":100,"total":620}}"#
        try ([header, singleChunkOversizedGemini, crossChunkOversizedGemini, boundaryOversizedGemini, validMsg]
            .joined(separator: "\n") + "\n")
            .write(to: jsonlURL, atomically: true, encoding: .utf8)

        // Case 1: Single-chunk read (readChunkBytes == 1 MiB >> file size, maxLineBytes == 2048)
        // Oversized gemini lines inside a single read chunk must be blocked directly before processLine.
        let storeSingle = HistoryStore(path: root.appendingPathComponent("single-chunk.sqlite").path)
        let collectorSingle = GeminiUsageCollector(
            root: root.appendingPathComponent(".gemini").path,
            maxLineBytes: 2048,
            readChunkBytes: 1 << 20
        )
        let reportSingle = collectorSingle.collectWithReport(store: storeSingle, now: Date())
        XCTAssertEqual(reportSingle.usagePhase, .ok)
        XCTAssertEqual(reportSingle.usageRecordsWritten, 1)
        let bucketsSingle = storeSingle.usageBuckets(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(bucketsSingle.count, 1, "Oversized gemini lines within a single read chunk must be skipped")
        XCTAssertEqual(bucketsSingle.first?.scope, "gemini:huge-sess:ok-1")
        XCTAssertEqual(bucketsSingle.first?.input, 500)
        XCTAssertEqual(bucketsSingle.first?.output, 120)

        // Case 2: Multi-chunk read (readChunkBytes == 1024 < maxLineBytes == 2048)
        // Exercises the real cross-chunk `skippingOversized` stream-skip state machine without OOM.
        let storeMulti = HistoryStore(path: root.appendingPathComponent("multi-chunk.sqlite").path)
        let collectorMulti = GeminiUsageCollector(
            root: root.appendingPathComponent(".gemini").path,
            maxLineBytes: 2048,
            readChunkBytes: 1024
        )
        let reportMulti = collectorMulti.collectWithReport(store: storeMulti, now: Date())
        XCTAssertEqual(reportMulti.usagePhase, .ok)
        XCTAssertEqual(reportMulti.usageRecordsWritten, 1)
        let bucketsMulti = storeMulti.usageBuckets(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(bucketsMulti.count, 1, "Cross-chunk oversized gemini lines must be stream-skipped without losing valid tail rows")
        XCTAssertEqual(bucketsMulti.first?.scope, "gemini:huge-sess:ok-1")
        XCTAssertEqual(bucketsMulti.first?.input, 500)
        XCTAssertEqual(bucketsMulti.first?.output, 120)
    }

    // MARK: - 8b. Gemini Same-ID Cross-Scan Model Mutation Must Not Duplicate Rows

    func testGeminiSameIDModelChangeAcrossScansDoesNotDuplicate() throws {
        let root = try makeTempDir("TokSpeedGeminiStableModelPK")
        defer { try? FileManager.default.removeItem(at: root) }

        let chatsDir = root.appendingPathComponent(".gemini/tmp/proj/chats")
        let jsonlURL = chatsDir.appendingPathComponent("session-model-change.jsonl")
        let now = Date(timeIntervalSince1970: 1_777_700_000)

        // Pass 1: initial token-bearing gemini row with missing model ("")
        let pass1Rows: [[String: Any]] = [
            ["sessionId": "pk-sess", "startTime": "2026-05-05T10:00:00Z"],
            [
                "id": "m-change",
                "type": "gemini",
                "timestamp": "2026-05-05T10:00:05Z",
                "tokens": ["input": 1000, "output": 120, "total": 1120]
            ]
        ]
        try writeJSONLines(pass1Rows, to: jsonlURL)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = GeminiUsageCollector(root: root.appendingPathComponent(".gemini").path)

        let r1 = collector.collectWithReport(store: store, now: now)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 1)
        let b1 = store.usageBuckets(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(b1.count, 1)
        XCTAssertEqual(b1[0].model, "")
        XCTAssertEqual(b1[0].output, 120)

        // Pass 2: append richer update for the SAME id that now populates model = "gemini-2.5-pro".
        // The SQLite PK (source, scope, model, bucket_kind, bucket_start) must remain stable so no 2nd row is inserted!
        let pass2Rows = pass1Rows + [
            [
                "id": "m-change",
                "type": "gemini",
                "timestamp": "2026-05-05T10:00:09Z",
                "model": "gemini-2.5-pro",
                "tokens": ["input": 1000, "output": 260, "thoughts": 40, "total": 1300]
            ]
        ]
        try writeJSONLines(pass2Rows, to: jsonlURL)

        let r2 = collector.collectWithReport(store: store, now: now.addingTimeInterval(30))
        XCTAssertEqual(r2.usagePhase, .ok)
        let b2 = store.usageBuckets(query: UsageQuery(sources: [.gemini]))
        XCTAssertEqual(b2.count, 1, "Same message ID must update in place instead of inserting a duplicate row when model changes across scans")
        XCTAssertEqual(b2[0].scope, "gemini:pk-sess:m-change")
        XCTAssertEqual(b2[0].model, "")
        XCTAssertEqual(b2[0].output, 300) // 260 + 40 thoughts
        XCTAssertEqual(b2[0].effectiveTotal, 1300)
    }

    // MARK: - 8c. Oversized Single-File JSON Writes Complete Skip Checkpoint (LM Studio & Gemini Legacy)

    func testLMStudioAndGeminiOversizedJSONFilesCommitCompleteSkipCheckpoint() throws {
        let root = try makeTempDir("TokSpeedOversizedJSONSkip")
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_777_800_000)

        // 1. LM Studio: one oversized conversation JSON (> 2048 B) + one normal conversation JSON
        let lmDir = root.appendingPathComponent("lmstudio")
        let lmHugeURL = lmDir.appendingPathComponent("huge.conversation.json")
        let lmSmallURL = lmDir.appendingPathComponent("small.conversation.json")
        let lmHuge: [String: Any] = [
            "name": String(repeating: "H", count: 4096),
            "createdAt": 1_752_950_000_000,
            "messages": [[
                "versions": [[
                    "role": "assistant",
                    "type": "singleStep",
                    "genInfo": [
                        "identifier": "huge-model",
                        "stats": ["promptTokensCount": 100, "predictedTokensCount": 50, "tokensPerSecond": 50.0]
                    ]
                ]]
            ]]
        ]
        let lmSmall: [String: Any] = [
            "name": "Small Chat",
            "createdAt": 1_752_950_010_000,
            "messages": [[
                "versions": [[
                    "role": "assistant",
                    "type": "singleStep",
                    "genInfo": [
                        "identifier": "small-model",
                        "stats": ["promptTokensCount": 150, "predictedTokensCount": 60, "tokensPerSecond": 60.0]
                    ]
                ]]
            ]]
        ]
        try writeJSON(lmHuge, to: lmHugeURL)
        try writeJSON(lmSmall, to: lmSmallURL)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let lmUsage = LMStudioUsageCollector(directories: [lmDir.path], maxFileBytes: 2048)
        let lmSpeed = LMStudioSpeedBackfiller(directories: [lmDir.path], maxFileBytes: 2048)

        let lmU1 = lmUsage.collectWithReport(store: store, now: now)
        let lmS1 = lmSpeed.backfill(store: store, now: now)
        XCTAssertEqual(lmU1.usagePhase, .ok)
        XCTAssertEqual(lmU1.usageRecordsWritten, 1)
        XCTAssertEqual(lmUsage.filesReadCount, 1, "Oversized LM Studio file must be skipped before reading contents")
        XCTAssertTrue(lmU1.detail?.contains("Skipped 1 oversized") == true)
        XCTAssertEqual(lmS1.speedBackfillPhase, .ok)
        XCTAssertEqual(lmS1.speedSamplesWritten, 1)
        XCTAssertEqual(lmSpeed.filesReadCount, 1, "Oversized LM Studio file must be skipped before reading contents")
        XCTAssertTrue(lmS1.detail?.contains("Skipped 1 oversized") == true)

        let lmUsageCP = try XCTUnwrap(store.checkpoint(source: LMStudioUsageCollector.checkpointSource, location: lmHugeURL.path))
        XCTAssertTrue(lmUsageCP.complete, "Oversized LM Studio file must record complete=true skip checkpoint")
        let lmSpeedCP = try XCTUnwrap(store.checkpoint(source: LMStudioSpeedBackfiller.checkpointSource, location: lmHugeURL.path))
        XCTAssertTrue(lmSpeedCP.complete, "Oversized LM Studio file must record complete=true speed skip checkpoint")

        // Second pass must NOT retry or error on the skipped oversized file.
        let lmU2 = lmUsage.collectWithReport(store: store, now: now.addingTimeInterval(60))
        let lmS2 = lmSpeed.backfill(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(lmU2.usagePhase, .ok)
        XCTAssertEqual(lmU2.usageRecordsWritten, 0)
        XCTAssertEqual(lmUsage.filesReadCount, 1)
        XCTAssertEqual(lmS2.speedBackfillPhase, .ok)
        XCTAssertEqual(lmS2.speedSamplesWritten, 0)
        XCTAssertEqual(lmSpeed.filesReadCount, 1)

        // 2. Gemini CLI legacy monolithic JSON: one oversized (> 2048 B) + one normal
        let geminiChats = root.appendingPathComponent(".gemini/tmp/proj/chats")
        let gemHugeURL = geminiChats.appendingPathComponent("session-huge.json")
        let gemSmallURL = geminiChats.appendingPathComponent("session-small.json")
        let gemHuge: [String: Any] = [
            "sessionId": "gem-huge",
            "startTime": "2026-05-06T09:00:00Z",
            "messages": [[
                "id": "h1",
                "type": "gemini",
                "timestamp": "2026-05-06T09:00:01Z",
                "model": "gemini-2.5-pro",
                "content": String(repeating: "G", count: 4096),
                "tokens": ["input": 500, "output": 100, "total": 600]
            ]]
        ]
        let gemSmall: [String: Any] = [
            "sessionId": "gem-small",
            "startTime": "2026-05-06T09:05:00Z",
            "messages": [[
                "id": "s1",
                "type": "gemini",
                "timestamp": "2026-05-06T09:05:01Z",
                "model": "gemini-2.5-flash",
                "tokens": ["input": 200, "output": 50, "total": 250]
            ]]
        ]
        try writeJSON(gemHuge, to: gemHugeURL)
        try writeJSON(gemSmall, to: gemSmallURL)

        let gemCollector = GeminiUsageCollector(
            root: root.appendingPathComponent(".gemini").path,
            maxJSONFileBytes: 2048
        )
        let gemR1 = gemCollector.collectWithReport(store: store, now: now)
        XCTAssertEqual(gemR1.usagePhase, .ok)
        XCTAssertEqual(gemR1.usageRecordsWritten, 1)
        XCTAssertEqual(gemCollector.filesReadCount, 1, "Oversized Gemini legacy JSON must be skipped before reading")
        XCTAssertTrue(gemR1.detail?.contains("Skipped 1 oversized") == true)
        let gemCP = try XCTUnwrap(store.checkpoint(source: GeminiUsageCollector.checkpointSource, location: gemHugeURL.path))
        XCTAssertTrue(gemCP.complete, "Oversized Gemini legacy JSON must record complete=true skip checkpoint")

        // Second pass must NOT retry or error.
        let gemR2 = gemCollector.collectWithReport(store: store, now: now.addingTimeInterval(60))
        XCTAssertEqual(gemR2.usagePhase, .ok)
        XCTAssertEqual(gemR2.usageRecordsWritten, 0)
        XCTAssertEqual(gemCollector.filesReadCount, 1)
    }

    // MARK: - 9. Gemini Honest No-Speed Boundary

    func testGeminiReaderNeverFabricatesSpeedSamples() throws {
        let root = try makeTempDir("TokSpeedGeminiNoSpeed")
        defer { try? FileManager.default.removeItem(at: root) }

        let geminiRoot = root.appendingPathComponent(".gemini")
        let reader = GeminiReader(root: geminiRoot.path)
        let now = Date()

        // Empty root diagnostic
        reader.poll(forceScan: true, now: now)
        let emptySnap = reader.snapshot(now: now)
        XCTAssertNil(emptySnap.summary.last)
        XCTAssertTrue(reader.completedSpeedSamples(now: now).isEmpty)
        XCTAssertEqual(emptySnap.diagnostic.status, "No Gemini CLI sessions yet")
        XCTAssertEqual(emptySnap.diagnostic.sampleCount, 0)

        // Populate a valid Gemini CLI session
        let chatsDir = geminiRoot.appendingPathComponent("tmp/proj/chats")
        try writeJSONLines([
            ["sessionId": "diag-sess", "startTime": "2026-05-04T09:00:00Z"],
            [
                "id": "g1", "type": "gemini", "timestamp": "2026-05-04T09:00:03Z", "model": "gemini-2.5-pro",
                "tokens": ["input": 1200, "output": 300, "cached": 600, "thoughts": 100, "total": 1600]
            ]
        ], to: chatsDir.appendingPathComponent("session-diag.jsonl"))

        reader.poll(forceScan: true, now: now)
        let snap = reader.snapshot(now: now)
        XCTAssertEqual(reader.completedSpeedSamples(now: now), [], "GeminiReader must never produce fabricated speed samples")
        XCTAssertNil(snap.summary.last)
        XCTAssertNil(snap.summary.live)
        XCTAssertFalse(snap.summary.active)
        XCTAssertTrue(snap.summary.history.isEmpty)
        XCTAssertNil(snap.inFlightStart)
        XCTAssertEqual(snap.activityDate, .distantPast)
        XCTAssertEqual(snap.summary.model, "gemini-2.5-pro")
        XCTAssertEqual(snap.diagnostic.status, "Usage only (no timing in logs)")
        XCTAssertEqual(snap.diagnostic.sampleCount, 0)

        // Idle poll must not re-read unchanged session file.
        XCTAssertEqual(reader.fileReadCount, 1)
        reader.poll(forceScan: false, now: now.addingTimeInterval(5))
        XCTAssertEqual(reader.fileReadCount, 1)

        // Registry honesty check: Gemini CLI registers no speed backfiller.
        XCTAssertNil(SourceRegistry.descriptor(for: .gemini)?.makeSpeedBackfiller)
        XCTAssertFalse(SourceRegistry.makeDefaultSpeedBackfillers().contains { $0.source == .gemini })
    }

    // MARK: - 10. SVG Logos (Template & Parse Constraints)

    func testProviderLogosForLMStudioAndGemini() throws {
        for source in [SourceMode.lmstudio, .gemini] {
            let image = ProviderLogo.image(source)
            XCTAssertNotNil(image, "ProviderLogo.image(.\(source.rawValue)) must not be nil")
            XCTAssertEqual(image?.isTemplate, true, "ProviderLogo.image(.\(source.rawValue)) must be template")
        }

        let logosRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Logos")
        for (fileName, expectedViewBox) in [("lmstudio.svg", "0 0 24 24"), ("gemini.svg", "0 0 100 100")] {
            let svg = try String(contentsOf: logosRoot.appendingPathComponent(fileName), encoding: .utf8)
            let parsed = try XCTUnwrap(ProviderLogo.parsePath(svg), "\(fileName) must parse cleanly with ProviderLogo.parsePath")
            XCTAssertGreaterThan(parsed.bounds.width, 0)
            XCTAssertGreaterThan(parsed.bounds.height, 0)
            XCTAssertTrue(svg.contains(#"viewBox="\#(expectedViewBox)""#), "\(fileName) must use \(expectedViewBox) viewBox")
            XCTAssertTrue(svg.contains(#"fill="white""#), "\(fileName) must use fill=\"white\"")
            XCTAssertFalse(svg.contains("stroke"), "\(fileName) must not use stroke")
            XCTAssertFalse(svg.contains("transform"), "\(fileName) must not use transform")
            XCTAssertFalse(svg.contains("<style"), "\(fileName) must not use <style>")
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
    }

    // MARK: - 11. Install Detection (gemini / lms / LM Studio.app & Leftover Log Guard)

    func testInstallDetectionForGeminiAndLMStudio() throws {
        let fm = FileManager.default
        let root = try makeTempDir("TokSpeedInstallGeminiLMStudio")
        defer { try? fm.removeItem(at: root) }

        func write(_ relative: String, executable: Bool = false) throws {
            let url = root.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url)
            if executable {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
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

        // Leftover ~/.gemini/tmp/, ~/.lmstudio/conversations/, and ~/.cache/lm-studio/conversations/ MUST NOT trigger detection.
        try write(".gemini/tmp/proj/chats/session-1.jsonl")
        try write(".gemini/antigravity/conversation_summaries.db")
        try write(".lmstudio/conversations/chat.conversation.json")
        try write(".cache/lm-studio/conversations/old.conversation.json")
        XCTAssertTrue(detect().isEmpty, "Residual ~/.gemini and ~/.lmstudio logs must never be mistaken for installed tools")

        // gemini CLI executable detection
        try write(".local/bin/gemini", executable: true)
        XCTAssertEqual(detect(), [.gemini])

        // lms CLI under ~/.lmstudio/bin/lms (extraBinSubdirs)
        try write(".lmstudio/bin/lms", executable: true)
        XCTAssertEqual(detect(), [.gemini, .lmstudio])

        // Remove lms CLI -> only gemini remains; then install LM Studio.app
        try fm.removeItem(at: root.appendingPathComponent(".lmstudio/bin/lms"))
        XCTAssertEqual(detect(), [.gemini])

        let appURL = root.appendingPathComponent("Applications/LM Studio.app")
        try write("Applications/LM Studio.app/Contents/MacOS/LM Studio", executable: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleExecutable": "LM Studio",
                "CFBundleIdentifier": "ai.elementlabs.lmstudio",
                "CFBundlePackageType": "APPL"
            ],
            format: .xml,
            options: 0
        )
        try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(detect(), [.gemini, .lmstudio])

        // Move app outside Applications -> Launch Services bundle ID lookup still finds LM Studio.
        let elsewhere = root.appendingPathComponent("CustomApps/LM Studio.app")
        try fm.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: appURL, to: elsewhere)
        XCTAssertFalse(detect().contains(.lmstudio))
        let detectedViaBundle = detect { bundleID in
            bundleID == "ai.elementlabs.lmstudio" ? elsewhere : nil
        }
        XCTAssertTrue(detectedViaBundle.contains(.lmstudio))
    }
}
