import AppKit
import Foundation
@testable import TokSpeedApp
import XCTest

final class PiAndQwenTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeUTF8(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - 1. Pi: Directory discovery, usage accounting, speed parsing, live vs backfill parity

    func testPiHomeEnvResolutionPrecedence() {
        let home = "/Users/tester"
        XCTAssertEqual(
            PiHome.sessionsDir(
                environment: [
                    "PI_CODING_AGENT_SESSION_DIR": "/custom/pi-sessions",
                    "PI_CODING_AGENT_DIR": "/custom/pi-agent"
                ],
                home: home
            ),
            "/custom/pi-sessions"
        )
        XCTAssertEqual(
            PiHome.sessionsDir(
                environment: ["PI_CODING_AGENT_DIR": "/custom/pi-agent"],
                home: home
            ),
            "/custom/pi-agent/sessions"
        )
        XCTAssertEqual(
            PiHome.sessionsDir(environment: [:], home: home),
            "/Users/tester/.pi/agent/sessions"
        )
    }

    func testPiUsageAccountingSpeedParityAndEdgeCases() throws {
        let root = try makeTempDir("tokspeed-pi-core")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("sessions")
        let sessionFile = sessionsDir.appendingPathComponent("--Users-tester-repo--/2026-12-04_abc.jsonl")
        let now = ISO8601DateParser.parse("2026-12-04T10:00:30.000Z")!

        let lines: [String] = [
            // Session header
            #"{"type":"session","id":"pi-sess-001","cwd":"/Users/tester/repo","timestamp":"2026-12-04T10:00:00.000Z"}"#,
            // User prompt
            #"{"type":"message","id":"u1","timestamp":"2026-12-04T10:00:01.000Z","message":{"role":"user","content":"Refactor parser"}}"#,
            // Pending placeholder must be completely skipped (neither usage nor speed)
            #"{"type":"message","id":"a-pending","timestamp":"2026-12-04T10:00:02.000Z","message":{"role":"assistant","stopReason":"pending","model":"claude-sonnet-4","durationMs":1000,"usage":{"input":500,"output":250,"cacheRead":100}}}"#,
            // Standard completed assistant call: responseModel overrides model, cacheRead+cacheWrite+cacheWrite1h, durationMs -> .e2e
            #"{"type":"message","id":"a1","timestamp":"2026-12-04T10:00:05.000Z","message":{"role":"assistant","stopReason":"toolUse","model":"claude-sonnet","responseModel":"claude-sonnet-4-5-20260929","durationMs":2000,"timestamp":1796378403000,"usage":{"input":1000,"output":400,"reasoning":100,"cacheRead":2000,"cacheWrite":500,"cacheWrite1h":500}}}"#,
            // Missing durationMs and missing cache fields: usage counts with cachedInput == nil, NO fabricated speed
            #"{"type":"message","id":"a2","timestamp":"2026-12-04T10:00:08.000Z","message":{"role":"assistant","stopReason":"stop","model":"gpt-5-mini","usage":{"input":600,"output":200}}}"#,
            // Missing entry.timestamp falls back to message.timestamp + durationMs for speed completedAt
            #"{"type":"message","id":"a3","message":{"role":"assistant","stopReason":"stop","model":"claude-sonnet-4","durationMs":2500,"timestamp":1796378410000,"usage":{"input":200,"output":250}}}"#,
            // Auxiliary usage entries (usage, compaction, branch_summary) included in usage, excluded from speed
            #"{"type":"usage","id":"aux-u1","timestamp":"2026-12-04T10:00:14.000Z","model":"claude-haiku-4","usage":{"input":300,"output":50}}"#,
            #"{"type":"compaction","id":"aux-c1","timestamp":"2026-12-04T10:00:15.000Z","model":"claude-haiku-4","usage":{"input":400,"output":80,"cacheRead":100}}"#,
            #"{"type":"branch_summary","id":"aux-b1","timestamp":"2026-12-04T10:00:16.000Z","model":"claude-haiku-4","usage":{"input":150,"output":40}}"#,
            // Zero usage line must be ignored
            #"{"type":"message","id":"a-zero","timestamp":"2026-12-04T10:00:17.000Z","message":{"role":"assistant","stopReason":"stop","model":"gpt-5","durationMs":1000,"usage":{"input":0,"output":0}}}"#,
            // Unrealistic speed (> 50,000 tok/s) must be dropped from speed while still recording usage
            #"{"type":"message","id":"a-spike","timestamp":"2026-12-04T10:00:18.000Z","message":{"role":"assistant","stopReason":"stop","model":"gpt-5","durationMs":1,"usage":{"input":100,"output":100}}}"#,
            // Trailing toolResult < 120s ago marks inFlightStart active
            #"{"type":"message","id":"t1","timestamp":"2026-12-04T10:00:25.000Z","message":{"role":"toolResult","content":"ok"}}"#
        ]
        try writeUTF8(lines.joined(separator: "\n") + "\n", to: sessionFile)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // 1. Usage collector
        let usageCollector = PiUsageCollector(sessionsDir: sessionsDir.path)
        let usageReport = usageCollector.collectWithReport(store: store, now: now)
        XCTAssertEqual(usageReport.usagePhase, .ok)
        XCTAssertEqual(usageReport.usageRecordsWritten, 7) // a1, a2, a3, aux-u1, aux-c1, aux-b1, a-spike
        XCTAssertEqual(usageCollector.filesReadCount, 1)

        // Idle second pass: zero reads, zero writes
        let idleUsageReport = usageCollector.collectWithReport(store: store, now: now.addingTimeInterval(5))
        XCTAssertEqual(idleUsageReport.usagePhase, .ok)
        XCTAssertEqual(idleUsageReport.usageRecordsWritten, 0)
        XCTAssertEqual(usageCollector.filesReadCount, 1)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.pi]))
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })
        XCTAssertNil(byScope["pi:pi-sess-001:a-pending"], "Pending assistant row must be skipped")
        XCTAssertNil(byScope["pi:pi-sess-001:a-zero"], "All-zero row must be skipped")

        let b1 = try XCTUnwrap(byScope["pi:pi-sess-001:a1"])
        XCTAssertEqual(b1.model, "claude-sonnet-4-5-20260929")
        XCTAssertEqual(b1.input, 1000)
        XCTAssertTrue(b1.inputReported)
        XCTAssertEqual(b1.cachedInput, 3000) // 2000 + 500 + 500
        XCTAssertEqual(b1.output, 400)
        XCTAssertEqual(b1.reasoning, 100)

        let b2 = try XCTUnwrap(byScope["pi:pi-sess-001:a2"])
        XCTAssertNil(b2.cachedInput, "Missing cache fields must stay nil, never fabricated as 0")
        XCTAssertEqual(b2.input, 600)
        XCTAssertEqual(b2.output, 200)

        XCTAssertNotNil(byScope["pi:pi-sess-001:aux-u1"])
        XCTAssertNotNil(byScope["pi:pi-sess-001:aux-c1"])
        XCTAssertNotNil(byScope["pi:pi-sess-001:aux-b1"])

        // Verify separateFromInput cache hit rate in SQLite usageSummary for a1 alone
        let a1Summary = store.usageSummary(query: UsageQuery(sources: [.pi], model: "claude-sonnet-4-5-20260929"))
        XCTAssertEqual(a1Summary.input, 1000)
        XCTAssertEqual(a1Summary.cachedInput, 3000)
        XCTAssertEqual(a1Summary.cacheHitRate ?? -1, 3000.0 / 4000.0, accuracy: 0.0001)
        // reasoningAccounting = .includedInOutput -> 100 / 400 = 0.25
        XCTAssertEqual(a1Summary.reasoningRate ?? -1, 100.0 / 400.0, accuracy: 0.0001)

        // 2. Live PiReader vs Historical PiSpeedBackfiller 100% parity
        let liveReader = PiReader(sessionsDir: sessionsDir.path)
        liveReader.poll(forceScan: true, now: now)
        XCTAssertEqual(liveReader.sessionID, "pi-sess-001")
        XCTAssertNotNil(liveReader.inFlightStart, "Trailing toolResult < 120s must mark session active")
        XCTAssertTrue(liveReader.hasOnceData)

        let liveSnap = liveReader.snapshot(now: now)
        XCTAssertTrue(liveSnap.summary.active)
        XCTAssertEqual(liveSnap.diagnostic.status, "active")
        XCTAssertEqual(liveSnap.diagnostic.sampleCount, 2) // a1, a3
        XCTAssertNil(liveSnap.summary.metrics?.firstToken, "Pi has no TTFT")
        XCTAssertFalse(liveReader.onceLines(now: now).isEmpty)

        // Stale window (> 120s) clears inFlightStart
        let staleNow = now.addingTimeInterval(150)
        liveReader.poll(forceScan: false, now: staleNow)
        XCTAssertNil(liveReader.inFlightStart, "toolResult older than 120s must not stay active")

        let liveSamples = liveReader.completedSpeedSamples(now: now)
        XCTAssertEqual(liveSamples.count, 2)
        XCTAssertEqual(liveSamples.map(\.sampleID), ["pi:pi-sess-001:a1", "pi:pi-sess-001:a3"])
        XCTAssertEqual(liveSamples[0].basis, .e2e)
        XCTAssertNil(liveSamples[0].firstToken)
        XCTAssertEqual(liveSamples[0].duration, 2.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[0].speed, 200.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[1].duration, 2.5, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[1].speed, 100.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[1].completedAt.timeIntervalSince1970, 1796378412.5, accuracy: 0.001)

        // Save live samples first, then run backfiller -> idempotent, zero duplicate inserts
        XCTAssertEqual(store.saveSpeedSamples(liveSamples), 2)
        let backfiller = PiSpeedBackfiller(sessionsDir: sessionsDir.path)
        let backfillAfterLive = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(backfillAfterLive.speedBackfillPhase, .ok)
        XCTAssertEqual(backfillAfterLive.speedSamplesWritten, 0, "Backfill after live save must insert 0 duplicates")
        XCTAssertEqual(backfiller.filesReadCount, 1)

        // Idle second backfill run -> zero reads
        let idleBackfill = backfiller.backfill(store: store, now: now.addingTimeInterval(5))
        XCTAssertEqual(idleBackfill.speedBackfillPhase, .ok)
        XCTAssertEqual(idleBackfill.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, 1)

        // Fresh store with backfiller alone must match live samples identically
        let backfillOnlyStore = HistoryStore(path: root.appendingPathComponent("backfill-only.sqlite").path)
        let freshBackfiller = PiSpeedBackfiller(sessionsDir: sessionsDir.path)
        let freshReport = freshBackfiller.backfill(store: backfillOnlyStore, now: now)
        XCTAssertEqual(freshReport.speedSamplesWritten, 2)
        XCTAssertEqual(backfillOnlyStore.speedSamples(query: SpeedHistoryQuery(sources: [.pi])), liveSamples)
    }

    func testPiCross4MiBChunkStateOversizedLineAndUncappedBackfill() throws {
        let root = try makeTempDir("tokspeed-pi-chunk")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionsDir = root.appendingPathComponent("sessions")
        let file = sessionsDir.appendingPathComponent("proj/session-file.jsonl")
        let baseEpoch: TimeInterval = 1_796_378_400
        let fmt = ISO8601DateFormatter.codex

        // Chunk 1: session header + >4.1 MiB padding lines so next entries sit in Chunk 2
        var text = #"{"type":"session","id":"pi-chunk-header-id","cwd":"/tmp/demo","timestamp":"2026-12-04T10:00:00.000Z"}"# + "\n"
        let padPayload = String(repeating: "x", count: 1000)
        let padLine = "{\"type\":\"note\",\"data\":\"\(padPayload)\"}\n"
        text += String(repeating: padLine, count: 4300) // ~4.4 MiB
        // Add an oversized single line (>4.1 MiB) that must be stream-skipped without OOM
        let hugeLine = "{\"type\":\"blob\",\"data\":\"" + String(repeating: "z", count: 4_300_000) + "\"}\n"
        text += hugeLine
        // Append 320 valid calls after the chunk boundary (> live 300 cap)
        for idx in 1...320 {
            let ts = fmt.string(from: Date(timeIntervalSince1970: baseEpoch + Double(idx * 5)))
            text += #"{"type":"message","id":"m\#(idx)","timestamp":"\#(ts)","message":{"role":"assistant","stopReason":"stop","model":"claude-sonnet-4","durationMs":1000,"usage":{"input":100,"output":50}}}"# + "\n"
        }
        try writeUTF8(text, to: file)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = Date(timeIntervalSince1970: baseEpoch + 5000)

        // Usage collector spans multiple 4 MiB chunks and preserves sessionID across chunks
        let usageCollector = PiUsageCollector(sessionsDir: sessionsDir.path)
        for _ in 0..<5 {
            _ = usageCollector.collectWithReport(store: store, now: now)
        }
        let usageBuckets = store.usageBuckets(query: UsageQuery(sources: [.pi]))
        XCTAssertEqual(usageBuckets.count, 320)
        XCTAssertTrue(usageBuckets.allSatisfy { $0.scope.hasPrefix("pi:pi-chunk-header-id:") },
                      "Usage collector must preserve session header ID across >4 MiB chunks and oversized lines")

        // Speed backfiller with forced 4 MiB per-pass budget preserves sessionID & writes all 320 samples (no 300 cap)
        let backfiller = PiSpeedBackfiller(
            sessionsDir: sessionsDir.path,
            maxBytesPerPass: Int64(jsonlMaxChunkBytes)
        )
        for _ in 0..<5 {
            _ = backfiller.backfill(store: store, now: now)
        }
        let speedSamples = store.speedSamples(query: SpeedHistoryQuery(sources: [.pi]))
        XCTAssertEqual(speedSamples.count, 320, "Speed backfiller must not truncate at 300 samples")
        XCTAssertTrue(speedSamples.allSatisfy { $0.sampleID.hasPrefix("pi:pi-chunk-header-id:") },
                      "Speed backfiller must preserve session header ID across chunks")

        let readsAfterComplete = backfiller.filesReadCount
        let idleReport = backfiller.backfill(store: store, now: now.addingTimeInterval(10))
        XCTAssertEqual(idleReport.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, readsAfterComplete, "Idle backfill run must perform zero reads")
    }

    // MARK: - 2. Qwen Code: Anti-2x double counting, stream vs e2e fallback, output normalization, legacy JSON

    func testQwenHomeEnvResolutionAndFileDiscovery() throws {
        let home = "/Users/tester"
        XCTAssertEqual(
            QwenHome.path(
                environment: ["QWEN_HOME": "/custom/qwen-home", "QWEN_RUNTIME_DIR": "/custom/qwen-rt"],
                home: home
            ),
            "/custom/qwen-home"
        )
        XCTAssertEqual(
            QwenHome.path(environment: ["QWEN_RUNTIME_DIR": "/custom/qwen-rt"], home: home),
            "/custom/qwen-rt"
        )
        XCTAssertEqual(QwenHome.path(environment: [:], home: home), "/Users/tester/.qwen")

        let root = try makeTempDir("tokspeed-qwen-discovery")
        defer { try? FileManager.default.removeItem(at: root) }

        let active = root.appendingPathComponent("projects/proj-a/chats/s1.jsonl")
        let archived = root.appendingPathComponent("projects/proj-a/chats/archive/s2.jsonl")
        let sidecar = root.appendingPathComponent("projects/proj-a/chats/s1.runtime.json")
        let nonChat = root.appendingPathComponent("projects/proj-a/memory/notes.jsonl")
        let legacy = root.appendingPathComponent("tmp/proj-old/chats/session-2026-12-01.json")
        let nonLegacy = root.appendingPathComponent("tmp/proj-old/chats/other.json")

        for url in [active, archived, sidecar, nonChat, legacy, nonLegacy] {
            try writeUTF8("{}", to: url)
        }

        let foundJSONL = Set(QwenHome.jsonlSessionFiles(in: root.path))
        XCTAssertEqual(foundJSONL, Set([active.path, archived.path]))

        let foundLegacy = Set(QwenHome.legacySessionFiles(in: root.path))
        XCTAssertEqual(foundLegacy, Set([legacy.path]))
    }

    func testQwenOutputTokenNormalizationAcrossAuthTypes() {
        // 1. OpenAI / qwen-oauth with total: rawOutput already includes thoughts -> derived == rawOutput
        XCTAssertEqual(
            QwenSessionParser.normalizeOutputTokens(
                input: 1000, rawOutput: 500, thoughts: 200, total: 1500, authType: "qwen-oauth"
            ),
            500
        )
        // 2. Gemini with total: rawOutput excludes thoughts, total includes thoughts -> derived == rawOutput + thoughts
        XCTAssertEqual(
            QwenSessionParser.normalizeOutputTokens(
                input: 1000, rawOutput: 300, thoughts: 200, total: 1500, authType: "gemini-api-key"
            ),
            500
        )
        // 3. Gemini without total: adds thoughts to rawOutput
        XCTAssertEqual(
            QwenSessionParser.normalizeOutputTokens(
                input: 1000, rawOutput: 300, thoughts: 200, total: nil, authType: "vertex-ai"
            ),
            500
        )
        // 4. OpenAI / qwen-subscription without total: preserves rawOutput (already inclusive)
        XCTAssertEqual(
            QwenSessionParser.normalizeOutputTokens(
                input: 1000, rawOutput: 500, thoughts: 200, total: nil, authType: "qwen-subscription"
            ),
            500
        )
        // 5. Out-of-range total falls back cleanly to authType rule
        XCTAssertEqual(
            QwenSessionParser.normalizeOutputTokens(
                input: 1000, rawOutput: 300, thoughts: 200, total: 9999, authType: "gemini"
            ),
            500
        )
        XCTAssertEqual(
            QwenSessionParser.normalizeOutputTokens(
                input: 1000, rawOutput: 500, thoughts: 200, total: 9999, authType: "openai"
            ),
            500
        )
    }

    func testQwenAntiDoubleCountStreamAndE2EFallbackAndLegacySupport() throws {
        let root = try makeTempDir("tokspeed-qwen-core")
        defer { try? FileManager.default.removeItem(at: root) }

        let chatFile = root.appendingPathComponent("projects/my-repo/chats/sess-q1.jsonl")
        let sidecarFile = root.appendingPathComponent("projects/my-repo/chats/sess-q1.runtime.json")
        let legacyFile = root.appendingPathComponent("tmp/old-proj/chats/session-legacy-1.json")
        let now = ISO8601DateParser.parse("2026-12-04T11:00:30.000Z")!

        // Paired assistant + ui_telemetry rows for the SAME calls (must NOT 2x double count usage!)
        let jsonlLines: [String] = [
            #"{"type":"user","uuid":"u1","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:00.000Z","message":{"parts":[{"text":"Fix race condition"}]}}"#,
            // Call 1 (OpenAI/qwen-oauth): assistant usageMetadata + ui_telemetry with generation_ms >= 120 -> .stream + TTFT
            #"{"type":"assistant","uuid":"a1","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:04.000Z","model":"qwen3-coder-plus","authType":"qwen-oauth","usageMetadata":{"promptTokenCount":1000,"candidatesTokenCount":400,"cachedContentTokenCount":400,"thoughtsTokenCount":100,"totalTokenCount":1400}}"#,
            #"{"type":"system","subtype":"ui_telemetry","uuid":"tel-1","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:04.100Z","systemPayload":{"uiEvent":{"event.name":"qwen-code.api_response","event.timestamp":"2026-12-04T11:00:04.050Z","response_id":"resp-1","model":"qwen3-coder-plus","auth_type":"qwen-oauth","duration_ms":3000,"ttft_ms":500,"generation_ms":2000,"input_token_count":1000,"output_token_count":400,"thoughts_token_count":100,"total_token_count":1400}}}"#,
            // Permission classifier telemetry MUST be completely skipped
            #"{"type":"system","subtype":"ui_telemetry","uuid":"tel-perm","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:05.000Z","systemPayload":{"uiEvent":{"event.name":"qwen-code.api_response","response_id":"resp-perm","permission_classifier":true,"model":"qwen3-coder-flash","duration_ms":400,"ttft_ms":100,"generation_ms":300,"input_token_count":500,"output_token_count":50}}}"#,
            // Call 2 (Gemini auth, single chunk generation_ms == 0): must degrade honestly to .e2e + TTFT, and normalize output = 150 + 50 = 200
            #"{"type":"assistant","uuid":"a2","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:10.000Z","model":"gemini-2.5-pro","authType":"gemini-api-key","usageMetadata":{"promptTokenCount":800,"candidatesTokenCount":150,"thoughtsTokenCount":50,"totalTokenCount":1000}}"#,
            #"{"type":"system","subtype":"ui_telemetry","uuid":"tel-2","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:10.050Z","systemPayload":{"uiEvent":{"event.name":"api_response","model":"gemini-2.5-pro","auth_type":"gemini-api-key","duration_ms":2000,"ttft_ms":600,"generation_ms":0,"input_token_count":800,"output_token_count":150,"thoughts_token_count":50}}}"#,
            // Trailing user message < 120s marks session active
            #"{"type":"user","uuid":"u2","sessionId":"qwen-s1","timestamp":"2026-12-04T11:00:25.000Z","message":{"parts":[{"text":"Add tests"}]}}"#
        ]
        try writeUTF8(jsonlLines.joined(separator: "\n") + "\n", to: chatFile)
        try writeUTF8(#"{"pid":12345,"status":"running"}"#, to: sidecarFile)

        // Legacy Gemini-fork monolithic session JSON
        let legacyJSON = """
        {
          "sessionId": "legacy-sess-1",
          "startTime": "2026-12-03T09:00:00.000Z",
          "lastUpdated": "2026-12-03T09:05:00.000Z",
          "messages": [
            {"id": "u0", "type": "user", "content": "Hello"},
            {
              "id": "g1",
              "type": "gemini",
              "model": "qwen3-coder",
              "timestamp": "2026-12-03T09:01:00.000Z",
              "tokens": {"input": 500, "output": 120, "cached": 100, "thoughts": 30, "total": 650}
            }
          ]
        }
        """
        try writeUTF8(legacyJSON, to: legacyFile)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // 1. Usage collector: anti-2x assertion + legacy compatibility
        let usageCollector = QwenUsageCollector(home: root.path)
        let usageReport = usageCollector.collectWithReport(store: store, now: now)
        XCTAssertEqual(usageReport.usagePhase, .ok)
        XCTAssertEqual(usageReport.usageRecordsWritten, 3, "Expected exactly 2 JSONL assistant records + 1 legacy record (NO 2x from ui_telemetry!)")
        XCTAssertEqual(usageCollector.filesReadCount, 2)

        // Idle second run: zero reads, zero writes (both JSONL and legacy LocalFileStamp)
        let idleUsage = usageCollector.collectWithReport(store: store, now: now.addingTimeInterval(5))
        XCTAssertEqual(idleUsage.usagePhase, .ok)
        XCTAssertEqual(idleUsage.usageRecordsWritten, 0)
        XCTAssertEqual(usageCollector.filesReadCount, 2)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.qwen]))
        XCTAssertEqual(buckets.count, 3)
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })

        let q1 = try XCTUnwrap(byScope["qwen:qwen-s1:a1"])
        XCTAssertEqual(q1.input, 1000)
        XCTAssertEqual(q1.cachedInput, 400)
        XCTAssertEqual(q1.output, 400)
        XCTAssertEqual(q1.reasoning, 100)

        let q2 = try XCTUnwrap(byScope["qwen:qwen-s1:a2"])
        XCTAssertEqual(q2.input, 800)
        XCTAssertNil(q2.cachedInput, "Missing cachedContentTokenCount must stay nil")
        XCTAssertEqual(q2.output, 200) // normalized 150 + 50
        XCTAssertEqual(q2.reasoning, 50)

        let leg = try XCTUnwrap(byScope["qwen:legacy-sess-1:g1"])
        XCTAssertEqual(leg.input, 500)
        XCTAssertEqual(leg.cachedInput, 100)
        XCTAssertEqual(leg.output, 150) // normalized 120 + 30
        XCTAssertEqual(leg.reasoning, 30)

        // Verify includedInInput cache hit rate in SQLite usageSummary for q1
        let q1Summary = store.usageSummary(query: UsageQuery(sources: [.qwen], model: "qwen3-coder-plus"))
        XCTAssertEqual(q1Summary.count, 1, "Anti-2x: qwen3-coder-plus must have exactly 1 call, not 2")
        XCTAssertEqual(q1Summary.input, 1000)
        XCTAssertEqual(q1Summary.output, 400)
        XCTAssertEqual(q1Summary.cacheHitRate ?? -1, 400.0 / 1000.0, accuracy: 0.0001)

        // 2. Live QwenReader vs Historical QwenSpeedBackfiller 100% parity
        let liveReader = QwenReader(home: root.path)
        liveReader.poll(forceScan: true, now: now)
        XCTAssertEqual(liveReader.sessionID, "qwen-s1")
        XCTAssertNotNil(liveReader.inFlightStart, "Trailing user message < 120s must mark session active")
        XCTAssertTrue(liveReader.hasOnceData)
        XCTAssertFalse(liveReader.onceLines(now: now).isEmpty)

        let snap = liveReader.snapshot(now: now)
        XCTAssertTrue(snap.summary.active)
        XCTAssertEqual(snap.diagnostic.sampleCount, 2) // resp-1 (.stream) and tel-2 (.e2e fallback)
        XCTAssertEqual(snap.summary.metrics?.firstToken ?? -1, 0.6, accuracy: 0.0001)

        let liveSamples = liveReader.completedSpeedSamples(now: now)
        XCTAssertEqual(liveSamples.count, 2)
        // Call 1 uses response_id, basis == .stream, duration == 2.0s, speed == 200 tok/s, TTFT == 0.5s
        XCTAssertEqual(liveSamples[0].sampleID, "qwen:qwen-s1:resp-1")
        XCTAssertEqual(liveSamples[0].basis, .stream)
        XCTAssertEqual(liveSamples[0].duration, 2.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[0].speed, 200.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[0].firstToken ?? -1, 0.5, accuracy: 0.0001)

        // Call 2 has no response_id -> falls back to uuid "tel-2"; generation_ms == 0 -> degrades to .e2e
        XCTAssertEqual(liveSamples[1].sampleID, "qwen:qwen-s1:tel-2")
        XCTAssertEqual(liveSamples[1].basis, .e2e)
        XCTAssertEqual(liveSamples[1].output, 200) // Gemini auth_type adds thoughts (150 + 50)
        XCTAssertEqual(liveSamples[1].duration, 2.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[1].speed, 100.0, accuracy: 0.0001)
        XCTAssertEqual(liveSamples[1].firstToken ?? -1, 0.6, accuracy: 0.0001)

        // Stale > 120s clears inFlightStart
        liveReader.poll(forceScan: false, now: now.addingTimeInterval(150))
        XCTAssertNil(liveReader.inFlightStart)

        // Save live samples first, then backfill -> idempotent 0 duplicates
        XCTAssertEqual(store.saveSpeedSamples(liveSamples), 2)
        let backfiller = QwenSpeedBackfiller(home: root.path)
        let backfillAfterLive = backfiller.backfill(store: store, now: now)
        XCTAssertEqual(backfillAfterLive.speedBackfillPhase, .ok)
        XCTAssertEqual(backfillAfterLive.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, 1)

        // Idle second backfill run -> zero reads
        let idleBackfill = backfiller.backfill(store: store, now: now.addingTimeInterval(5))
        XCTAssertEqual(idleBackfill.speedBackfillPhase, .ok)
        XCTAssertEqual(idleBackfill.speedSamplesWritten, 0)
        XCTAssertEqual(backfiller.filesReadCount, 1)

        // Fresh backfill-only store matches live samples identically
        let backfillOnlyStore = HistoryStore(path: root.appendingPathComponent("qwen-backfill.sqlite").path)
        let freshBackfiller = QwenSpeedBackfiller(home: root.path)
        let freshReport = freshBackfiller.backfill(store: backfillOnlyStore, now: now)
        XCTAssertEqual(freshReport.speedSamplesWritten, 2)
        XCTAssertEqual(backfillOnlyStore.speedSamples(query: SpeedHistoryQuery(sources: [.qwen])), liveSamples)
    }

    func testQwenCross4MiBChunkPreservesSessionIDAndSkipsOversizedLine() throws {
        let root = try makeTempDir("tokspeed-qwen-chunk")
        defer { try? FileManager.default.removeItem(at: root) }

        let chatFile = root.appendingPathComponent("projects/big/chats/archive/fallback-name.jsonl")
        var text = #"{"type":"user","uuid":"u0","sessionId":"qwen-chunk-sid","timestamp":"2026-12-04T12:00:00.000Z","message":{"parts":[{"text":"Start"}]}}"# + "\n"
        let padLine = "{\"type\":\"note\",\"data\":\"" + String(repeating: "p", count: 1000) + "\"}\n"
        text += String(repeating: padLine, count: 4300) // > 4 MiB
        // Oversized single line (> 4 MiB)
        text += "{\"type\":\"blob\",\"data\":\"" + String(repeating: "q", count: 4_300_000) + "\"}\n"
        // Post-chunk lines omitting sessionId must inherit qwen-chunk-sid from saved checkpoint state
        text += #"{"type":"assistant","uuid":"a-post","timestamp":"2026-12-04T12:01:00.000Z","model":"qwen3-coder","usageMetadata":{"promptTokenCount":200,"candidatesTokenCount":100}}"# + "\n"
        text += #"{"type":"system","subtype":"ui_telemetry","uuid":"t-post","timestamp":"2026-12-04T12:01:00.100Z","systemPayload":{"uiEvent":{"event.name":"qwen-code.api_response","response_id":"resp-post","model":"qwen3-coder","duration_ms":1500,"ttft_ms":300,"generation_ms":1000,"input_token_count":200,"output_token_count":100}}}"# + "\n"
        try writeUTF8(text, to: chatFile)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let now = ISO8601DateParser.parse("2026-12-04T12:02:00.000Z")!

        let usageCollector = QwenUsageCollector(home: root.path)
        for _ in 0..<5 {
            _ = usageCollector.collectWithReport(store: store, now: now)
        }
        let buckets = store.usageBuckets(query: UsageQuery(sources: [.qwen]))
        XCTAssertEqual(buckets.count, 1)
        XCTAssertEqual(buckets[0].scope, "qwen:qwen-chunk-sid:a-post")

        let backfiller = QwenSpeedBackfiller(home: root.path, maxBytesPerPass: Int64(jsonlMaxChunkBytes))
        for _ in 0..<5 {
            _ = backfiller.backfill(store: store, now: now)
        }
        let samples = store.speedSamples(query: SpeedHistoryQuery(sources: [.qwen]))
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].sampleID, "qwen:qwen-chunk-sid:resp-post")
        XCTAssertEqual(samples[0].basis, .stream)
    }

    func testQwenLegacyDeterministicTimestampNoDriftToolTokensAndEmptyModel() throws {
        let root = try makeTempDir("tokspeed-qwen-legacy-nodrift")
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyFile = root.appendingPathComponent("tmp/proj-a/chats/session-nodrift.json")
        let noTimeFile = root.appendingPathComponent("tmp/proj-a/chats/session-notime.json")
        let startTime = ISO8601DateParser.parse("2026-12-01T08:00:00.000Z")!

        // File 1: message missing timestamp falls back to immutable startTime (never lastUpdated / mtime),
        // optional tool tokens fold into input, and missing model normalizes to "".
        let initialJSON = """
        {
          "sessionId": "legacy-nodrift",
          "startTime": "2026-12-01T08:00:00.000Z",
          "lastUpdated": "2026-12-01T08:05:00.000Z",
          "messages": [
            {
              "id": "g-no-ts",
              "type": "gemini",
              "model": "qwen3-coder",
              "tokens": {"input": 300, "tool": 40, "output": 100, "thoughts": 20, "total": 460}
            },
            {
              "id": "g-tool-only",
              "type": "assistant",
              "timestamp": "2026-12-01T08:02:00.000Z",
              "tokens": {"tool": 60, "output": 80}
            }
          ]
        }
        """
        try writeUTF8(initialJSON, to: legacyFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_112_300)],
            ofItemAtPath: legacyFile.path
        )

        // File 2: missing BOTH msg.timestamp and root.startTime (only mutable lastUpdated + file mtime) -> must be skipped safely!
        let noTimeJSON = """
        {
          "sessionId": "legacy-notime",
          "lastUpdated": "2026-12-01T09:00:00.000Z",
          "messages": [
            {
              "id": "g-skip",
              "type": "gemini",
              "model": "qwen3-coder",
              "tokens": {"input": 500, "output": 100}
            }
          ]
        }
        """
        try writeUTF8(noTimeJSON, to: noTimeFile)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = QwenUsageCollector(home: root.path)
        let now1 = Date(timeIntervalSince1970: 1_796_113_000)

        let r1 = collector.collectWithReport(store: store, now: now1)
        XCTAssertEqual(r1.usagePhase, .ok)
        XCTAssertEqual(r1.usageRecordsWritten, 2, "Only messages with deterministic timestamp or startTime should be ingested")

        let buckets1 = store.usageBuckets(query: UsageQuery(sources: [.qwen]))
        let byScope1 = Dictionary(uniqueKeysWithValues: buckets1.map { ($0.scope, $0) })
        let noTS = try XCTUnwrap(byScope1["qwen:legacy-nodrift:g-no-ts"])
        XCTAssertEqual(noTS.start.timeIntervalSince1970, startTime.timeIntervalSince1970, accuracy: 1e-6)
        XCTAssertEqual(noTS.input, 340) // 300 input + 40 tool
        XCTAssertTrue(noTS.inputReported)
        XCTAssertEqual(noTS.output, 120) // 100 output + 20 thoughts

        let toolOnly = try XCTUnwrap(byScope1["qwen:legacy-nodrift:g-tool-only"])
        XCTAssertEqual(toolOnly.input, 60)
        XCTAssertTrue(toolOnly.inputReported)
        XCTAssertEqual(toolOnly.output, 80)
        XCTAssertEqual(toolOnly.effectiveTotal, 140)
        XCTAssertEqual(toolOnly.model, "", "Missing model must normalize to empty string")
        XCTAssertNil(byScope1["qwen:legacy-notime:g-skip"], "Messages lacking both timestamp and startTime must be skipped")

        // Mutate BOTH lastUpdated and file mtime, and append a new message -> rescan must NOT duplicate g-no-ts!
        let updatedJSON = """
        {
          "sessionId": "legacy-nodrift",
          "startTime": "2026-12-01T08:00:00.000Z",
          "lastUpdated": "2026-12-01T10:30:00.000Z",
          "messages": [
            {
              "id": "g-no-ts",
              "type": "gemini",
              "model": "qwen3-coder",
              "tokens": {"input": 300, "tool": 40, "output": 100, "thoughts": 20, "total": 460}
            },
            {
              "id": "g-tool-only",
              "type": "assistant",
              "timestamp": "2026-12-01T08:02:00.000Z",
              "tokens": {"tool": 60, "output": 80}
            },
            {
              "id": "g-appended",
              "type": "gemini",
              "timestamp": "2026-12-01T10:29:00.000Z",
              "model": "qwen3-coder",
              "tokens": {"input": 200, "output": 50}
            }
          ]
        }
        """
        try writeUTF8(updatedJSON, to: legacyFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_796_121_000)],
            ofItemAtPath: legacyFile.path
        )

        let r2 = collector.collectWithReport(store: store, now: now1.addingTimeInterval(7200))
        XCTAssertEqual(r2.usagePhase, .ok)
        XCTAssertEqual(r2.usageRecordsWritten, 1, "Only the newly appended message should be written")

        let buckets2 = store.usageBuckets(query: UsageQuery(sources: [.qwen]))
        XCTAssertEqual(buckets2.count, 3, "Changing lastUpdated and file mtime must not duplicate legacy messages")
        let noTSAfter = try XCTUnwrap(buckets2.first { $0.scope == "qwen:legacy-nodrift:g-no-ts" })
        XCTAssertEqual(noTSAfter.start.timeIntervalSince1970, startTime.timeIntervalSince1970, accuracy: 1e-6)
    }

    func testPiAuxiliaryDetailsModelFallbackAndEmptyModelNormalization() throws {
        let piParser = PiSessionParser(path: "/tmp/s1.jsonl")
        let compactionLine = Data(#"{"type":"compaction","id":"c-details","timestamp":"2026-12-04T10:00:01.000Z","details":{"responseModel":"claude-haiku-4-5","model":"claude-haiku-4","usage":{"input":200,"output":40}}}"#.utf8)
        let branchLine = Data(#"{"type":"branch_summary","id":"b-details","timestamp":"2026-12-04T10:00:02.000Z","details":{"model":"claude-sonnet-4","usage":{"input":180,"output":30}}}"#.utf8)
        let missingModelAssistant = Data(#"{"type":"message","id":"a-nomodel","timestamp":"2026-12-04T10:00:03.000Z","message":{"role":"assistant","stopReason":"stop","durationMs":1000,"usage":{"input":100,"output":50}}}"#.utf8)
        let missingModelAux = Data(#"{"type":"usage","id":"u-nomodel","timestamp":"2026-12-04T10:00:04.000Z","usage":{"input":90,"output":20}}"#.utf8)

        XCTAssertEqual(piParser.parseUsage(compactionLine)?.model, "claude-haiku-4-5")
        XCTAssertEqual(piParser.parseUsage(branchLine)?.model, "claude-sonnet-4")
        XCTAssertEqual(piParser.parseUsage(missingModelAssistant)?.model, "")
        XCTAssertEqual(piParser.parseSpeedHistory(missingModelAssistant)?.model, "")
        XCTAssertEqual(piParser.parseUsage(missingModelAux)?.model, "")

        let qwenParser = QwenSessionParser(path: "/tmp/q1.jsonl")
        let qwenUsageNoModel = Data(#"{"type":"assistant","uuid":"qa1","sessionId":"qs","timestamp":"2026-12-04T10:00:05.000Z","usageMetadata":{"promptTokenCount":100,"candidatesTokenCount":50}}"#.utf8)
        let qwenSpeedNoModel = Data(#"{"type":"system","subtype":"ui_telemetry","uuid":"qt1","sessionId":"qs","timestamp":"2026-12-04T10:00:06.000Z","systemPayload":{"uiEvent":{"event.name":"qwen-code.api_response","response_id":"r1","duration_ms":1000,"generation_ms":800,"input_token_count":100,"output_token_count":50}}}"#.utf8)
        XCTAssertEqual(qwenParser.parseUsage(qwenUsageNoModel)?.model, "")
        XCTAssertEqual(qwenParser.parseSpeedHistory(qwenSpeedNoModel)?.model, "")
    }

    // MARK: - 3. SVG Logos, Registry Metadata & Installation Detection

    func testPiAndQwenSVGLogosAndRegistryMetadata() throws {
        let piLogo = ProviderLogo.image(.pi)
        let qwenLogo = ProviderLogo.image(.qwen)
        XCTAssertNotNil(piLogo)
        XCTAssertTrue(piLogo?.isTemplate == true)
        XCTAssertNotNil(qwenLogo)
        XCTAssertTrue(qwenLogo?.isTemplate == true)

        // Verify SVG files strictly obey ProviderLogo.parsePath constraints (no arcs, stroke, transform, shapes)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for (name, expectedViewBox) in [("pi", "0 0 560 560"), ("qwen", "0 0 140 140")] {
            let url = repoRoot.appendingPathComponent("Resources/Logos/\(name).svg")
            let svg = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(svg.contains(#"viewBox="\#(expectedViewBox)""#), "\(name).svg missing expected viewBox \(expectedViewBox)")
            XCTAssertTrue(svg.contains(#"fill="white""#), "\(name).svg missing fill=\"white\"")
            XCTAssertFalse(svg.contains("stroke"), "\(name).svg must not use stroke")
            XCTAssertFalse(svg.contains("transform"), "\(name).svg must not use transform")
            XCTAssertFalse(svg.contains("<style"), "\(name).svg must not use <style>")
            XCTAssertFalse(svg.contains("<circle"), "\(name).svg must not use <circle>")
            XCTAssertFalse(svg.contains("<rect"), "\(name).svg must not use <rect>")
            let parsed = ProviderLogo.parsePath(svg)
            XCTAssertNotNil(parsed, "\(name).svg failed ProviderLogo.parsePath")
            XCTAssertGreaterThan(parsed?.bounds.width ?? 0, 100)
            XCTAssertGreaterThan(parsed?.bounds.height ?? 0, 100)
        }

        let piDesc = try XCTUnwrap(SourceRegistry.descriptor(for: .pi))
        XCTAssertEqual(piDesc.label, "Pi")
        XCTAssertEqual(piDesc.fallbackSymbol, "function")
        XCTAssertEqual(piDesc.logoName, "pi")
        XCTAssertEqual(piDesc.pollCadence, .medium2s)
        XCTAssertEqual(piDesc.cacheAccounting, .separateFromInput)
        XCTAssertEqual(piDesc.reasoningAccounting, .includedInOutput)
        XCTAssertEqual(piDesc.installRule.cliNames, ["pi"])

        let qwenDesc = try XCTUnwrap(SourceRegistry.descriptor(for: .qwen))
        XCTAssertEqual(qwenDesc.label, "Qwen Code")
        XCTAssertEqual(qwenDesc.fallbackSymbol, "wand.and.stars")
        XCTAssertEqual(qwenDesc.logoName, "qwen")
        XCTAssertEqual(qwenDesc.pollCadence, .medium2s)
        XCTAssertEqual(qwenDesc.cacheAccounting, .includedInInput)
        XCTAssertEqual(qwenDesc.reasoningAccounting, .includedInOutput)
        XCTAssertEqual(qwenDesc.installRule.cliNames, ["qwen"])
    }

    func testPiAndQwenInstallDetectionIgnoresStaleLogDirectories() throws {
        let fm = FileManager.default
        let root = try makeTempDir("tokspeed-pi-qwen-install")
        defer { try? fm.removeItem(at: root) }

        func write(_ relative: String, executable: Bool = false) throws {
            let url = root.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url)
            if executable {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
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

        // Leftover session directories must NEVER count as installations
        try write(".pi/agent/sessions/proj/2026-12-04.jsonl")
        try write(".qwen/projects/proj/chats/session-1.jsonl")
        try write(".local/bin/pi", executable: false)
        try write(".local/bin/qwen", executable: false)
        XCTAssertFalse(detect().contains(.pi))
        XCTAssertFalse(detect().contains(.qwen))

        // Executable CLIs must be detected cleanly
        try write(".local/bin/pi", executable: true)
        XCTAssertTrue(detect().contains(.pi))
        XCTAssertFalse(detect().contains(.qwen))

        try write(".local/bin/qwen", executable: true)
        XCTAssertTrue(detect().contains(.pi))
        XCTAssertTrue(detect().contains(.qwen))
    }
}
