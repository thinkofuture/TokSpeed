import Foundation
import SQLite3
import XCTest
@testable import TokSpeedApp

final class ProjectAttributionTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func execSQL(_ db: OpaquePointer?, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            sqlite3_free(errMsg)
            XCTFail("SQL failed: \(message)\nSQL:\n\(sql)")
            throw NSError(domain: "SQLite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func jsonLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func writeLines(_ lines: [String], to path: String) throws {
        let content = lines.joined(separator: "\n") + "\n"
        try content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func protoVarint(_ value: UInt64) -> Data {
        var v = value
        var data = Data()
        repeat {
            var byte = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            data.append(byte)
        } while v != 0
        return data
    }

    private func protoFieldVarint(_ field: Int, _ value: UInt64) -> Data {
        var data = protoVarint(UInt64((field << 3) | 0))
        data.append(protoVarint(value))
        return data
    }

    private func protoFieldBytes(_ field: Int, _ payload: Data) -> Data {
        var data = protoVarint(UInt64((field << 3) | 2))
        data.append(protoVarint(UInt64(payload.count)))
        data.append(payload)
        return data
    }

    private func protoFieldString(_ field: Int, _ text: String) -> Data {
        protoFieldBytes(field, Data(text.utf8))
    }

    // MARK: - 1. ProjectPathNormalizer & Display Labels

    func testProjectPathNormalizerAndDisplayLabels() {
        // Basic trimming and empty rejection
        XCTAssertNil(ProjectPathNormalizer.normalize(nil))
        XCTAssertNil(ProjectPathNormalizer.normalize(""))
        XCTAssertNil(ProjectPathNormalizer.normalize("   \t\n  "))
        XCTAssertNil(ProjectPathNormalizer.normalize("bad\0path"))

        // Root preservation & trailing slashes & lexical dot resolution
        XCTAssertEqual(ProjectPathNormalizer.normalize("/"), "/")
        XCTAssertEqual(ProjectPathNormalizer.normalize("///"), "/")
        XCTAssertEqual(ProjectPathNormalizer.normalize("/Users/alice/work/tokspeed/"), "/Users/alice/work/tokspeed")
        XCTAssertEqual(ProjectPathNormalizer.normalize("/Users/alice/work//sub/../tokspeed/./"), "/Users/alice/work/tokspeed")
        XCTAssertEqual(ProjectPathNormalizer.normalize("my-repo/"), "my-repo")
        XCTAssertEqual(ProjectPathNormalizer.normalize("-Users-alice-my-repo"), "-Users-alice-my-repo")

        // file:// URI decoding (including localhost, percent-encoding, and unencoded spaces)
        XCTAssertEqual(
            ProjectPathNormalizer.normalize("file:///Users/alice/My%20Repo/"),
            "/Users/alice/My Repo"
        )
        XCTAssertEqual(
            ProjectPathNormalizer.normalize("file://localhost/Users/alice/work/app/"),
            "/Users/alice/work/app"
        )
        XCTAssertEqual(
            ProjectPathNormalizer.normalize("file:///Users/alice/a b/c%20d/"),
            "/Users/alice/a b/c d"
        )

        // Length cap at 512 chars
        let longPath = "/" + String(repeating: "a", count: 600)
        let normalizedLong = ProjectPathNormalizer.normalize(longPath)
        XCTAssertEqual(normalizedLong?.count, 512)

        // Privacy-safe redactedName
        XCTAssertEqual(ProjectPathNormalizer.redactedName("/Users/alice/work/tokspeed"), "tokspeed")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("my-repo"), "my-repo")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("/"), "/")
        XCTAssertNil(ProjectPathNormalizer.redactedName(nil))
        XCTAssertNil(ProjectPathNormalizer.redactedName("   "))
        XCTAssertFalse(ProjectPathNormalizer.redactedName("/Users/secretuser/work/repo")?.contains("secretuser") ?? true)

        // Disambiguation in displayLabels
        let labels1 = ProjectPathNormalizer.displayLabels(for: [
            "/work/app",
            "/play/app",
            "/Users/alice/other"
        ])
        XCTAssertEqual(labels1["/work/app"], "work/app")
        XCTAssertEqual(labels1["/play/app"], "play/app")
        XCTAssertEqual(labels1["/Users/alice/other"], "other")

        // Multi-level disambiguation and OS username redaction
        let labels2 = ProjectPathNormalizer.displayLabels(for: [
            "/Users/alice/a/sub/app",
            "/Users/alice/b/sub/app",
            "/Users/alice/solo",
            "/opt/solo"
        ])
        XCTAssertEqual(labels2["/Users/alice/a/sub/app"], "a/sub/app")
        XCTAssertEqual(labels2["/Users/alice/b/sub/app"], "b/sub/app")
        XCTAssertEqual(labels2["/Users/alice/solo"], "~/solo")
        XCTAssertEqual(labels2["/opt/solo"], "opt/solo")
        for (_, label) in labels2 {
            XCTAssertFalse(label.contains("alice"), "displayLabels must never leak OS username: \(label)")
        }

        // Home root & Claude/Qwen/Pi hyphen-encoded home directories must NEVER leak OS username
        XCTAssertEqual(ProjectPathNormalizer.redactedName("/Users/alice"), "~")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("/home/alice"), "~")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("-Users-alice-dev-tokspeed"), "tokspeed")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("-home-alice-work-app"), "app")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("-Users-alice"), "~")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("-home-alice"), "~")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("Users-alice-dev-tokspeed"), "tokspeed")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("Users-alice"), "~")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("--Users-alice-repo--"), "repo")
        // Regular non-home hyphenated repository names remain untouched
        XCTAssertEqual(ProjectPathNormalizer.redactedName("home-assistant"), "home-assistant")
        XCTAssertEqual(ProjectPathNormalizer.redactedName("users-service"), "users-service")

        // Collision between `/Users/alice` and `/Volumes/work/alice`: home root becomes `~`, never `alice` or `Users/alice`
        let homeCollisionLabels = ProjectPathNormalizer.displayLabels(for: [
            "/Users/alice",
            "/Volumes/work/alice"
        ])
        XCTAssertEqual(homeCollisionLabels["/Users/alice"], "~")
        XCTAssertFalse(homeCollisionLabels["/Users/alice"]?.contains("alice") ?? true)
        XCTAssertFalse(homeCollisionLabels["/Users/alice"]?.contains("Users") ?? true)
        XCTAssertEqual(homeCollisionLabels["/Volumes/work/alice"], "alice")

        // Hyphen-encoded paths in displayLabels disambiguate cleanly without leaking `alice`
        let encodedLabels = ProjectPathNormalizer.displayLabels(for: [
            "-Users-alice-dev-tokspeed",
            "-Users-alice-work-tokspeed",
            "-Users-alice",
            "-home-alice-work-app"
        ])
        XCTAssertEqual(encodedLabels["-Users-alice-dev-tokspeed"], "dev/tokspeed")
        XCTAssertEqual(encodedLabels["-Users-alice-work-tokspeed"], "work/tokspeed")
        XCTAssertEqual(encodedLabels["-Users-alice"], "~")
        XCTAssertEqual(encodedLabels["-home-alice-work-app"], "app")
        for (_, label) in encodedLabels {
            XCTAssertFalse(label.lowercased().contains("alice"), "Encoded displayLabels must never leak OS username: \(label)")
        }
    }

    // MARK: - 2. Legacy Schema Migration (ALTER TABLE before CREATE INDEX)

    func testLegacySchemaMigrationAddsProjectColumnAndIndex() throws {
        let root = try makeTempDir("TokSpeedLegacySchema")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbPath = root.appendingPathComponent("history.sqlite").path

        // Create pre-M3 database WITHOUT `project` column and WITHOUT `usage_buckets_by_project_time`.
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &rawDB), SQLITE_OK)
        try execSQL(rawDB, """
            CREATE TABLE usage_buckets (
                source TEXT NOT NULL,
                scope TEXT NOT NULL,
                model TEXT NOT NULL,
                bucket_kind TEXT NOT NULL,
                bucket_start REAL NOT NULL,
                input_tokens INTEGER NOT NULL DEFAULT 0,
                input_reported INTEGER NOT NULL DEFAULT 1,
                cached_input_tokens INTEGER,
                output_tokens INTEGER NOT NULL DEFAULT 0,
                reasoning_tokens INTEGER NOT NULL DEFAULT 0,
                total_tokens INTEGER NOT NULL DEFAULT 0,
                complete INTEGER NOT NULL DEFAULT 1,
                quality INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (source, scope, model, bucket_kind, bucket_start)
            );
            INSERT INTO usage_buckets
                (source, scope, model, bucket_kind, bucket_start, input_tokens, input_reported,
                 cached_input_tokens, output_tokens, reasoning_tokens, total_tokens, complete, quality)
            VALUES
                ('claude', 'call:legacy-1', 'claude-sonnet-4', 'call', 1770000000, 1000, 1, 200, 300, 0, 1300, 1, 1000000001502);
            """)
        sqlite3_close_v2(rawDB)

        // Opening HistoryStore must migrate via ALTER TABLE and create the project index cleanly.
        let store = HistoryStore(path: dbPath)

        // Verify column and index exist in SQLite metadata.
        var inspectDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbPath, &inspectDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(inspectDB) }
        let columns = sqliteTableColumns(inspectDB!, table: "usage_buckets")
        XCTAssertTrue(columns.contains("project"))

        var idxStmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(
                inspectDB,
                "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'usage_buckets_by_project_time'",
                -1,
                &idxStmt,
                nil
            ),
            SQLITE_OK
        )
        defer { sqlite3_finalize(idxStmt) }
        XCTAssertEqual(sqlite3_step(idxStmt), SQLITE_ROW, "Project index must be created after ALTER TABLE")

        // Existing rows are unclassified.
        let allLegacy = store.usageBuckets()
        XCTAssertEqual(allLegacy.count, 1)
        XCTAssertNil(allLegacy[0].project)

        let unclassified = store.usageBuckets(query: UsageQuery(projectFilter: .unclassified))
        XCTAssertEqual(unclassified.count, 1)
        XCTAssertEqual(unclassified[0].scope, "call:legacy-1")

        let distinct = store.distinctUsageProjects()
        XCTAssertEqual(distinct.projects, [])
        XCTAssertTrue(distinct.hasUnclassified)

        // New buckets with project write and query cleanly.
        let newBucket = UsageBucket(
            source: .codex, scope: "call:new-1", model: "gpt-5", kind: .call,
            start: Date(timeIntervalSince1970: 1_770_000_100),
            input: 500, inputReported: true, cachedInput: 100, output: 150,
            reasoning: 50, total: 650, complete: true, project: "/Users/alice/work/app/"
        )
        XCTAssertEqual(store.saveUsage([newBucket]), 1)
        let filtered = store.usageBuckets(query: UsageQuery(projectFilter: .project("/Users/alice/work/app")))
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].project, "/Users/alice/work/app")
    }

    // MARK: - 3. In-place Project Backfill UPSERT & Quality Contract

    func testUpsertBackfillsProjectAtEqualQualityAndRespectsQualityContract() throws {
        let root = try makeTempDir("TokSpeedProjectUpsert")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)

        // 1) Initial complete record without project.
        let initial = UsageBucket(
            source: .claude, scope: "call:m1", model: "claude-sonnet-4", kind: .call,
            start: t0, input: 100, inputReported: true, cachedInput: 20, output: 50,
            reasoning: 0, total: nil, complete: true, project: nil
        )
        XCTAssertEqual(store.saveUsage([initial]), 1)
        XCTAssertNil(store.usageBuckets().first?.project)

        // 2) Same quality with non-nil project -> backfills project in place, zero duplicates.
        let backfill = UsageBucket(
            source: .claude, scope: "call:m1", model: "claude-sonnet-4", kind: .call,
            start: t0, input: 100, inputReported: true, cachedInput: 20, output: 50,
            reasoning: 0, total: nil, complete: true, project: "/Users/alice/work/repo"
        )
        XCTAssertEqual(store.saveUsage([backfill]), 1)
        let afterBackfill = store.usageBuckets()
        XCTAssertEqual(afterBackfill.count, 1)
        XCTAssertEqual(afterBackfill[0].project, "/Users/alice/work/repo")
        XCTAssertEqual(afterBackfill[0].input, 100)
        XCTAssertEqual(afterBackfill[0].output, 50)

        // 3) Same quality again when project already populated -> no-op (no overwrite, no duplicate).
        let sameQualityOther = UsageBucket(
            source: .claude, scope: "call:m1", model: "claude-sonnet-4", kind: .call,
            start: t0, input: 80, inputReported: true, cachedInput: 20, output: 70,
            reasoning: 0, total: nil, complete: true, project: "/Users/alice/work/other"
        )
        XCTAssertEqual(sameQualityOther.quality, backfill.quality)
        XCTAssertEqual(store.saveUsage([sameQualityOther]), 0)
        let afterSameOther = store.usageBuckets()
        XCTAssertEqual(afterSameOther.count, 1)
        XCTAssertEqual(afterSameOther[0].project, "/Users/alice/work/repo")
        XCTAssertEqual(afterSameOther[0].input, 100, "Equal-quality conflict must not alter metrics")

        // 4) Higher quality without project must NOT wipe existing project.
        let partialWithProject = UsageBucket(
            source: .claude, scope: "call:m2", model: "claude-sonnet-4", kind: .call,
            start: t0.addingTimeInterval(10), input: 20, inputReported: true, cachedInput: nil, output: 10,
            reasoning: 0, total: nil, complete: false, project: "/Users/alice/work/keep-me"
        )
        XCTAssertEqual(store.saveUsage([partialWithProject]), 1)

        let completeWithoutProject = UsageBucket(
            source: .claude, scope: "call:m2", model: "claude-sonnet-4", kind: .call,
            start: t0.addingTimeInterval(10), input: 200, inputReported: true, cachedInput: 40, output: 80,
            reasoning: 0, total: nil, complete: true, project: nil
        )
        XCTAssertGreaterThan(completeWithoutProject.quality, partialWithProject.quality)
        XCTAssertEqual(store.saveUsage([completeWithoutProject]), 1)
        let m2 = store.usageBuckets().first { $0.scope == "call:m2" }
        XCTAssertEqual(m2?.complete, true)
        XCTAssertEqual(m2?.input, 200)
        XCTAssertEqual(m2?.output, 80)
        XCTAssertEqual(m2?.project, "/Users/alice/work/keep-me", "Higher quality without project must preserve existing project")

        // 5) Lower quality with project must NEVER displace higher quality (even when existing project is nil).
        let completeNoProj = UsageBucket(
            source: .claude, scope: "call:m3", model: "claude-sonnet-4", kind: .call,
            start: t0.addingTimeInterval(20), input: 300, inputReported: true, cachedInput: 50, output: 100,
            reasoning: 0, total: nil, complete: true, project: nil
        )
        XCTAssertEqual(store.saveUsage([completeNoProj]), 1)

        let lowerQualityWithProj = UsageBucket(
            source: .claude, scope: "call:m3", model: "claude-sonnet-4", kind: .call,
            start: t0.addingTimeInterval(20), input: 30, inputReported: true, cachedInput: nil, output: 10,
            reasoning: 0, total: nil, complete: false, project: "/Users/alice/work/should-not-apply"
        )
        XCTAssertLessThan(lowerQualityWithProj.quality, completeNoProj.quality)
        XCTAssertEqual(store.saveUsage([lowerQualityWithProj]), 0)
        let m3 = store.usageBuckets().first { $0.scope == "call:m3" }
        XCTAssertEqual(m3?.input, 300)
        XCTAssertEqual(m3?.complete, true)
        XCTAssertNil(m3?.project)
    }

    // MARK: - 4. Filters, Project Summaries, Sorting (NULLS LAST) & Cost Groups SQL

    func testProjectFiltersSummariesDistinctSortingAndCostGroups() throws {
        let root = try makeTempDir("TokSpeedProjectQueries")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let day1 = cal.date(from: DateComponents(year: 2026, month: 4, day: 10, hour: 12, minute: 0))!
        let day2 = cal.date(from: DateComponents(year: 2026, month: 4, day: 11, hour: 12, minute: 0))!

        // Separate-cache, included-reasoning (Claude): input=100, cached=400, output=60, reasoning=10 ->
        //   uncachedInput=100, cachedInput=400, visibleOutput=50, reasoning=10, total=160
        let bClaude = UsageBucket(
            source: .claude, scope: "c1", model: "claude-sonnet-4", kind: .call, start: day1,
            input: 100, inputReported: true, cachedInput: 400, output: 60, reasoning: 10,
            total: nil, complete: true, project: "/work/alpha"
        )
        // Included-cache, included-reasoning (Codex): input=1000, cached=700, output=500, reasoning=200 ->
        //   uncachedInput=300, cachedInput=700, visibleOutput=300, reasoning=200, total=1500
        let bCodex = UsageBucket(
            source: .codex, scope: "x1", model: "gpt-5", kind: .call, start: day1.addingTimeInterval(60),
            input: 1000, inputReported: true, cachedInput: 700, output: 500, reasoning: 200,
            total: 1500, complete: true, project: "/work/alpha"
        )
        // Separate-cache, separate-reasoning (OpenCode): input=500, cached=380, output=120, reasoning=30 ->
        //   uncachedInput=500, cachedInput=380, visibleOutput=120, reasoning=30, total=620
        let bOpenCode = UsageBucket(
            source: .opencode, scope: "o1", model: "claude-sonnet-4", kind: .call, start: day2,
            input: 500, inputReported: true, cachedInput: 380, output: 120, reasoning: 30,
            total: nil, complete: true, project: "/work/beta"
        )
        // Separate-cache, separate-reasoning (Antigravity) with inputReported == false:
        //   uncachedInput=0, cachedInput=50, visibleOutput=200, reasoning=80, total=200
        let bAntigravity = UsageBucket(
            source: .antigravity, scope: "a1", model: "gemini-2.5-pro", kind: .call, start: day2.addingTimeInterval(60),
            input: 0, inputReported: false, cachedInput: 50, output: 200, reasoning: 80,
            total: nil, complete: true, project: "/work/gamma"
        )
        // Unclassified (Cursor) with cachedInput == nil:
        //   uncachedInput=400, cachedInput=0, visibleOutput=100, reasoning=0, total=500
        let bCursor = UsageBucket(
            source: .cursor, scope: "u1", model: "gpt-5", kind: .call, start: day2.addingTimeInterval(120),
            input: 400, inputReported: true, cachedInput: nil, output: 100, reasoning: 0,
            total: 500, complete: true, project: nil
        )

        XCTAssertEqual(store.saveUsage([bClaude, bCodex, bOpenCode, bAntigravity, bCursor]), 5)

        // projectFilter: .all / .project / .unclassified
        XCTAssertEqual(store.usageBuckets(query: UsageQuery(projectFilter: .all)).count, 5)
        XCTAssertEqual(store.usageBuckets(query: UsageQuery(projectFilter: .project("/work/alpha/"))).count, 2)
        XCTAssertEqual(store.usageBuckets(query: UsageQuery(projectFilter: .unclassified)).map(\.scope), ["u1"])

        // distinctUsageProjects & distinctUsageModels(projectFilter:)
        let distinctProjects = store.distinctUsageProjects()
        XCTAssertEqual(distinctProjects.projects, ["/work/alpha", "/work/beta", "/work/gamma"])
        XCTAssertTrue(distinctProjects.hasUnclassified)

        XCTAssertEqual(store.distinctUsageModels(projectFilter: .project("/work/alpha")), ["claude-sonnet-4", "gpt-5"])
        XCTAssertEqual(store.distinctUsageModels(projectFilter: .project("/work/beta")), ["claude-sonnet-4"])
        XCTAssertEqual(store.distinctUsageModels(projectFilter: .unclassified), ["gpt-5"])

        // usageByProject: sorted by total DESC, project ASC NULLS LAST
        let byProject = store.usageByProject()
        XCTAssertEqual(byProject.map(\.project), ["/work/alpha", "/work/beta", nil, "/work/gamma"])
        // alpha: total = 160 + 1500 = 1660, cache num = 400 + 700 = 1100, denom = (100+400) + 1000 = 1500
        XCTAssertEqual(byProject[0].total, 1660)
        XCTAssertEqual(byProject[0].input, 1100)
        XCTAssertEqual(byProject[0].cachedInput, 1100)
        XCTAssertEqual(byProject[0].output, 560)
        XCTAssertEqual(byProject[0].reasoning, 210)
        XCTAssertEqual(byProject[0].count, 2)
        XCTAssertEqual(byProject[0].cacheHitRate ?? -1, 1100.0 / 1500.0, accuracy: 1e-9)
        // unclassified (Cursor): cachedInput == nil, cacheHitRate == nil
        XCTAssertNil(byProject[2].project)
        XCTAssertNil(byProject[2].cachedInput)
        XCTAssertNil(byProject[2].cacheHitRate)
        // gamma (Antigravity): inputReported == false -> input == nil
        XCTAssertEqual(byProject[3].project, "/work/gamma")
        XCTAssertNil(byProject[3].input)
        XCTAssertEqual(byProject[3].cachedInput, 50)
        XCTAssertEqual(byProject[3].output, 200)

        // usagePage sorting by .project -> NULLS LAST in BOTH ascending and descending order!
        let ascPage = store.usagePage(sort: UsageSort(column: .project, direction: .ascending))
        XCTAssertEqual(ascPage.items.map(\.project), ["/work/alpha", "/work/alpha", "/work/beta", "/work/gamma", nil])
        let descPage = store.usagePage(sort: UsageSort(column: .project, direction: .descending))
        XCTAssertEqual(descPage.items.map(\.project), ["/work/gamma", "/work/beta", "/work/alpha", "/work/alpha", nil])

        // usageCostGroups: .none
        let groupsNone = store.usageCostGroups(groupBy: .none)
        XCTAssertEqual(groupsNone.count, 5)
        XCTAssertTrue(groupsNone.allSatisfy { $0.groupKey.isEmpty })
        let bySourceModel = Dictionary(uniqueKeysWithValues: groupsNone.map { ("\($0.source.rawValue)|\($0.model)", $0) })

        let gClaude = try XCTUnwrap(bySourceModel["claude|claude-sonnet-4"])
        XCTAssertEqual(gClaude.uncachedInput, 100)
        XCTAssertEqual(gClaude.cachedInput, 400)
        XCTAssertEqual(gClaude.visibleOutput, 50)
        XCTAssertEqual(gClaude.reasoning, 10)
        XCTAssertEqual(gClaude.total, 160)
        XCTAssertEqual(gClaude.count, 1)

        let gCodex = try XCTUnwrap(bySourceModel["codex|gpt-5"])
        XCTAssertEqual(gCodex.uncachedInput, 300)
        XCTAssertEqual(gCodex.cachedInput, 700)
        XCTAssertEqual(gCodex.visibleOutput, 300)
        XCTAssertEqual(gCodex.reasoning, 200)
        XCTAssertEqual(gCodex.total, 1500)

        let gOpenCode = try XCTUnwrap(bySourceModel["opencode|claude-sonnet-4"])
        XCTAssertEqual(gOpenCode.uncachedInput, 500)
        XCTAssertEqual(gOpenCode.cachedInput, 380)
        XCTAssertEqual(gOpenCode.visibleOutput, 120)
        XCTAssertEqual(gOpenCode.reasoning, 30)
        XCTAssertEqual(gOpenCode.total, 620)

        let gAntigravity = try XCTUnwrap(bySourceModel["antigravity|gemini-2.5-pro"])
        XCTAssertEqual(gAntigravity.uncachedInput, 0)
        XCTAssertEqual(gAntigravity.cachedInput, 50)
        XCTAssertEqual(gAntigravity.visibleOutput, 200)
        XCTAssertEqual(gAntigravity.reasoning, 80)
        XCTAssertEqual(gAntigravity.total, 200)

        let gCursor = try XCTUnwrap(bySourceModel["cursor|gpt-5"])
        XCTAssertEqual(gCursor.uncachedInput, 400)
        XCTAssertEqual(gCursor.cachedInput, 0)
        XCTAssertEqual(gCursor.visibleOutput, 100)
        XCTAssertEqual(gCursor.reasoning, 0)
        XCTAssertEqual(gCursor.total, 500)

        // usageCostGroups: .source
        let groupsSource = store.usageCostGroups(groupBy: .source)
        XCTAssertTrue(groupsSource.allSatisfy { $0.groupKey == $0.source.rawValue })

        // usageCostGroups: .project
        let groupsProject = store.usageCostGroups(groupBy: .project)
        XCTAssertEqual(Set(groupsProject.map(\.groupKey)), ["", "/work/alpha", "/work/beta", "/work/gamma"])

        // usageCostGroups: .day
        let groupsDay = store.usageCostGroups(groupBy: .day)
        XCTAssertEqual(Set(groupsDay.map(\.groupKey)), ["2026-04-10", "2026-04-11"])
        XCTAssertEqual(groupsDay.filter { $0.groupKey == "2026-04-10" }.count, 2)
        XCTAssertEqual(groupsDay.filter { $0.groupKey == "2026-04-11" }.count, 3)

        // Overflow safety on usageByProject and usageCostGroups
        let hugeStore = HistoryStore(path: root.appendingPathComponent("huge.sqlite").path)
        let hugeA = UsageBucket(
            source: .claude, scope: "h1", model: "claude-sonnet-4", kind: .call, start: day1,
            input: Int64.max / 2, inputReported: true, cachedInput: Int64.max / 2, output: Int64.max / 2,
            reasoning: 0, total: nil, complete: true, project: "/work/huge"
        )
        let hugeB = UsageBucket(
            source: .claude, scope: "h2", model: "claude-sonnet-4", kind: .call, start: day1.addingTimeInterval(1),
            input: Int64.max / 2, inputReported: true, cachedInput: Int64.max / 2, output: Int64.max / 2,
            reasoning: 0, total: nil, complete: true, project: "/work/huge"
        )
        XCTAssertEqual(hugeStore.saveUsage([hugeA, hugeB]), 2)
        let hugeProj = hugeStore.usageByProject()
        XCTAssertEqual(hugeProj.count, 1)
        XCTAssertEqual(hugeProj[0].total, Int64.max)
        let hugeCost = hugeStore.usageCostGroups(groupBy: .project)
        XCTAssertEqual(hugeCost.count, 1)
        XCTAssertEqual(hugeCost[0].total, Int64.max)
    }

    // MARK: - 5. Claude Code Collector (inline cwd, cross-4MiB chunk, directory fallback, v3->v4 backfill)

    func testClaudeCollectorExtractsCwdAcrossChunksAndFallbackDir() throws {
        let root = try makeTempDir("TokSpeedClaudeProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let claudeHome = root.appendingPathComponent("claude")
        let projectsRoot = claudeHome.appendingPathComponent("projects")

        // A) Cross-4MiB chunk: line 1 carries cwd on a user row, followed by > 4 MiB padding,
        //    then an assistant line WITHOUT cwd.
        let chunkDir = projectsRoot.appendingPathComponent("-Users-alice-fallback-ignored")
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        let chunkPath = chunkDir.appendingPathComponent("chunked.jsonl").path
        var chunkLines: [String] = [
            try jsonLine([
                "type": "user",
                "cwd": "/Users/alice/work/real-project/",
                "timestamp": "2026-04-01T10:00:00Z",
                "message": ["role": "user", "content": "hi"]
            ])
        ]
        let padLine = try jsonLine([
            "type": "progress",
            "timestamp": "2026-04-01T10:00:01Z",
            "payload": String(repeating: "x", count: 8000)
        ])
        for _ in 0..<560 { chunkLines.append(padLine) } // ~4.5 MiB > jsonlMaxChunkBytes (4 MiB)
        chunkLines.append(try jsonLine([
            "type": "assistant",
            "timestamp": "2026-04-01T10:00:05Z",
            "requestId": "req-chunk-1",
            "message": [
                "id": "msg-chunk-1",
                "model": "claude-sonnet-4",
                "stop_reason": "end_turn",
                "usage": ["input_tokens": 120, "output_tokens": 40]
            ]
        ]))
        try writeLines(chunkLines, to: chunkPath)

        // B) Directory fallbacks when cwd is absent:
        //   1) leading-hyphen encoded dir must keep hyphens verbatim (never replace `-` with `/`)
        let hyphenDir = projectsRoot.appendingPathComponent("-Users-alice-my-cool-repo/subagents")
        try FileManager.default.createDirectory(at: hyphenDir, withIntermediateDirectories: true)
        try writeLines([
            try jsonLine([
                "type": "assistant",
                "timestamp": "2026-04-01T11:00:00Z",
                "requestId": "req-hyphen",
                "message": [
                    "id": "msg-hyphen",
                    "model": "claude-sonnet-4",
                    "stop_reason": "end_turn",
                    "usage": ["input_tokens": 80, "output_tokens": 20]
                ]
            ])
        ], to: hyphenDir.appendingPathComponent("agent-1.jsonl").path)

        //   2) non-hyphen readable dir + skipping leading `subagents` segment
        let plainDir = projectsRoot.appendingPathComponent("subagents/plain-repo")
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        try writeLines([
            try jsonLine([
                "type": "assistant",
                "timestamp": "2026-04-01T12:00:00Z",
                "requestId": "req-plain",
                "message": [
                    "id": "msg-plain",
                    "model": "claude-sonnet-4",
                    "stop_reason": "end_turn",
                    "usage": ["input_tokens": 90, "output_tokens": 30]
                ]
            ])
        ], to: plainDir.appendingPathComponent("sess.jsonl").path)

        // Pre-seed v3 record for plain-repo with project == nil to verify in-place backfill on v3->v4 upgrade.
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let plainDate = ISO8601DateParser.parse("2026-04-01T12:00:00Z")!
        let oldPlain = UsageBucket(
            source: .claude, scope: "call:9:msg-plain:req-plain", model: "claude-sonnet-4",
            kind: .call, start: plainDate, input: 90, inputReported: true, cachedInput: nil,
            output: 30, reasoning: 0, total: nil, complete: true, project: nil
        )
        let oldCP = IngestCheckpoint(
            source: "claude", location: plainDir.appendingPathComponent("sess.jsonl").path,
            progress: "0:0:0:0", parserVersion: "3", complete: true, updatedAt: plainDate
        )
        XCTAssertTrue(store.saveUsageCommit([oldPlain], checkpoint: oldCP))

        let collector = ClaudeUsageCollector(home: claudeHome.path)
        let now = Date(timeIntervalSince1970: 1_775_050_000)
        // Two passes ensure the >4 MiB chunked file completes across checkpoint resume.
        collector.collect(store: store, now: now)
        collector.collect(store: store, now: now.addingTimeInterval(60))

        XCTAssertEqual(store.checkpoint(source: "claude", location: chunkPath)?.parserVersion, ClaudeUsageCollector.parserVersion)
        XCTAssertEqual(store.checkpoint(source: "claude", location: chunkPath)?.complete, true)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.claude]))
        XCTAssertEqual(buckets.count, 3, "v3->v4 backfill must not duplicate existing rows")
        let byScope = Dictionary(uniqueKeysWithValues: buckets.map { ($0.scope, $0) })

        XCTAssertEqual(byScope["call:11:msg-chunk-1:req-chunk-1"]?.project, "/Users/alice/work/real-project")
        XCTAssertEqual(byScope["call:10:msg-hyphen:req-hyphen"]?.project, "-Users-alice-my-cool-repo")
        XCTAssertEqual(byScope["call:9:msg-plain:req-plain"]?.project, "plain-repo")
    }

    // MARK: - 6. Codex Collector (session_meta.cwd, turn_context.cwd, subagent isolation, cross-chunk)

    func testCodexCollectorExtractsCwdRespectsSubagentAndPersistsAcrossChunks() throws {
        let root = try makeTempDir("TokSpeedCodexProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let codexHome = root.appendingPathComponent("codex")
        let sessionsDir = codexHome.appendingPathComponent("sessions/2026/04/01")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        // A) Main session: session_meta.cwd -> >4 MiB padding -> token_count -> turn_context.cwd -> token_count
        let mainUUID = "11111111-1111-4111-8111-111111111111"
        let mainPath = sessionsDir.appendingPathComponent("rollout-2026-04-01T10-00-00-\(mainUUID).jsonl").path
        var mainLines: [String] = [
            try jsonLine([
                "timestamp": "2026-04-01T10:00:00Z",
                "type": "session_meta",
                "payload": ["id": mainUUID, "cwd": "/Users/alice/work/codex-main/"]
            ]),
            try jsonLine([
                "timestamp": "2026-04-01T10:00:01Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-codex"]
            ])
        ]
        let pad = try jsonLine([
            "timestamp": "2026-04-01T10:00:02Z",
            "type": "event_msg",
            "payload": ["type": "padding", "data": String(repeating: "p", count: 8000)]
        ])
        for _ in 0..<560 { mainLines.append(pad) } // > 4 MiB
        mainLines.append(try jsonLine([
            "timestamp": "2026-04-01T10:01:00Z",
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 25, "total_tokens": 125],
                    "total_token_usage": ["total_tokens": 125]
                ]
            ]
        ]))
        mainLines.append(try jsonLine([
            "timestamp": "2026-04-01T10:02:00Z",
            "type": "turn_context",
            "payload": ["model": "gpt-5-codex", "cwd": "/Users/alice/work/codex-switched"]
        ]))
        mainLines.append(try jsonLine([
            "timestamp": "2026-04-01T10:03:00Z",
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 200, "cached_input_tokens": 50, "output_tokens": 50, "total_tokens": 250],
                    "total_token_usage": ["total_tokens": 375]
                ]
            ]
        ]))
        try writeLines(mainLines, to: mainPath)

        // B) Subagent rollout: child meta has its own worktree cwd; replayed parent meta & parent turn_context
        //    carry parent cwd and MUST NOT overwrite child cwd.
        let childUUID = "22222222-2222-4222-8222-222222222222"
        let childPath = sessionsDir.appendingPathComponent("rollout-2026-04-01T11-00-00-\(childUUID).jsonl").path
        try writeLines([
            try jsonLine([
                "timestamp": "2026-04-01T11:00:00Z",
                "type": "session_meta",
                "payload": [
                    "id": childUUID,
                    "cwd": "/Users/alice/work/child-worktree",
                    "source": ["subagent": "worker"]
                ]
            ]),
            try jsonLine([
                "timestamp": "2026-04-01T10:50:00Z",
                "type": "session_meta",
                "payload": ["id": mainUUID, "cwd": "/Users/alice/work/parent-repo"]
            ]),
            try jsonLine([
                "timestamp": "2026-04-01T10:51:00Z",
                "type": "turn_context",
                "payload": ["model": "gpt-5-codex", "cwd": "/Users/alice/work/parent-repo"]
            ]),
            try jsonLine([
                "timestamp": "2026-04-01T11:00:05Z",
                "type": "event_msg",
                "payload": ["type": "task_started"]
            ]),
            try jsonLine([
                "timestamp": "2026-04-01T11:00:10Z",
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": ["input_tokens": 80, "output_tokens": 20, "total_tokens": 100],
                        "total_token_usage": ["total_tokens": 100]
                    ]
                ]
            ])
        ], to: childPath)

        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)
        let collector = CodexUsageCollector(home: codexHome.path)
        let now = Date(timeIntervalSince1970: 1_775_060_000)
        collector.collect(store: store, now: now)
        collector.collect(store: store, now: now.addingTimeInterval(60))

        XCTAssertEqual(store.checkpoint(source: "codex", location: mainPath)?.parserVersion, CodexUsageCollector.parserVersion)
        XCTAssertEqual(store.checkpoint(source: "codex", location: mainPath)?.complete, true)

        let buckets = store.usageBuckets(query: UsageQuery(sources: [.codex]))
        XCTAssertEqual(buckets.count, 3)
        XCTAssertEqual(buckets[0].project, "/Users/alice/work/codex-main")
        XCTAssertEqual(buckets[1].project, "/Users/alice/work/codex-switched")
        XCTAssertEqual(buckets[2].project, "/Users/alice/work/child-worktree")
    }

    // MARK: - 7. OpenCode Collector (with & without session tables)

    func testOpenCodeCollectorSessionDirectoryAndSchemaCompatibility() throws {
        let root = try makeTempDir("TokSpeedOpenCodeProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let tBase: Int64 = 1_775_000_000_000

        // A) Full DB with session_v2.directory and session.directory
        let fullDBPath = root.appendingPathComponent("opencode-full.db").path
        var db1: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fullDBPath, &db1), SQLITE_OK)
        try execSQL(db1, """
            CREATE TABLE session_v2 (id TEXT PRIMARY KEY, directory TEXT, time_updated INTEGER);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, data TEXT NOT NULL);
            CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, time_updated INTEGER);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, data TEXT NOT NULL);
            INSERT INTO session_v2 VALUES ('sv2-1', '/Users/alice/work/oc-v2/', \(tBase));
            INSERT INTO session VALUES ('sv1-1', 'file:///Users/alice/work/oc%20v1/', \(tBase));
            INSERT INTO session_message VALUES
                ('m-v2', 'sv2-1', 'assistant', '{"model":{"id":"claude-sonnet-4"},"time":{"completed":\(tBase + 1000)},"tokens":{"input":300,"output":90,"cache":{"read":100}}}');
            INSERT INTO message VALUES
                ('m-v1', 'sv1-1', '{"role":"assistant","modelID":"gpt-5","time":{"completed":\(tBase + 2000)},"tokens":{"input":200,"output":60}}');
            """)
        sqlite3_close_v2(db1)

        let store1 = HistoryStore(path: root.appendingPathComponent("history-full.sqlite").path)
        let collector1 = OpenCodeUsageCollector(path: fullDBPath)
        let report1 = collector1.collectWithReport(store: store1, now: Date(timeIntervalSince1970: 1_775_001_000))
        XCTAssertEqual(report1.usagePhase, .ok)
        XCTAssertEqual(store1.checkpoint(source: "opencode", location: fullDBPath)?.parserVersion, OpenCodeUsageCollector.parserVersion)
        let byScope = Dictionary(uniqueKeysWithValues: store1.usageBuckets(query: UsageQuery(sources: [.opencode])).map { ($0.scope, $0) })
        XCTAssertEqual(byScope["opencode:sv2-1:m-v2"]?.project, "/Users/alice/work/oc-v2")
        XCTAssertEqual(byScope["opencode:sv1-1:m-v1"]?.project, "/Users/alice/work/oc v1")

        // B) Message-only fixture (NO session_v2 or session table) -> must succeed with project == nil
        let minimalDBPath = root.appendingPathComponent("opencode-minimal.db").path
        var db2: OpaquePointer?
        XCTAssertEqual(sqlite3_open(minimalDBPath, &db2), SQLITE_OK)
        try execSQL(db2, """
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, data TEXT NOT NULL);
            INSERT INTO session_message VALUES
                ('m-only', 's-missing', 'assistant', '{"model":{"id":"claude-sonnet-4"},"time":{"completed":\(tBase + 3000)},"tokens":{"input":150,"output":45}}');
            """)
        sqlite3_close_v2(db2)

        let store2 = HistoryStore(path: root.appendingPathComponent("history-min.sqlite").path)
        let collector2 = OpenCodeUsageCollector(path: minimalDBPath)
        let report2 = collector2.collectWithReport(store: store2, now: Date(timeIntervalSince1970: 1_775_001_000))
        XCTAssertEqual(report2.usagePhase, .ok)
        let minBuckets = store2.usageBuckets(query: UsageQuery(sources: [.opencode]))
        XCTAssertEqual(minBuckets.count, 1)
        XCTAssertNil(minBuckets[0].project)
    }

    // MARK: - 8. Antigravity Collector (with & without workspace_uri column)

    func testAntigravityCollectorWorkspaceColumnDetectionAndCompatibility() throws {
        let root = try makeTempDir("TokSpeedAntigravityProject")
        defer { try? FileManager.default.removeItem(at: root) }

        func makeStepMetadataBlob(timestampSec: UInt64, model: String, input: UInt64, output: UInt64, respID: String) -> Data {
            var usage = Data()
            usage.append(protoFieldVarint(2, input))
            usage.append(protoFieldVarint(3, output))
            usage.append(protoFieldVarint(10, output))
            usage.append(protoFieldString(11, respID))

            let created = protoFieldVarint(1, timestampSec)
            let modelMsg = protoFieldString(12, model)

            var step = Data()
            step.append(protoFieldBytes(1, created))
            step.append(protoFieldBytes(9, usage))
            step.append(protoFieldBytes(24, modelMsg))
            return step
        }

        func createConversationDB(at path: String, blob: Data) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
            defer { sqlite3_close_v2(db) }
            try execSQL(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);")
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, metadata) VALUES (0, ?)", -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            blob.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        // A) Root WITH workspace_uri and cwd columns
        let rootWithWS = root.appendingPathComponent("ag-with-ws")
        let convsWithWS = rootWithWS.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convsWithWS, withIntermediateDirectories: true)
        let id1 = UUID().uuidString.lowercased()
        let id2 = UUID().uuidString.lowercased()
        try createConversationDB(
            at: convsWithWS.appendingPathComponent("\(id1).db").path,
            blob: makeStepMetadataBlob(timestampSec: 1_775_000_100, model: "gemini-2.5-pro", input: 400, output: 120, respID: "resp-ag-1")
        )
        try createConversationDB(
            at: convsWithWS.appendingPathComponent("\(id2).db").path,
            blob: makeStepMetadataBlob(timestampSec: 1_775_000_200, model: "gemini-2.5-pro", input: 300, output: 80, respID: "resp-ag-2")
        )
        var sumDB1: OpaquePointer?
        XCTAssertEqual(sqlite3_open(rootWithWS.appendingPathComponent("conversation_summaries.db").path, &sumDB1), SQLITE_OK)
        try execSQL(sumDB1, """
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uri TEXT, cwd TEXT);
            INSERT INTO conversation_summaries VALUES ('\(id1)', 'file:///Users/alice/work/My%20App/', NULL);
            INSERT INTO conversation_summaries VALUES ('\(id2)', NULL, '/Users/alice/work/fallback-cwd/');
            """)
        sqlite3_close_v2(sumDB1)

        let store1 = HistoryStore(path: root.appendingPathComponent("ag-history-1.sqlite").path)
        let collector1 = AntigravityUsageCollector(roots: { [rootWithWS.path] })
        let report1 = collector1.collectWithReport(store: store1, now: Date(timeIntervalSince1970: 1_775_001_000))
        XCTAssertEqual(report1.usagePhase, .ok)
        let byScope1 = Dictionary(uniqueKeysWithValues: store1.usageBuckets(query: UsageQuery(sources: [.antigravity])).map { ($0.scope, $0) })
        XCTAssertEqual(byScope1["response:resp-ag-1"]?.project, "/Users/alice/work/My App")
        XCTAssertEqual(byScope1["response:resp-ag-2"]?.project, "/Users/alice/work/fallback-cwd")
        XCTAssertEqual(
            store1.checkpoint(source: "antigravity", location: convsWithWS.appendingPathComponent("\(id1).db").path)?.parserVersion,
            AntigravityUsageCollector.parserVersion
        )

        // B) Root with single-column conversation_summaries(conversation_id) fixture
        let rootMinimal = root.appendingPathComponent("ag-minimal")
        let convsMin = rootMinimal.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: convsMin, withIntermediateDirectories: true)
        let id3 = UUID().uuidString.lowercased()
        try createConversationDB(
            at: convsMin.appendingPathComponent("\(id3).db").path,
            blob: makeStepMetadataBlob(timestampSec: 1_775_000_300, model: "gemini-2.5-pro", input: 250, output: 60, respID: "resp-ag-3")
        )
        var sumDB2: OpaquePointer?
        XCTAssertEqual(sqlite3_open(rootMinimal.appendingPathComponent("conversation_summaries.db").path, &sumDB2), SQLITE_OK)
        try execSQL(sumDB2, """
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY);
            INSERT INTO conversation_summaries VALUES ('\(id3)');
            """)
        sqlite3_close_v2(sumDB2)

        let store2 = HistoryStore(path: root.appendingPathComponent("ag-history-2.sqlite").path)
        let collector2 = AntigravityUsageCollector(roots: { [rootMinimal.path] })
        let report2 = collector2.collectWithReport(store: store2, now: Date(timeIntervalSince1970: 1_775_001_000))
        XCTAssertEqual(report2.usagePhase, .ok)
        let buckets2 = store2.usageBuckets(query: UsageQuery(sources: [.antigravity]))
        XCTAssertEqual(buckets2.count, 1)
        XCTAssertNil(buckets2[0].project)
    }

    // MARK: - 9. Gemini CLI Collector (.project_root, projects.json, header cwd, slug vs 64-hex hash)

    func testGeminiCollectorProjectResolutionPrecedenceAndHashHandling() throws {
        let root = try makeTempDir("TokSpeedGeminiProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let geminiRoot = root.appendingPathComponent(".gemini")
        let tmpRoot = geminiRoot.appendingPathComponent("tmp")

        let hashWithMarker = String(repeating: "a", count: 64)
        let hashInProjectsJSON = String(repeating: "b", count: 64)
        let hashUnknown = String(repeating: "c", count: 64)
        let hashWithHeaderCwd = String(repeating: "d", count: 64)
        let readableSlug = "tokspeed-cli"

        // projects.json mapping (official path -> dir format)
        try FileManager.default.createDirectory(at: geminiRoot, withIntermediateDirectories: true)
        let projectsJSON = try jsonLine([
            "projects": [
                "/Users/alice/work/mapped-from-json/": hashInProjectsJSON
            ]
        ])
        try projectsJSON.write(
            to: geminiRoot.appendingPathComponent("projects.json"),
            atomically: true,
            encoding: .utf8
        )

        func writeGeminiSession(dir: String, sessionID: String, msgID: String, headerExtra: [String: Any] = [:], markerRoot: String? = nil) throws {
            let dirURL = tmpRoot.appendingPathComponent(dir)
            let chatsURL = dirURL.appendingPathComponent("chats")
            try FileManager.default.createDirectory(at: chatsURL, withIntermediateDirectories: true)
            if let markerRoot {
                try (markerRoot + "\n").write(
                    to: dirURL.appendingPathComponent(".project_root"),
                    atomically: true,
                    encoding: .utf8
                )
            }
            var header: [String: Any] = [
                "sessionId": sessionID,
                "startTime": "2026-04-02T10:00:00Z"
            ]
            for (k, v) in headerExtra { header[k] = v }
            let msg: [String: Any] = [
                "id": msgID,
                "type": "gemini",
                "timestamp": "2026-04-02T10:01:00Z",
                "model": "gemini-2.5-pro",
                "tokens": ["input": 400, "cached": 100, "output": 80, "thoughts": 20, "total": 500]
            ]
            try writeLines([try jsonLine(header), try jsonLine(msg)],
                           to: chatsURL.appendingPathComponent("session-\(sessionID).jsonl").path)
        }

        try writeGeminiSession(
            dir: hashWithMarker, sessionID: "s-marker", msgID: "m1",
            markerRoot: "/Users/alice/work/from-marker/"
        )
        try writeGeminiSession(
            dir: hashInProjectsJSON, sessionID: "s-json", msgID: "m2"
        )
        try writeGeminiSession(
            dir: hashWithHeaderCwd, sessionID: "s-header", msgID: "m3",
            headerExtra: ["projectRoot": "/Users/alice/work/from-header/"]
        )
        try writeGeminiSession(
            dir: readableSlug, sessionID: "s-slug", msgID: "m4"
        )
        try writeGeminiSession(
            dir: hashUnknown, sessionID: "s-unknown", msgID: "m5"
        )

        let store = HistoryStore(path: root.appendingPathComponent("gemini-history.sqlite").path)
        let collector = GeminiUsageCollector(root: geminiRoot.path)
        let report = collector.collectWithReport(store: store, now: Date(timeIntervalSince1970: 1_775_100_000))
        XCTAssertEqual(report.usagePhase, .ok)

        let byScope = Dictionary(uniqueKeysWithValues: store.usageBuckets(query: UsageQuery(sources: [.gemini])).map { ($0.scope, $0) })
        XCTAssertEqual(byScope["gemini:s-marker:m1"]?.project, "/Users/alice/work/from-marker")
        XCTAssertEqual(byScope["gemini:s-json:m2"]?.project, "/Users/alice/work/mapped-from-json")
        XCTAssertEqual(byScope["gemini:s-header:m3"]?.project, "/Users/alice/work/from-header")
        XCTAssertEqual(byScope["gemini:s-slug:m4"]?.project, "tokspeed-cli")
        XCTAssertNil(byScope["gemini:s-unknown:m5"]?.project, "Unknown 64-hex hash must remain unclassified (nil)")
        XCTAssertEqual(GeminiUsageCollector.parserVersion, "2")
    }

    // MARK: - 10. Pi Collector (session header cwd persisted across 4 MiB chunks)

    func testPiCollectorExtractsSessionCwdAcrossChunks() throws {
        let root = try makeTempDir("TokSpeedPiProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsDir = root.appendingPathComponent("pi-sessions")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let sessionPath = sessionsDir.appendingPathComponent("pi-chunked.jsonl").path
        var lines: [String] = [
            try jsonLine([
                "type": "session",
                "id": "pi-sess-1",
                "cwd": "/Users/alice/work/pi-repo/",
                "timestamp": "2026-04-03T10:00:00Z"
            ])
        ]
        let pad = try jsonLine([
            "type": "note",
            "payload": String(repeating: "z", count: 8000)
        ])
        for _ in 0..<560 { lines.append(pad) } // > 4 MiB
        lines.append(try jsonLine([
            "type": "message",
            "id": "pi-msg-1",
            "timestamp": "2026-04-03T10:01:00Z",
            "message": [
                "role": "assistant",
                "model": "claude-sonnet-4",
                "usage": ["input": 250, "cacheRead": 100, "output": 75]
            ]
        ]))
        lines.append(try jsonLine([
            "type": "compaction",
            "id": "pi-aux-1",
            "timestamp": "2026-04-03T10:02:00Z",
            "model": "claude-sonnet-4",
            "usage": ["input": 100, "output": 20]
        ]))
        try writeLines(lines, to: sessionPath)

        let store = HistoryStore(path: root.appendingPathComponent("pi-history.sqlite").path)
        let collector = PiUsageCollector(sessionsDir: sessionsDir.path)
        let now = Date(timeIntervalSince1970: 1_775_200_000)
        collector.collect(store: store, now: now)
        collector.collect(store: store, now: now.addingTimeInterval(60))

        let cp = store.checkpoint(source: PiUsageCollector.checkpointSource, location: sessionPath)
        XCTAssertEqual(cp?.parserVersion, PiUsageCollector.parserVersion)
        XCTAssertEqual(cp?.complete, true)

        let byScope = Dictionary(uniqueKeysWithValues: store.usageBuckets(query: UsageQuery(sources: [.pi])).map { ($0.scope, $0) })
        XCTAssertEqual(byScope["pi:pi-sess-1:pi-msg-1"]?.project, "/Users/alice/work/pi-repo")
        XCTAssertEqual(byScope["pi:pi-sess-1:pi-aux-1"]?.project, "/Users/alice/work/pi-repo")
    }

    // MARK: - 11. Qwen Code Collector (inline cwd across chunks, .project_root, readable dir vs 64-hex, legacy JSON)

    func testQwenCollectorExtractsCwdAcrossChunksAndFallbacks() throws {
        let root = try makeTempDir("TokSpeedQwenProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let qwenHome = root.appendingPathComponent(".qwen")

        // A) JSONL with cwd on initial user line, > 4 MiB padding, assistant without cwd
        let chunkChats = qwenHome.appendingPathComponent("projects/ignored-dir/chats")
        try FileManager.default.createDirectory(at: chunkChats, withIntermediateDirectories: true)
        let chunkPath = chunkChats.appendingPathComponent("sess-chunk.jsonl").path
        var lines: [String] = [
            try jsonLine([
                "type": "user",
                "sessionId": "qwen-chunk",
                "cwd": "/Users/alice/work/qwen-live/",
                "timestamp": "2026-04-04T10:00:00Z",
                "message": ["content": "hello"]
            ])
        ]
        let pad = try jsonLine([
            "type": "system",
            "subtype": "note",
            "payload": String(repeating: "q", count: 8000)
        ])
        for _ in 0..<560 { lines.append(pad) } // > 4 MiB
        lines.append(try jsonLine([
            "type": "assistant",
            "uuid": "q-msg-1",
            "sessionId": "qwen-chunk",
            "model": "qwen3-coder-plus",
            "timestamp": "2026-04-04T10:01:00Z",
            "usageMetadata": ["promptTokenCount": 300, "candidatesTokenCount": 90, "cachedContentTokenCount": 120]
        ]))
        try writeLines(lines, to: chunkPath)

        // B) JSONL without cwd: .project_root fallback & readable dir fallback & unknown 64-hex hash -> nil
        let hashWithRoot = String(repeating: "e", count: 64)
        let hashWithRootDir = qwenHome.appendingPathComponent("projects/\(hashWithRoot)")
        try FileManager.default.createDirectory(at: hashWithRootDir.appendingPathComponent("chats"), withIntermediateDirectories: true)
        try "/Users/alice/work/qwen-marker/\n".write(
            to: hashWithRootDir.appendingPathComponent(".project_root"),
            atomically: true,
            encoding: .utf8
        )
        try writeLines([
            try jsonLine([
                "type": "assistant",
                "uuid": "q-marker",
                "sessionId": "qwen-marker",
                "model": "qwen3-coder-plus",
                "timestamp": "2026-04-04T10:02:00Z",
                "usageMetadata": ["promptTokenCount": 100, "candidatesTokenCount": 40]
            ])
        ], to: hashWithRootDir.appendingPathComponent("chats/m.jsonl").path)

        let hashBare = String(repeating: "f", count: 64)
        let hashBareChats = qwenHome.appendingPathComponent("projects/\(hashBare)/chats")
        try FileManager.default.createDirectory(at: hashBareChats, withIntermediateDirectories: true)
        try writeLines([
            try jsonLine([
                "type": "assistant",
                "uuid": "q-bare",
                "sessionId": "qwen-bare",
                "model": "qwen3-coder-plus",
                "timestamp": "2026-04-04T10:03:00Z",
                "usageMetadata": ["promptTokenCount": 100, "candidatesTokenCount": 40]
            ])
        ], to: hashBareChats.appendingPathComponent("b.jsonl").path)

        // C) Legacy JSON under tmp/<readable-dir>/chats/session-*.json
        let legacyChats = qwenHome.appendingPathComponent("tmp/qwen-legacy-repo/chats")
        try FileManager.default.createDirectory(at: legacyChats, withIntermediateDirectories: true)
        let legacyPath = legacyChats.appendingPathComponent("session-old.json").path
        let legacyPayload = try jsonLine([
            "sessionId": "qwen-legacy",
            "startTime": "2026-04-04T09:00:00Z",
            "messages": [
                [
                    "id": "leg-1",
                    "type": "assistant",
                    "timestamp": "2026-04-04T09:01:00Z",
                    "model": "qwen3-coder-plus",
                    "tokens": ["input": 150, "output": 50]
                ]
            ]
        ])
        try legacyPayload.write(toFile: legacyPath, atomically: true, encoding: .utf8)

        let store = HistoryStore(path: root.appendingPathComponent("qwen-history.sqlite").path)
        let collector = QwenUsageCollector(home: qwenHome.path)
        let now = Date(timeIntervalSince1970: 1_775_300_000)
        collector.collect(store: store, now: now)
        collector.collect(store: store, now: now.addingTimeInterval(60))

        XCTAssertEqual(
            store.checkpoint(source: QwenUsageCollector.checkpointSource, location: chunkPath)?.parserVersion,
            QwenUsageCollector.jsonlParserVersion
        )
        XCTAssertEqual(
            store.checkpoint(source: QwenUsageCollector.checkpointSource, location: legacyPath)?.parserVersion,
            QwenUsageCollector.legacyParserVersion
        )

        let byScope = Dictionary(uniqueKeysWithValues: store.usageBuckets(query: UsageQuery(sources: [.qwen])).map { ($0.scope, $0) })
        XCTAssertEqual(byScope["qwen:qwen-chunk:q-msg-1"]?.project, "/Users/alice/work/qwen-live")
        XCTAssertEqual(byScope["qwen:qwen-marker:q-marker"]?.project, "/Users/alice/work/qwen-marker")
        XCTAssertNil(byScope["qwen:qwen-bare:q-bare"]?.project)
        XCTAssertEqual(byScope["qwen:qwen-legacy:leg-1"]?.project, "qwen-legacy-repo")
    }

    // MARK: - 12. Hermes & Cursor Honesty (Unclassified / Privacy Redline)

    func testHermesAndCursorRemainHonestUnclassified() throws {
        let root = try makeTempDir("TokSpeedHonestNilProject")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HistoryStore(path: root.appendingPathComponent("history.sqlite").path)

        // Cursor hook JSONL (strictly whitelisted without workspace_roots / cwd)
        let cursorLog = root.appendingPathComponent("cursor.jsonl").path
        try writeLines([
            try jsonLine([
                "event": "stop",
                "status": "completed",
                "received_unix_ns": 1_775_400_000_000_000_000 as Int64,
                "model": "claude-sonnet-4",
                "ids": ["conversation_id": "conv-1", "generation_id": "gen-1"],
                "measurements": ["input_tokens": 200, "output_tokens": 60]
            ])
        ], to: cursorLog)
        CursorUsageCollector(path: cursorLog).collect(store: store, now: Date(timeIntervalSince1970: 1_775_400_010))

        // Hermes hook JSONL
        let hermesHome = root.appendingPathComponent("hermes")
        let hermesHookURL = HermesReader.logURL(home: hermesHome.path)
        try FileManager.default.createDirectory(at: hermesHookURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeLines([
            try jsonLine([
                "v": 1,
                "session": String(repeating: "a", count: 64),
                "request": String(repeating: "b", count: 64),
                "model": "gpt-5",
                "ended_at": 1_775_400_005.0,
                "input": 300,
                "output": 80
            ])
        ], to: hermesHookURL.path)
        HermesUsageCollector(home: hermesHome.path).collect(store: store, now: Date(timeIntervalSince1970: 1_775_400_010))

        let cursorBuckets = store.usageBuckets(query: UsageQuery(sources: [.cursor]))
        let hermesBuckets = store.usageBuckets(query: UsageQuery(sources: [.hermes]))
        XCTAssertEqual(cursorBuckets.count, 1)
        XCTAssertEqual(hermesBuckets.count, 1)
        XCTAssertNil(try XCTUnwrap(cursorBuckets.first).project)
        XCTAssertNil(try XCTUnwrap(hermesBuckets.first).project)
    }
}
