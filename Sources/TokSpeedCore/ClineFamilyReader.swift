import Foundation

// MARK: - Cline / Roo Code / Kilo Code Family Configuration

struct ClineFamilyConfig: Equatable {
    let source: SourceMode
    let displayName: String
    let extensionID: String
    let fallbackSymbol: String
    let logoName: String
    let palette: SourceColorPalette
    let tasksDirEnvVar: String

    static let cline = ClineFamilyConfig(
        source: .cline,
        displayName: "Cline",
        extensionID: "saoudrizwan.claude-dev",
        fallbackSymbol: "terminal.fill",
        logoName: "cline",
        palette: SourceColorPalette(
            dark: SourceRGB(red: 0.96, green: 0.44, blue: 0.48),
            light: SourceRGB(red: 0.79, green: 0.16, blue: 0.22)
        ),
        tasksDirEnvVar: "CLINE_TASKS_DIR"
    )

    static let roocode = ClineFamilyConfig(
        source: .roocode,
        displayName: "Roo Code",
        extensionID: "rooveterinaryinc.roo-cline",
        fallbackSymbol: "bolt.horizontal.fill",
        logoName: "roocode",
        palette: SourceColorPalette(
            dark: SourceRGB(red: 0.52, green: 0.60, blue: 1.00),
            light: SourceRGB(red: 0.26, green: 0.34, blue: 0.86)
        ),
        tasksDirEnvVar: "ROOCODE_TASKS_DIR"
    )

    static let kilocode = ClineFamilyConfig(
        source: .kilocode,
        displayName: "Kilo Code",
        extensionID: "kilocode.kilo-code",
        fallbackSymbol: "sparkles",
        logoName: "kilocode",
        palette: SourceColorPalette(
            dark: SourceRGB(red: 0.92, green: 0.80, blue: 0.30),
            light: SourceRGB(red: 0.62, green: 0.50, blue: 0.04)
        ),
        tasksDirEnvVar: "KILOCODE_TASKS_DIR"
    )

    static let all: [ClineFamilyConfig] = [.cline, .roocode, .kilocode]

    /// VS Code family extension install directories under the user's home directory.
    /// Deliberately excludes `globalStorage/<ext-id>`, `~/.roo`, and `~/.kilocode`
    /// so leftover state/logs from uninstalled extensions are never treated as installs.
    static let extensionInstallSubdirs: [String] = [
        ".vscode/extensions",
        ".vscode-insiders/extensions",
        ".cursor/extensions",
        ".windsurf/extensions",
        ".vscode-oss/extensions",
        ".positron/extensions",
        ".trae/extensions",
        ".trae-cn/extensions",
        ".antigravity/extensions",
        ".antigravity-ide/extensions"
    ]

    /// Strictly checks whether a VS Code extension `<extensionID>-*` is installed
    /// by requiring a matching directory containing a regular `package.json` file.
    static func isExtensionInstalled(extensionID: String, context: InstallDetectionContext) -> Bool {
        let prefix = extensionID.lowercased() + "-"
        for subdir in extensionInstallSubdirs {
            let extRoot = (context.home as NSString).appendingPathComponent(subdir)
            guard let entries = try? context.fileManager.contentsOfDirectory(atPath: extRoot) else {
                continue
            }
            for entry in entries {
                guard entry.lowercased().hasPrefix(prefix), entry.count > prefix.count else {
                    continue
                }
                let entryPath = (extRoot as NSString).appendingPathComponent(entry)
                var entryIsDir: ObjCBool = false
                guard context.fileManager.fileExists(atPath: entryPath, isDirectory: &entryIsDir),
                      entryIsDir.boolValue else {
                    continue
                }
                let packageJSON = (entryPath as NSString).appendingPathComponent("package.json")
                var pkgIsDir: ObjCBool = false
                if context.fileManager.fileExists(atPath: packageJSON, isDirectory: &pkgIsDir),
                   !pkgIsDir.boolValue {
                    return true
                }
            }
        }
        return false
    }
}

// MARK: - Shared Read-Only Parser

enum ClineFamilyParser {
    static let maxJSONFileBytes = 64 * 1024 * 1024
    private static let minEpochSeconds: Double = 946_684_800 // 2000-01-01T00:00:00Z
    private static let maxEpochSeconds: Double = 4_102_444_800 // 2100-01-01T00:00:00Z

    struct EditorAppSpec: Equatable {
        let id: String
        let appSupportFolder: String
    }

