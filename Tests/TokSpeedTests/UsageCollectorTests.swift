import Foundation
import XCTest
@testable import TokSpeedApp

private func usageTestLine(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object)
    return String(data: data, encoding: .utf8)!
}

private func usageTestWrite(_ text: String, to path: String) throws {
    try (text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
}

private func usageTestAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((text + "\n").utf8))
}

func testUsageCollectorIncrementalScan() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("TokSpeedUsageCollector-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
    let now = Date()
    let codexHome = root.appendingPathComponent("codex").path
    let sessions = root.appendingPathComponent("codex/sessions").path
    let archived = root.appendingPathComponent("codex/archived_sessions").path
    try FileManager.default.createDirectory(atPath: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: archived, withIntermediateDirectories: true)

    func codexToken(stamp: String, input: Int, output: Int, cumulative: Int) throws -> String {
        try usageTestLine([
            "timestamp": stamp,
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": [
                    "model": "gpt-test",
                    "last_token_usage": [
                        "input_tokens": input, "output_tokens": output,
                        "cached_input_tokens": 5, "total_tokens": input + output,
                        "reasoning_output_tokens": 1
                    ],
                    "total_token_usage": ["total_tokens": cumulative]
                ]
            ]
        ])
    }

    let uuid = "00000000-0000-0000-0000-000000000001"
    let path = "\(sessions)/rollout-2026-01-01T00-00-00-\(uuid).jsonl"
    let meta = try usageTestLine([
        "timestamp": "2026-01-01T00:00:00Z", "type": "session_meta",
        "payload": ["id": uuid, "cwd": "/tmp/demo"]
    ])
    let context = try usageTestLine([
        "timestamp": "2026-01-01T00:00:00Z", "type": "turn_context",
        "payload": ["model": "gpt-test"]
    ])
    let first = try codexToken(stamp: "2026-01-01T00:01:00Z", input: 100, output: 20, cumulative: 120)
    try usageTestWrite([meta, context, first].joined(separator: "\n"), to: path)

    let codex = CodexUsageCollector(home: codexHome)
    codex.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.codex])).count == 1,
                 "A Codex token_count record with no timing still enters usage")
    codex.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.codex])).count == 1,
                 "An unchanged log must not be ingested twice")
    precondition(store.speedSamples().isEmpty, "Usage-only ingestion creates no speed sample")

    let second = try codexToken(stamp: "2026-01-01T00:02:00Z", input: 80, output: 12, cumulative: 212)
    try usageTestAppend(second, to: path)
    codex.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.codex])).count == 2,
                 "An appended line resumes from the saved offset")

    // The same session briefly lives in both directories during an archive.
    let archivedPath = "\(archived)/rollout-2026-01-01T00-00-00-\(uuid).jsonl"
    try usageTestWrite([meta, context, first].joined(separator: "\n"), to: archivedPath)
    codex.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.codex])).count == 2,
                 "A session copy in archived_sessions must not double count")

    // Replacing the file changes its inode; the old checkpoint cannot advance.
    try FileManager.default.removeItem(atPath: path)
    let rotated = try codexToken(stamp: "2026-01-01T00:05:00Z", input: 7, output: 3, cumulative: 230)
    try usageTestWrite([meta, context, rotated].joined(separator: "\n"), to: path)
    codex.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.codex])).count == 3,
                 "A rotated log keeps history and reads the replacement from zero")

    let forkUUID = "00000000-0000-0000-0000-000000000002"
    let forkPath = "\(sessions)/rollout-2026-01-01T00-00-00-\(forkUUID).jsonl"
    let forkMeta = try usageTestLine([
        "timestamp": "2026-01-01T00:06:00Z", "type": "session_meta",
        "payload": ["id": forkUUID, "forked_from_id": uuid]
    ])
    // Replayed parent cumulative snapshot (cum > last) must be skipped, while
    // a subsequent child delta (cum == prev + last) must be recorded once.
    let replayed = try codexToken(stamp: "2026-01-01T00:06:01Z", input: 999, output: 99, cumulative: 5000)
    let forkChildCall = try codexToken(stamp: "2026-01-01T00:06:05Z", input: 40, output: 10, cumulative: 5050)
    try usageTestWrite([forkMeta, context, replayed, forkChildCall].joined(separator: "\n"), to: forkPath)

    let agentUUID = "00000000-0000-0000-0000-000000000003"
    let agentPath = "\(sessions)/rollout-2026-01-01T00-00-00-\(agentUUID).jsonl"
    let agentMeta = try usageTestLine([
        "timestamp": "2026-01-01T00:07:00Z", "type": "session_meta",
        "payload": ["id": agentUUID, "source": ["subagent": ["kind": "collab"]]]
    ])
    let replayedParentMeta = try usageTestLine([
        "timestamp": "2026-01-01T00:00:00Z", "type": "session_meta",
        "payload": ["id": uuid, "cwd": "/tmp/demo"]
    ])
    let replayedParentToken = try codexToken(stamp: "2026-01-01T00:01:00Z", input: 100, output: 20, cumulative: 120)
    let agentStart = try usageTestLine([
        "timestamp": "2026-01-01T00:07:01Z", "type": "event_msg",
        "payload": ["type": "task_started"]
    ])
    let agentToken = try codexToken(stamp: "2026-01-01T00:07:02Z", input: 60, output: 15, cumulative: 75)
    let agentDuplicateSnapshot = try codexToken(stamp: "2026-01-01T00:07:03Z", input: 60, output: 15, cumulative: 75)
    try usageTestWrite(
        [agentMeta, replayedParentMeta, replayedParentToken, agentStart, context, agentToken, agentDuplicateSnapshot]
            .joined(separator: "\n"),
        to: agentPath
    )

    let compressed = "\(archived)/rollout-2026-01-01T00-00-00-\(uuid).jsonl.zst"
    try Data([0x28, 0xb5, 0x2f, 0xfd]).write(to: URL(fileURLWithPath: compressed))
    codex.collect(store: store, now: now)
    let codexBuckets = store.usageBuckets(query: .init(sources: [.codex]))
    precondition(codexBuckets.count == 5,
                 "Fork/sub-agent parent replays and duplicate snapshots are skipped while own child calls are counted")
    precondition(codexBuckets.contains { $0.input == 40 && $0.output == 10 },
                 "Fork rollout's own incremental call must be collected")
    precondition(codexBuckets.contains { $0.input == 60 && $0.output == 15 },
                 "Sub-agent rollout's own zero-based call must be collected")
    precondition(!codexBuckets.contains { $0.input == 999 && $0.output == 99 },
                 "Replayed parent token_count must not enter usage")

    // Claude writes one API call as several assistant lines. The call identity,
    // not the line, decides how many calls are counted, and the richest copy wins.
    let claudeHome = root.appendingPathComponent("claude").path
    let project = root.appendingPathComponent("claude/projects/demo").path
    try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    let claudePath = "\(project)/session.jsonl"
    func claudeLine(input: Int, output: Int, cache: Int, complete: Bool) throws -> String {
        try usageTestLine([
            "timestamp": "2026-01-01T00:10:00Z", "type": "assistant",
            "requestId": "req-1", "uuid": "line-\(input)",
            "message": [
                "id": "msg-1", "model": "claude-test",
                "stop_reason": complete ? "end_turn" : NSNull(),
                "usage": [
                    "input_tokens": input, "output_tokens": output,
                    "cache_read_input_tokens": cache
                ]
            ]
        ])
    }
    try usageTestWrite([
        try claudeLine(input: 30, output: 5, cache: 0, complete: false),
        try claudeLine(input: 120, output: 25, cache: 15, complete: true)
    ].joined(separator: "\n"), to: claudePath)
    let claude = ClaudeUsageCollector(home: claudeHome)
    claude.collect(store: store, now: now)
    let claudeBuckets = store.usageBuckets(query: .init(sources: [.claude]))
    precondition(claudeBuckets.count == 1, "Repeated assistant lines describe one call")
    precondition(claudeBuckets.first?.input == 120 && claudeBuckets.first?.output == 25 &&
                 claudeBuckets.first?.cachedInput == 15,
                 "The most complete copy of a call wins over an early partial line")
    claude.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.claude])).count == 1,
                 "A resumed Claude transcript does not duplicate its calls")

    // Hermes can write both a Hook row and a legacy log row for one API call.
    // The usage collector applies the speed reader's nearby-match rule so the
    // same call is not counted twice, while log-only calls still enter usage.
    let hermesHome = root.appendingPathComponent("hermes").path
    let hookPath = (hermesHome as NSString).appendingPathComponent("plugin-data/tokspeed-metrics/calls.jsonl")
    let logPath = (hermesHome as NSString).appendingPathComponent("logs/agent.log")
    try FileManager.default.createDirectory(atPath: (hookPath as NSString).deletingLastPathComponent,
                                            withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: (logPath as NSString).deletingLastPathComponent,
                                            withIntermediateDirectories: true)
    let end = ISO8601DateParser.parse("2026-01-01T12:34:56Z")!
    let hookLine = try usageTestLine([
        "v": 1,
        "session": String(repeating: "a", count: 64),
        "request": String(repeating: "b", count: 64),
        "model": "hermes-test", "provider": "test",
        "started_at": end.timeIntervalSince1970 - 1, "ended_at": end.timeIntervalSince1970,
        "input": 10, "output": 2
    ])
    let localFormatter = DateFormatter()
    localFormatter.locale = Locale(identifier: "en_US_POSIX")
    localFormatter.calendar = Calendar(identifier: .gregorian)
    localFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
    let stamp = localFormatter.string(from: end)
    try usageTestWrite(hookLine, to: hookPath)
    try usageTestWrite("\(stamp) INFO [demo-session] agent.conversation_loop: " +
        "API call #1: model=hermes-test provider=test in=10 out=2 total=12 latency=1.0s", to: logPath)
    let hermes = HermesUsageCollector(home: hermesHome)
    hermes.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.hermes])).count == 1,
                 "A Hermes Hook call and its legacy log row count once")

    let logOnlyStamp = localFormatter.string(from: end.addingTimeInterval(5))
    try usageTestAppend("\(logOnlyStamp) INFO [demo-session] agent.conversation_loop: " +
        "API call #2: model=hermes-test provider=test in=3 out=1 total=4 latency=1.0s", to: logPath)
    hermes.collect(store: store, now: now)
    precondition(store.usageBuckets(query: .init(sources: [.hermes])).count == 2,
                 "A Hermes log-only call still enters usage")

    print("usage collector tests: passed (incremental, rotation, copies, replay, dedupe, hermes)")
}