    static let supportedEditors: [EditorAppSpec] = [
        EditorAppSpec(id: "vscode", appSupportFolder: "Code"),
        EditorAppSpec(id: "vscode-insiders", appSupportFolder: "Code - Insiders"),
        EditorAppSpec(id: "cursor", appSupportFolder: "Cursor"),
        EditorAppSpec(id: "windsurf", appSupportFolder: "Windsurf"),
        EditorAppSpec(id: "vscodium", appSupportFolder: "VSCodium"),
        EditorAppSpec(id: "positron", appSupportFolder: "Positron"),
        EditorAppSpec(id: "trae", appSupportFolder: "Trae"),
        EditorAppSpec(id: "trae-cn", appSupportFolder: "Trae CN"),
        EditorAppSpec(id: "antigravity", appSupportFolder: "Antigravity")
    ]

    struct TaskRoot: Equatable {
        let editorID: String
        let path: String
    }

    /// Composite file stamp for a task directory covering its required `ui_messages.json`
    /// plus optional metadata/history files used to enrich model and workspace attribution.
    struct TaskStamp: Equatable {
        let uiMessages: LocalFileStamp
        let taskMetadata: LocalFileStamp?
        let historyItem: LocalFileStamp?
        let conversationHistory: LocalFileStamp?

        init?(taskDirectory: String) {
            let uiPath = (taskDirectory as NSString).appendingPathComponent("ui_messages.json")
            guard let ui = LocalFileStamp(uiPath) else { return nil }
            self.uiMessages = ui
            self.taskMetadata = LocalFileStamp((taskDirectory as NSString).appendingPathComponent("task_metadata.json"))
            self.historyItem = LocalFileStamp((taskDirectory as NSString).appendingPathComponent("history_item.json"))
            self.conversationHistory = LocalFileStamp((taskDirectory as NSString).appendingPathComponent("api_conversation_history.json"))
        }

        var fingerprint: String {
            [
                uiMessages.fingerprint,
                taskMetadata?.fingerprint ?? "-",
                historyItem?.fingerprint ?? "-",
                conversationHistory?.fingerprint ?? "-"
            ].joined(separator: "|")
        }

        var latestModifiedAt: Date {
            func modifiedDate(_ stamp: LocalFileStamp) -> Date {
                Date(timeIntervalSince1970: Double(stamp.modifiedSeconds) + Double(stamp.modifiedNanos) / 1e9)
            }
            var latest = modifiedDate(uiMessages)
            if let s = taskMetadata { latest = max(latest, modifiedDate(s)) }
            if let s = historyItem { latest = max(latest, modifiedDate(s)) }
            if let s = conversationHistory { latest = max(latest, modifiedDate(s)) }
            return latest
        }
    }

    struct DiscoveredTask: Equatable {
        let editorID: String
        let taskID: String
        let directoryPath: String
        let stamp: TaskStamp

        var uiMessagesPath: String {
            (directoryPath as NSString).appendingPathComponent("ui_messages.json")
        }

        var taskMetadataPath: String {
            (directoryPath as NSString).appendingPathComponent("task_metadata.json")
        }

        var historyItemPath: String {
            (directoryPath as NSString).appendingPathComponent("history_item.json")
        }

        var conversationHistoryPath: String {
            (directoryPath as NSString).appendingPathComponent("api_conversation_history.json")
        }

        var latestModifiedAt: Date { stamp.latestModifiedAt }
    }

    struct ParsedTask: Equatable {
        let editorID: String
        let taskID: String
        let latestModel: String
        let project: String?
        let buckets: [UsageBucket]
    }

    private struct ModelUsageEntry {
        let tsMs: Int64
        let modelID: String
        let originalIndex: Int
    }

    private struct TaskMetadataInfo {
        let timedModels: [ModelUsageEntry]
        let untimedModel: String?
        let topLevelModel: String?
        let project: String?
    }

    private struct HistoryItemInfo {
        let model: String?
        let project: String?
    }

    private enum ReadResult {
        case data(Data)
        case empty
        case oversized
        case ioError
    }

    static func defaultTaskRoots(
        for config: ClineFamilyConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: String = NSHomeDirectory()
    ) -> [TaskRoot] {
        if let customTasksDir = nonEmptyString(environment[config.tasksDirEnvVar]) {
            let expanded = (customTasksDir as NSString).expandingTildeInPath
            return [TaskRoot(editorID: "custom", path: expanded)]
        }
        let appSupportRoot: String
        if let customAppSupport = nonEmptyString(environment["TOKSPEED_VSCODE_APP_SUPPORT_DIR"]) {
            appSupportRoot = (customAppSupport as NSString).expandingTildeInPath
        } else {
            appSupportRoot = (userHome as NSString).appendingPathComponent("Library/Application Support")
        }
        return taskRoots(for: config, appSupportRoot: appSupportRoot)
    }

    static func taskRoots(for config: ClineFamilyConfig, appSupportRoot: String) -> [TaskRoot] {
        supportedEditors.map { editor in
            let editorRoot = (appSupportRoot as NSString).appendingPathComponent(editor.appSupportFolder)
            let userRoot = (editorRoot as NSString).appendingPathComponent("User")
            let storageRoot = (userRoot as NSString).appendingPathComponent("globalStorage")
            let extRoot = (storageRoot as NSString).appendingPathComponent(config.extensionID)
            let tasksPath = (extRoot as NSString).appendingPathComponent("tasks")
            return TaskRoot(editorID: editor.id, path: tasksPath)
        }
    }

    /// Read-only discovery of task directories containing `ui_messages.json`.
    /// Never creates lock files or mutates editor storage directories.
    static func discoverTasks(in roots: [TaskRoot]) -> [DiscoveredTask] {
        let fm = FileManager.default
        var seenCanonical = Set<String>()
        var tasks: [DiscoveredTask] = []

        for root in roots {
            var rootIsDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &rootIsDir),
                  rootIsDir.boolValue,
                  let entries = try? fm.contentsOfDirectory(atPath: root.path) else {
                continue
            }

            for taskID in entries where !taskID.hasPrefix(".") {
                let taskDirPath = (root.path as NSString).appendingPathComponent(taskID)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: taskDirPath, isDirectory: &isDir),
                      isDir.boolValue,
                      let stamp = TaskStamp(taskDirectory: taskDirPath) else {
                    continue
                }
                let canonical = URL(fileURLWithPath: taskDirPath).resolvingSymlinksInPath().path
                guard seenCanonical.insert(canonical).inserted else { continue }
                tasks.append(DiscoveredTask(
                    editorID: root.editorID,
                    taskID: taskID,
                    directoryPath: taskDirPath,
                    stamp: stamp
                ))
            }
        }
        return tasks
    }

    /// Parses one Cline/Roo/Kilo task directory strictly read-only.
    /// Returns `nil` when `ui_messages.json` exceeds `maxJSONFileBytes` or cannot be read.
    static func parseTask(
        _ task: DiscoveredTask,
        config: ClineFamilyConfig,
        maxJSONFileBytes: Int = maxJSONFileBytes
    ) -> ParsedTask? {
        let uiRead = readFileBounded(at: task.uiMessagesPath, maxBytes: maxJSONFileBytes)
        let uiData: Data
        switch uiRead {
        case .oversized, .ioError:
            return nil
        case .empty:
            return ParsedTask(
                editorID: task.editorID,
                taskID: task.taskID,
                latestModel: "",
                project: nil,
                buckets: []
            )
        case .data(let data):
            uiData = data
        }

        guard let messages = (try? JSONSerialization.jsonObject(with: uiData)) as? [[String: Any]] else {
            return ParsedTask(
                editorID: task.editorID,
                taskID: task.taskID,
                latestModel: "",
                project: nil,
                buckets: []
            )
        }

        let metadataInfo = task.stamp.taskMetadata != nil
            ? readTaskMetadata(at: task.taskMetadataPath, maxBytes: maxJSONFileBytes)
            : nil
        let historyInfo = task.stamp.historyItem != nil
            ? readHistoryItem(at: task.historyItemPath, maxBytes: maxJSONFileBytes)
            : nil

        // Project priority: history_item.json -> task_metadata.json -> api_conversation_history.json (<environment_details> CWD only).
        var project = historyInfo?.project ?? metadataInfo?.project
        if project == nil, task.stamp.conversationHistory != nil {
            project = extractProjectFromConversationHistory(
                at: task.conversationHistoryPath,
                maxBytes: maxJSONFileBytes
            )
        }

        var ordinalByTsMs: [Int64: Int] = [:]
        var buckets: [UsageBucket] = []
        var latestModel = ""

        for row in messages {
            guard (row["type"] as? String) == "say",
                  (row["say"] as? String) == "api_req_started" else {
                continue
            }
            // Never fabricate timestamps from file mtime; skip entries without a valid `ts`.
            guard let tsMs = parseTimestampMs(row["ts"]) else {
                continue
            }
            let sameTsOrdinal = ordinalByTsMs[tsMs, default: 0]
            ordinalByTsMs[tsMs] = sameTsOrdinal + 1

            guard let info = parseApiReqInfo(row["text"]) else {
                continue
            }

            let tokensInOpt = optionalInt64(info, "tokensIn")
            let tokensOutOpt = optionalInt64(info, "tokensOut")
            let cacheReadsOpt = optionalInt64(info, "cacheReads")
            let cacheWritesOpt = optionalInt64(info, "cacheWrites")
            let costOpt = optionalFiniteDouble(info, "cost")

            let input = max(0, tokensInOpt ?? 0)
            let inputReported = (tokensInOpt != nil)
            let output = max(0, tokensOutOpt ?? 0)
            let cacheReads = cacheReadsOpt.map { max(0, $0) }
            let cacheWrites = cacheWritesOpt.map { max(0, $0) }
            let cachedInput: Int64?
            if cacheReads == nil && cacheWrites == nil {
                cachedInput = nil
            } else {
                cachedInput = clampedAdd(cacheReads ?? 0, cacheWrites ?? 0)
            }

            guard input > 0 || output > 0 else {
                continue
            }

            let hasCancelReason = nonEmptyString(info["cancelReason"]) != nil
            let hasStreamingFailed = nonEmptyString(info["streamingFailedMessage"]) != nil
            let hasActiveRetry = (info["retryStatus"] != nil && !(info["retryStatus"] is NSNull))
            let complete = !hasCancelReason
                && !hasStreamingFailed
                && !(hasActiveRetry && costOpt == nil)
                && (costOpt != nil || output > 0)

            let model = resolveModel(
                forRequestTsMs: tsMs,
                metadata: metadataInfo,
                historyItem: historyInfo
            )
            if !model.isEmpty {
                latestModel = model
            }

            let scope = "\(config.source.rawValue):\(task.editorID)|\(task.taskID)|req|\(tsMs)|\(sameTsOrdinal)"
            let bucketStart = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            let bucket = UsageBucket(
                source: config.source,
                scope: scope,
                model: model,
                kind: .call,
                start: bucketStart,
                input: input,
                inputReported: inputReported,
                cachedInput: cachedInput,
                output: output,
                reasoning: 0,
                total: nil,
                complete: complete,
                project: project
            )
            buckets.append(bucket)
        }

        if latestModel.isEmpty {
            latestModel = metadataInfo?.timedModels.last?.modelID
                ?? metadataInfo?.untimedModel
                ?? historyInfo?.model
                ?? metadataInfo?.topLevelModel
                ?? ""
        }

        return ParsedTask(
            editorID: task.editorID,
            taskID: task.taskID,
            latestModel: latestModel,
            project: project,
            buckets: buckets
        )
    }

    // MARK: - Metadata & Project Extraction (Zero Conversation Leak)

    private static func resolveModel(
        forRequestTsMs reqTsMs: Int64,
        metadata: TaskMetadataInfo?,
        historyItem: HistoryItemInfo?
    ) -> String {
        if let metadata {
            if !metadata.timedModels.isEmpty {
                // Match the most recent model_usage entry with entry.ts <= req.ts;
                // if all entries are later than req.ts, fall back to the first entry.
                var matched: ModelUsageEntry?
                for entry in metadata.timedModels {
                    if entry.tsMs <= reqTsMs {
                        matched = entry
                    } else {
                        break
                    }
                }
                return (matched ?? metadata.timedModels.first)?.modelID ?? ""
            }
            if let untimed = metadata.untimedModel {
                return untimed
            }
        }
        if let historyModel = historyItem?.model {
            return historyModel
        }
        if let topLevel = metadata?.topLevelModel {
            return topLevel
        }
        return ""
    }

    private static func readTaskMetadata(at path: String, maxBytes: Int) -> TaskMetadataInfo? {
        guard case .data(let data) = readFileBounded(at: path, maxBytes: maxBytes),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        let usageList = (root["model_usage"] as? [[String: Any]])
            ?? (root["modelUsage"] as? [[String: Any]])
            ?? []
        var timed: [ModelUsageEntry] = []
        var untimedFallback: String?

        for (idx, entry) in usageList.enumerated() {
            guard let modelID = nonEmptyString(entry["model_id"])
                ?? nonEmptyString(entry["modelId"])
                ?? nonEmptyString(entry["model"]) else {
                continue
            }
            if let tsMs = parseTimestampMs(entry["ts"]) {
                timed.append(ModelUsageEntry(tsMs: tsMs, modelID: modelID, originalIndex: idx))
            } else if untimedFallback == nil {
                untimedFallback = modelID
            }
        }
        timed.sort { lhs, rhs in
            if lhs.tsMs != rhs.tsMs { return lhs.tsMs < rhs.tsMs }
            return lhs.originalIndex < rhs.originalIndex
        }

        let topLevelModel = nonEmptyString(root["modelId"])
            ?? nonEmptyString(root["model_id"])
            ?? nonEmptyString(root["model"])
        let project = extractExplicitProject(from: root)

        return TaskMetadataInfo(
            timedModels: timed,
            untimedModel: untimedFallback,
            topLevelModel: topLevelModel,
            project: project
        )
    }

    private static func readHistoryItem(at path: String, maxBytes: Int) -> HistoryItemInfo? {
        guard case .data(let data) = readFileBounded(at: path, maxBytes: maxBytes),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let model = nonEmptyString(root["modelId"])
            ?? nonEmptyString(root["model_id"])
            ?? nonEmptyString(root["model"])
        let project = extractExplicitProject(from: root)
        return HistoryItemInfo(model: model, project: project)
    }

    /// Extracts ONLY the normalized `# Current Working Directory (<path>)` from
    /// `<environment_details>` inside `user` messages of `api_conversation_history.json`.
    /// Never persists, returns, or logs any conversation text.
    static func extractProjectFromConversationHistory(
        at path: String,
        maxBytes: Int = maxJSONFileBytes
    ) -> String? {
        guard case .data(let data) = readFileBounded(at: path, maxBytes: maxBytes),
              let messages = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return nil
        }
        for msg in messages {
            guard (msg["role"] as? String) == "user" else { continue }
            if let text = msg["content"] as? String {
                if let cwd = extractCWDFromEnvironmentDetails(in: text) {
                    return cwd
                }
            } else if let blocks = msg["content"] as? [[String: Any]] {
                for block in blocks {
                    if let text = block["text"] as? String,
                       let cwd = extractCWDFromEnvironmentDetails(in: text) {
                        return cwd
                    }
                }
            }
        }
        return nil
    }

    static func extractCWDFromEnvironmentDetails(in text: String) -> String? {
        let openTag = "<environment_details>"
        let closeTag = "</environment_details>"
        let headerPrefix = "# Current Working Directory ("

        var searchStart = text.startIndex
        while let openRange = text.range(of: openTag, range: searchStart..<text.endIndex) {
            let blockStart = openRange.upperBound
            let blockEnd: String.Index
            if let closeRange = text.range(of: closeTag, range: blockStart..<text.endIndex) {
                blockEnd = closeRange.lowerBound
                searchStart = closeRange.upperBound
            } else {
                blockEnd = text.endIndex
                searchStart = text.endIndex
            }

            let block = text[blockStart..<blockEnd]
            for rawLine in block.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix(headerPrefix) else { continue }
                let remainder = String(line.dropFirst(headerPrefix.count))
                let rawPath: String
                if let filesRange = remainder.range(of: ") Files", options: [.caseInsensitive, .backwards]) {
                    rawPath = String(remainder[..<filesRange.lowerBound])
                } else if remainder.hasSuffix(")") {
                    rawPath = String(remainder.dropLast())
                } else if let closeParen = remainder.lastIndex(of: ")") {
                    rawPath = String(remainder[..<closeParen])
                } else {
                    continue
                }
                if let normalized = ProjectPathNormalizer.normalize(rawPath) {
                    return normalized
                }
            }
        }
        return nil
    }

    // MARK: - JSON & Primitive Helpers

    private static func readFileBounded(at path: String, maxBytes: Int) -> ReadResult {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return .ioError
        }
        defer { try? handle.close() }
        do {
            let fileSize = try handle.seekToEnd()
            if fileSize > UInt64(maxBytes) {
                return .oversized
            }
            if fileSize == 0 {
                return .empty
            }
            try handle.seek(toOffset: 0)
            guard let data = try handle.readToEnd() else {
                return .empty
            }
            return .data(data)
        } catch {
            return .ioError
        }
    }

    private static func parseApiReqInfo(_ rawText: Any?) -> [String: Any]? {
        if let dict = rawText as? [String: Any] {
            return dict
        }
        guard let text = nonEmptyString(rawText),
              let data = text.data(using: .utf8),
              let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return parsed
    }

    private static func extractExplicitProject(from dict: [String: Any]) -> String? {
        for key in ["workspace", "cwd", "workspaceRoot", "workspace_root", "projectRoot", "project_root"] {
            if let value = ProjectPathNormalizer.normalize(dict[key] as? String) {
                return value
            }
        }
        return nil
    }

    static func parseTimestampMs(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let raw = number.doubleValue
            guard raw.isFinite, raw > 0 else { return nil }
            let objCType = String(cString: number.objCType)
            let isFloat = (objCType == "d" || objCType == "f")
            if raw >= 100_000_000_000 {
                let sec = raw / 1000.0
                guard (minEpochSeconds..<maxEpochSeconds).contains(sec) else { return nil }
                return isFloat ? Int64(raw.rounded()) : number.int64Value
            }
            guard (minEpochSeconds..<maxEpochSeconds).contains(raw) else { return nil }
            return Int64((raw * 1000.0).rounded())
        }
        if let text = nonEmptyString(value) {
            if let raw = Double(text), raw.isFinite, raw > 0 {
                if raw >= 100_000_000_000 {
                    let sec = raw / 1000.0
                    guard (minEpochSeconds..<maxEpochSeconds).contains(sec) else { return nil }
                    return Int64(raw.rounded())
                }
                guard (minEpochSeconds..<maxEpochSeconds).contains(raw) else { return nil }
                return Int64((raw * 1000.0).rounded())
            }
            if let date = ISO8601DateParser.parse(text) {
                let sec = date.timeIntervalSince1970
                guard (minEpochSeconds..<maxEpochSeconds).contains(sec) else { return nil }
                return Int64((sec * 1000.0).rounded())
            }
        }
        return nil
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func optionalInt64(_ dict: [String: Any], _ key: String) -> Int64? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let d = number.doubleValue
            guard d.isFinite else { return nil }
            if d >= Double(Int64.max) { return .max }
            if d <= Double(Int64.min) { return .min }
            let objCType = String(cString: number.objCType)
            if objCType == "d" || objCType == "f" {
                return Int64(d.rounded(.towardZero))
            }
            return number.int64Value
        }
        if let i = raw as? Int64 { return i }
        if let i = raw as? Int { return Int64(i) }
        return nil
    }

    private static func optionalFiniteDouble(_ dict: [String: Any], _ key: String) -> Double? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let d = number.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let i = raw as? Int64 { return Double(i) }
        if let i = raw as? Int { return Double(i) }
        return nil
    }
}

// MARK: - Diagnostic-Only Reader (Usage-Only, Never Fabricates Speed)

/// Cline, Roo Code, and Kilo Code task logs record accurate token counts in
/// `ui_messages.json` (`api_req_started`) but omit response timing (`duration` /
/// `elapsed` / `ttft`). This reader provides read-only task/model diagnostics
/// only and never fabricates or estimates speed samples.
final class ClineFamilyReader: SpeedSourceReader {
    let config: ClineFamilyConfig
    var source: SourceMode { config.source }

    private let taskRootsProvider: () -> [ClineFamilyParser.TaskRoot]
    private let maxJSONFileBytes: Int
    private var cachedTaskPath = ""
    private var cachedTaskStamp: ClineFamilyParser.TaskStamp?

    private(set) var taskReadCount = 0
    private(set) var latestTaskPath = ""
    private(set) var latestTaskID = ""
    private(set) var latestEditorID = ""
    private(set) var latestModel = ""
    private(set) var latestUsageCallCount = 0

    init(
        config: ClineFamilyConfig,
        taskRoots: [ClineFamilyParser.TaskRoot]? = nil,
        maxJSONFileBytes: Int = ClineFamilyParser.maxJSONFileBytes
    ) {
        self.config = config
        if let taskRoots {
            self.taskRootsProvider = { taskRoots }
        } else {
            self.taskRootsProvider = { ClineFamilyParser.defaultTaskRoots(for: config) }
        }
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
    }

    init(
        config: ClineFamilyConfig,
        appSupportRoot: String,
        maxJSONFileBytes: Int = ClineFamilyParser.maxJSONFileBytes
    ) {
        self.config = config
        let roots = ClineFamilyParser.taskRoots(for: config, appSupportRoot: appSupportRoot)
        self.taskRootsProvider = { roots }
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
    }

    init(
        config: ClineFamilyConfig,
        taskRootsProvider: @escaping () -> [ClineFamilyParser.TaskRoot],
        maxJSONFileBytes: Int = ClineFamilyParser.maxJSONFileBytes
    ) {
        self.config = config
        self.taskRootsProvider = taskRootsProvider
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
    }

    var hasOnceData: Bool { !latestTaskPath.isEmpty }

    func poll(forceScan: Bool, now: Date) {
        poll(now: now)
    }

    func poll(now: Date = Date()) {
        let tasks = ClineFamilyParser.discoverTasks(in: taskRootsProvider())
        guard let newest = tasks.max(by: { lhs, rhs in
            if lhs.latestModifiedAt != rhs.latestModifiedAt {
                return lhs.latestModifiedAt < rhs.latestModifiedAt
            }
            return lhs.directoryPath < rhs.directoryPath
        }) else {
            cachedTaskPath = ""
            cachedTaskStamp = nil
            latestTaskPath = ""
            latestTaskID = ""
            latestEditorID = ""
            latestModel = ""
            latestUsageCallCount = 0
            return
        }

        if newest.directoryPath == cachedTaskPath && newest.stamp == cachedTaskStamp {
            return
        }

        if newest.stamp.uiMessages.size > off_t(maxJSONFileBytes) {
            cachedTaskPath = newest.directoryPath
            cachedTaskStamp = newest.stamp
            latestTaskPath = newest.directoryPath
            latestTaskID = newest.taskID
            latestEditorID = newest.editorID
            latestModel = ""
            latestUsageCallCount = 0
            return
        }

        guard let parsed = ClineFamilyParser.parseTask(
            newest,
            config: config,
            maxJSONFileBytes: maxJSONFileBytes
        ) else {
            return
        }
        taskReadCount += 1
        cachedTaskPath = newest.directoryPath
        cachedTaskStamp = newest.stamp
        latestTaskPath = newest.directoryPath
        latestTaskID = parsed.taskID
        latestEditorID = parsed.editorID
        latestModel = parsed.latestModel
        latestUsageCallCount = parsed.buckets.count
    }

    /// Always empty: Cline family logs carry no response timing, so speed is never fabricated.
    func completedSpeedSamples(now: Date = Date()) -> [SpeedHistorySample] {
        []
    }

    func snapshot(now: Date = Date()) -> SourceSnapshot {
        let summary = SpeedSummary(
            name: source.label,
            active: false,
            live: nil,
            last: nil,
            completedAt: nil,
            history: [],
            model: latestModel,
            measurement: L10n.text(
                "%@ logs do not include response timing. Token usage is tracked in History.",
                config.displayName
            ),
            sessions: [],
            metrics: nil
        )
        let diagPath: String
        if !latestTaskPath.isEmpty {
            diagPath = latestTaskPath
        } else if let firstRoot = taskRootsProvider().first?.path {
            diagPath = firstRoot
        } else {
            diagPath = "~/Library/Application Support/Code/User/globalStorage/\(config.extensionID)/tasks"
        }
        let status = latestTaskPath.isEmpty
            ? "No \(config.displayName) tasks yet"
            : "Usage only (no timing in logs)"
        return SourceSnapshot(
            source: source,
            summary: summary,
            activityDate: .distantPast,
            inFlightStart: nil,
            liveSpeed: nil,
            hasData: false,
            diagnostic: SourceDiagnostic(
                source: source,
                path: diagPath,
                status: status,
                sampleCount: 0
            )
        )
    }

    func onceLines(now: Date = Date()) -> [String] {
        var lines = [
            "status:    \(latestTaskPath.isEmpty ? "No \(config.displayName) tasks yet" : "Usage only (no timing in logs)")"
        ]
        if !latestEditorID.isEmpty {
            lines.append("editor:    \(latestEditorID)")
        }
        if !latestTaskID.isEmpty {
            lines.append("task:      \(latestTaskID)")
        }
        if !latestModel.isEmpty {
            lines.append("model:     \(latestModel)")
        }
        lines.append("calls:     \(latestUsageCallCount)")
        lines.append("speed:     unavailable (no timing in logs)")
        return lines
    }
}

// MARK: - Usage Collector

final class ClineFamilyUsageCollector: UsageSourceCollector {
    static let parserVersion = "1"

    let config: ClineFamilyConfig
    var source: SourceMode { config.source }
    var checkpointSource: String { config.source.rawValue }

    private let taskRootsProvider: () -> [ClineFamilyParser.TaskRoot]
    private let batchLimit: Int
    private let maxJSONFileBytes: Int
    private(set) var tasksReadCount = 0

    init(
        config: ClineFamilyConfig,
        taskRoots: [ClineFamilyParser.TaskRoot]? = nil,
        batchLimit: Int = 80,
        maxJSONFileBytes: Int = ClineFamilyParser.maxJSONFileBytes
    ) {
        self.config = config
        if let taskRoots {
            self.taskRootsProvider = { taskRoots }
        } else {
            self.taskRootsProvider = { ClineFamilyParser.defaultTaskRoots(for: config) }
        }
        self.batchLimit = max(1, batchLimit)
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
    }

    init(
        config: ClineFamilyConfig,
        appSupportRoot: String,
        batchLimit: Int = 80,
        maxJSONFileBytes: Int = ClineFamilyParser.maxJSONFileBytes
    ) {
        self.config = config
        let roots = ClineFamilyParser.taskRoots(for: config, appSupportRoot: appSupportRoot)
        self.taskRootsProvider = { roots }
        self.batchLimit = max(1, batchLimit)
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
    }

    init(
        config: ClineFamilyConfig,
        taskRootsProvider: @escaping () -> [ClineFamilyParser.TaskRoot],
        batchLimit: Int = 80,
        maxJSONFileBytes: Int = ClineFamilyParser.maxJSONFileBytes
    ) {
        self.config = config
        self.taskRootsProvider = taskRootsProvider
        self.batchLimit = max(1, batchLimit)
        self.maxJSONFileBytes = max(1024, maxJSONFileBytes)
    }

    func collect(store: HistoryStore, now: Date) {
        _ = collectWithReport(store: store, now: now)
    }

    func collectWithReport(store: HistoryStore, now: Date) -> SourceCollectReport {
        let discovered = ClineFamilyParser.discoverTasks(in: taskRootsProvider())
        guard !discovered.isEmpty else {
            return SourceCollectReport(usagePhase: .idle)
        }

        let savedCheckpoints = store.checkpoints(source: checkpointSource)
        let pending = discovered.filter { task in
            guard let cp = savedCheckpoints[task.directoryPath],
                  cp.parserVersion == Self.parserVersion,
                  cp.complete else {
                return true
            }
            return cp.progress != task.stamp.fingerprint
        }.sorted { lhs, rhs in
            if lhs.latestModifiedAt != rhs.latestModifiedAt {
                return lhs.latestModifiedAt > rhs.latestModifiedAt
            }
            return lhs.directoryPath < rhs.directoryPath
        }

        guard !pending.isEmpty else {
            return SourceCollectReport(usagePhase: .ok, usageRecordsWritten: 0)
        }

        let batch = Array(pending.prefix(batchLimit))
        var totalWritten = 0
        var errorCount = 0
        var skippedOversizedCount = 0
        var firstError: String?

        func commitOversizedSkipCheckpoint(
            for task: ClineFamilyParser.DiscoveredTask,
            stamp: ClineFamilyParser.TaskStamp
        ) {
            let cp = IngestCheckpoint(
                source: checkpointSource,
                location: task.directoryPath,
                progress: stamp.fingerprint,
                parserVersion: Self.parserVersion,
                complete: true,
                updatedAt: now
            )
            if store.saveUsageCommit([], checkpoint: cp) {
                skippedOversizedCount += 1
            } else {
                errorCount += 1
                if firstError == nil {
                    firstError = "Failed to commit skip checkpoint for oversized \(config.displayName) task \(task.taskID)"
                }
            }
        }

        for task in batch {
            if task.stamp.uiMessages.size > off_t(maxJSONFileBytes) {
                commitOversizedSkipCheckpoint(for: task, stamp: task.stamp)
                continue
            }

            guard let parsed = ClineFamilyParser.parseTask(
                task,
                config: config,
                maxJSONFileBytes: maxJSONFileBytes
            ) else {
                if let currentStamp = ClineFamilyParser.TaskStamp(taskDirectory: task.directoryPath),
                   currentStamp.uiMessages.size > off_t(maxJSONFileBytes) {
                    commitOversizedSkipCheckpoint(for: task, stamp: currentStamp)
                    continue
                }
                errorCount += 1
                if firstError == nil {
                    firstError = "Unable to read \(config.displayName) task \(task.taskID)"
                }
                continue
            }
            tasksReadCount += 1

            let afterStamp = ClineFamilyParser.TaskStamp(taskDirectory: task.directoryPath)
            let stable = (afterStamp == task.stamp)
            let cp = IngestCheckpoint(
                source: checkpointSource,
                location: task.directoryPath,
                progress: stable ? task.stamp.fingerprint : "",
                parserVersion: Self.parserVersion,
                complete: stable,
                updatedAt: now
            )

            let committed: (written: Int, ok: Bool)
            if parsed.buckets.isEmpty {
                let ok = store.saveUsageCommit([], checkpoint: cp)
                committed = (0, ok)
            } else {
                let written = store.saveUsage(parsed.buckets, checkpoint: cp)
                if written > 0 {
                    committed = (written, true)
                } else {
                    let landed = store.checkpoint(source: cp.source, location: cp.location)
                    let ok = landed?.progress == cp.progress
                        && landed?.parserVersion == cp.parserVersion
                        && landed?.complete == cp.complete
                    committed = (0, ok)
                }
            }

            if committed.ok {
                totalWritten += committed.written
            } else {
                errorCount += 1
                if firstError == nil {
                    firstError = "Failed to commit \(config.displayName) usage batch for \(parsed.taskID)"
                }
            }
        }

        let phase: CollectorPhase
        if errorCount == 0 {
            phase = .ok
        } else if errorCount == batch.count {
            phase = .error
        } else {
            phase = .warning
        }

        var details: [String] = []
        if skippedOversizedCount > 0 {
            details.append("Skipped \(skippedOversizedCount) oversized \(config.displayName) task\(skippedOversizedCount == 1 ? "" : "s") (> \(Fmt.bytes(Int64(maxJSONFileBytes))))")
        }
        if pending.count > batch.count {
            details.append("Scanned \(batch.count) of \(pending.count) pending \(config.displayName) tasks")
        }

        return SourceCollectReport(
            usagePhase: phase,
            usageRecordsWritten: totalWritten,
            usageError: firstError,
            detail: details.isEmpty ? nil : details.joined(separator: " · ")
        )
    }
}
