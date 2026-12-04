import Foundation

enum CLI {
    private enum AnalyticsCommand: String {
        case usage = "--usage"
        case speed = "--speed"
        case summary = "--summary"
    }

    private struct ParsedAnalyticsRequest {
        let command: AnalyticsCommand
        let range: ExportDateRange
        let sources: Set<SourceMode>?
        let model: String?
        let projectFilter: UsageProjectFilter
        let json: Bool
        let redactProjectPaths: Bool
        let dbPath: String?
        let pricingPath: String?
    }

    private static let legacyCommandFlags: Set<String> = [
        "--install-hermes-plugin",
        "--uninstall-hermes-plugin",
        "--install-cursor-hook",
        "--uninstall-cursor-hook",
        "--diagnostics",
        "--once"
    ]

    private static let analyticsCommandFlags: Set<String> = [
        "--usage",
        "--speed",
        "--summary"
    ]

    private static let analyticsOnlyModifierFlags: Set<String> = [
        "--range",
        "--model",
        "--project",
        "--json",
        "--redact-paths",
        "--pricing"
    ]

    private static let allKnownAnalyticsFlags: Set<String> = [
        "--usage", "--speed", "--summary", "--help", "-h",
        "--range", "--source", "--model", "--project",
        "--json", "--redact-paths", "--db", "--pricing"
    ]

    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Int32? {
        if let exitCode = runAnalytics(
            arguments: arguments,
            stdout: { print($0) },
            stderr: { fputs($0 + "\n", Darwin.stderr) }
        ) {
            return exitCode
        }
        if arguments.contains("--install-hermes-plugin") {
            let force = arguments.contains("--force")
            do {
                let destination = try HermesPluginInstaller.install(force: force)
                print("Hermes plugin files: \(destination.path)")
                print("Enable in the same Hermes profile: hermes plugins enable \(HermesReader.pluginName)")
                print("If Hermes did not reload plugins, start a new process or reload the gateway before collecting data.")
                print("Log: \(HermesReader.logURL(home: HermesReader.home()).path)")
                return 0
            } catch {
                fputs("Hermes plugin: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if arguments.contains("--uninstall-hermes-plugin") {
            do {
                let removed = try HermesPluginInstaller.uninstall()
                print(removed ? "Hermes plugin removed." : "Hermes plugin was not installed.")
                return 0
            } catch {
                fputs("Hermes plugin: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if arguments.contains("--install-cursor-hook") || arguments.contains("--uninstall-cursor-hook") {
            let status = arguments.contains("--uninstall-cursor-hook")
                ? CursorHookInstaller.remove()
                : CursorHookInstaller.install()
            if let error = status.error {
                fputs("Cursor hook: \(error)\n", stderr)
                return 1
            }
            print("Cursor hook \(arguments.contains("--uninstall-cursor-hook") ? "removed" : (status.changed ? "installed" : "already installed")).")
            print("Config: \(status.config)")
            if let backup = status.backup { print("Backup: \(backup)") }
            print("Log:    \(CursorReader.logPath())")
            return 0
        }
        if arguments.contains("--diagnostics") {
            return runDiagnostics()
        }
        if arguments.contains("--once") {
            return runOnce(arguments: arguments)
        }
        return nil
    }

    /// Pure, testable analytics & help CLI entry point.
    /// Returns `nil` when `arguments` does not request an analytics or help command so
    /// legacy CLI flags and GUI launches remain 100% backward compatible.
    static func runAnalytics(
        arguments: [String],
        defaultStorePath: String = HistoryStore.defaultPath(),
        defaultPricingPath: String? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32? {
        let tokens = stripProgramName(arguments)
        guard !tokens.isEmpty else { return nil }

        let flagNames = tokens.map(flagName(of:))

        if flagNames.contains("--help") || flagNames.contains("-h") {
            stdout(helpText)
            return 0
        }

        let hasAnalyticsCommand = flagNames.contains { analyticsCommandFlags.contains($0) }
        let hasLegacyCommand = flagNames.contains { legacyCommandFlags.contains($0) }
        let hasAnalyticsOnlyModifier = flagNames.contains { analyticsOnlyModifierFlags.contains($0) }

        if !hasAnalyticsCommand {
            if hasLegacyCommand || tokens.contains("--selftest") || !hasAnalyticsOnlyModifier {
                return nil
            }
            stderr("Error: missing command. Specify one of --usage, --speed, or --summary (use --help for usage).")
            return 2
        }

        if hasLegacyCommand {
            let conflictingLegacy = flagNames.first { legacyCommandFlags.contains($0) } ?? "legacy option"
            stderr("Error: conflicting options; \(conflictingLegacy) cannot be combined with --usage, --speed, or --summary.")
            return 2
        }

        let parsed: ParsedAnalyticsRequest
        switch parseAnalyticsTokens(tokens) {
        case .success(let request):
            parsed = request
        case .failure(let error):
            stderr("Error: \(error.message)")
            return 2
        }

        // Validate explicit --db and --pricing paths before opening anything.
        let fileManager = FileManager.default
        if let explicitDB = parsed.dbPath {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: explicitDB, isDirectory: &isDir) else {
                stderr("Error: database file not found: \(explicitDB)")
                return 2
            }
            if isDir.boolValue {
                stderr("Error: --db path is a directory: \(explicitDB)")
                return 2
            }
            if let dbError = validateExplicitSQLiteFile(atPath: explicitDB) {
                stderr("Error: \(dbError)")
                return 2
            }
        }
        if let explicitPricing = parsed.pricingPath {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: explicitPricing, isDirectory: &isDir) else {
                stderr("Error: pricing config file not found: \(explicitPricing)")
                return 2
            }
            if isDir.boolValue {
                stderr("Error: --pricing path is a directory: \(explicitPricing)")
                return 2
            }
        }

        // If default store does not exist on disk yet, use a transient empty store so a
        // read-only CLI invocation never creates unexpected files under Application Support.
        var tempDirToCleanup: URL?
        defer {
            if let tempDirToCleanup {
                try? fileManager.removeItem(at: tempDirToCleanup)
            }
        }
        let resolvedStorePath: String
        if let explicitDB = parsed.dbPath {
            resolvedStorePath = explicitDB
        } else if fileManager.fileExists(atPath: defaultStorePath) {
            resolvedStorePath = defaultStorePath
        } else {
            let tempDir = fileManager.temporaryDirectory
                .appendingPathComponent("tokspeed-cli-empty-\(UUID().uuidString)", isDirectory: true)
            try? fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
            tempDirToCleanup = tempDir
            resolvedStorePath = tempDir.appendingPathComponent("history.sqlite").path
        }

        let store = HistoryStore(path: resolvedStorePath)
        let pricing = PricingCatalog.load(configPath: parsed.pricingPath ?? defaultPricingPath)
        if let configError = pricing.configLoadError, !configError.isEmpty {
            stderr("Warning: pricing config: \(configError)")
        }

        let from = parsed.range.from(now: now, calendar: calendar)
        let usageQuery = UsageQuery(
            sources: parsed.sources,
            from: from,
            to: nil,
            model: parsed.model,
            projectFilter: parsed.projectFilter
        )
        let speedQuery = SpeedHistoryQuery(
            sources: parsed.sources,
            from: from,
            to: nil,
            model: parsed.model,
            basis: nil
        )
        let options = HistoryExportOptions(
            redactProjectPaths: parsed.redactProjectPaths,
            currency: nil,
            now: now,
            calendar: calendar
        )

        do {
            switch parsed.command {
            case .usage:
                if parsed.json {
                    let data = try HistoryExporter.exportUsageJSON(
                        store: store,
                        query: usageQuery,
                        range: parsed.range,
                        pricing: pricing,
                        options: options,
                        includeRecords: true
                    )
                    stdout(String(decoding: data, as: UTF8.self))
                } else {
                    stdout(HistoryExporter.renderUsageText(
                        store: store,
                        query: usageQuery,
                        range: parsed.range,
                        pricing: pricing,
                        options: options
                    ))
                }
            case .speed:
                if parsed.json {
                    let data = try HistoryExporter.exportSpeedJSON(
                        store: store,
                        query: speedQuery,
                        range: parsed.range,
                        options: options,
                        includeSamples: true
                    )
                    stdout(String(decoding: data, as: UTF8.self))
                } else {
                    stdout(HistoryExporter.renderSpeedText(
                        store: store,
                        query: speedQuery,
                        range: parsed.range,
                        options: options
                    ))
                }
            case .summary:
                if parsed.json {
                    let data = try HistoryExporter.exportSummaryJSON(
                        store: store,
                        usageQuery: usageQuery,
                        speedQuery: speedQuery,
                        range: parsed.range,
                        pricing: pricing,
                        options: options
                    )
                    stdout(String(decoding: data, as: UTF8.self))
                } else {
                    stdout(HistoryExporter.renderSummaryText(
                        store: store,
                        usageQuery: usageQuery,
                        speedQuery: speedQuery,
                        range: parsed.range,
                        pricing: pricing,
                        options: options
                    ))
                }
            }
            return 0
        } catch {
            stderr("Error: failed to encode output: \(error.localizedDescription)")
            return 1
        }
    }

    private static let sqlite3FileHeaderMagic = Data("SQLite format 3\0".utf8)
    private static let sqlite3MinimumHeaderBytes = 100

    private static func validateExplicitSQLiteFile(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return "cannot open database file: \(path)"
        }
        defer { try? handle.close() }
        do {
            let header = try handle.read(upToCount: sqlite3MinimumHeaderBytes) ?? Data()
            guard header.count == sqlite3MinimumHeaderBytes,
                  header.prefix(sqlite3FileHeaderMagic.count) == sqlite3FileHeaderMagic else {
                return "invalid SQLite database file (expected SQLite format 3 header): \(path)"
            }
            return nil
        } catch {
            return "cannot read database file: \(path)"
        }
    }

    // MARK: - Analytics Argument Parsing & Validation

    private struct ParseError: Error {
        let message: String
    }

    private static func stripProgramName(_ arguments: [String]) -> [String] {
        guard let first = arguments.first else { return [] }
        if !first.hasPrefix("-") {
            return Array(arguments.dropFirst())
        }
        return arguments
    }

    private static func flagName(of token: String) -> String {
        guard token.hasPrefix("--"), let eq = token.firstIndex(of: "=") else {
            return token
        }
        return String(token[..<eq])
    }

    private static func parseAnalyticsTokens(_ tokens: [String]) -> Result<ParsedAnalyticsRequest, ParseError> {
        var command: AnalyticsCommand?
        var range: ExportDateRange?
        var sources: Set<SourceMode>?
        var sourceSpecified = false
        var model: String?
        var projectFilter: UsageProjectFilter = .all
        var projectSpecified = false
        var json = false
        var redactPaths = false
        var dbPath: String?
        var pricingPath: String?

        var index = 0
        func nextValue(for flag: String, inlineValue: String?) -> Result<String, ParseError> {
            if let inlineValue {
                let trimmed = inlineValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    return .failure(ParseError(message: "missing value for \(flag)."))
                }
                return .success(inlineValue)
            }
            guard index + 1 < tokens.count else {
                return .failure(ParseError(message: "missing value for \(flag)."))
            }
            let candidate = tokens[index + 1]
            let candidateFlag = flagName(of: candidate)
            if allKnownAnalyticsFlags.contains(candidateFlag) || legacyCommandFlags.contains(candidateFlag) {
                return .failure(ParseError(message: "missing value for \(flag)."))
            }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(ParseError(message: "missing value for \(flag)."))
            }
            index += 1
            return .success(candidate)
        }

        while index < tokens.count {
            let token = tokens[index]
            let flag: String
            let inlineValue: String?
            if token.hasPrefix("--"), let eq = token.firstIndex(of: "=") {
                flag = String(token[..<eq])
                inlineValue = String(token[token.index(after: eq)...])
            } else {
                flag = token
                inlineValue = nil
            }

            switch flag {
            case "--usage", "--speed", "--summary":
                guard inlineValue == nil else {
                    return .failure(ParseError(message: "\(flag) does not accept a value."))
                }
                let parsedCommand = AnalyticsCommand(rawValue: flag)!
                if let existing = command, existing != parsedCommand {
                    return .failure(ParseError(message: "conflicting commands: \(existing.rawValue) and \(parsedCommand.rawValue) cannot be used together."))
                }
                command = parsedCommand

            case "--json":
                guard inlineValue == nil else {
                    return .failure(ParseError(message: "--json does not accept a value."))
                }
                json = true

            case "--redact-paths":
                guard inlineValue == nil else {
                    return .failure(ParseError(message: "--redact-paths does not accept a value."))
                }
                redactPaths = true

            case "--range":
                guard range == nil else {
                    return .failure(ParseError(message: "duplicate option --range."))
                }
                switch nextValue(for: "--range", inlineValue: inlineValue) {
                case .failure(let err):
                    return .failure(err)
                case .success(let raw):
                    guard let parsed = ExportDateRange.parse(raw) else {
                        return .failure(ParseError(message: "invalid --range '\(raw)'. Expected one of: today, 7d (week), 30d (month), all."))
                    }
                    range = parsed
                }

            case "--source":
                guard !sourceSpecified else {
                    return .failure(ParseError(message: "duplicate option --source."))
                }
                switch nextValue(for: "--source", inlineValue: inlineValue) {
                case .failure(let err):
                    return .failure(err)
                case .success(let raw):
                    switch parseSources(raw) {
                    case .failure(let err):
                        return .failure(err)
                    case .success(let parsedSources):
                        sources = parsedSources
                        sourceSpecified = true
                    }
                }

            case "--model":
                guard model == nil else {
                    return .failure(ParseError(message: "duplicate option --model."))
                }
                switch nextValue(for: "--model", inlineValue: inlineValue) {
                case .failure(let err):
                    return .failure(err)
                case .success(let raw):
                    model = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                }

            case "--project":
                guard !projectSpecified else {
                    return .failure(ParseError(message: "duplicate option --project."))
                }
                switch nextValue(for: "--project", inlineValue: inlineValue) {
                case .failure(let err):
                    return .failure(err)
                case .success(let raw):
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.lowercased() == "unclassified" {
                        projectFilter = .unclassified
                    } else if let normalized = ProjectPathNormalizer.normalize(trimmed) {
                        projectFilter = .project(normalized)
                    } else {
                        return .failure(ParseError(message: "invalid --project '\(raw)'."))
                    }
                    projectSpecified = true
                }

            case "--db":
                guard dbPath == nil else {
                    return .failure(ParseError(message: "duplicate option --db."))
                }
                switch nextValue(for: "--db", inlineValue: inlineValue) {
                case .failure(let err):
                    return .failure(err)
                case .success(let raw):
                    dbPath = (raw as NSString).expandingTildeInPath
                }

            case "--pricing":
                guard pricingPath == nil else {
                    return .failure(ParseError(message: "duplicate option --pricing."))
                }
                switch nextValue(for: "--pricing", inlineValue: inlineValue) {
                case .failure(let err):
                    return .failure(err)
                case .success(let raw):
                    pricingPath = (raw as NSString).expandingTildeInPath
                }

            default:
                if token.hasPrefix("-") {
                    return .failure(ParseError(message: "unknown option '\(token)'. Use --help for usage."))
                }
                return .failure(ParseError(message: "unexpected argument '\(token)'. Use --help for usage."))
            }

            index += 1
        }

        guard let resolvedCommand = command else {
            return .failure(ParseError(message: "missing command. Specify one of --usage, --speed, or --summary."))
        }

        if resolvedCommand == .speed && projectSpecified {
            return .failure(ParseError(message: "--project is not supported with --speed (speed samples do not record project paths)."))
        }

        return .success(ParsedAnalyticsRequest(
            command: resolvedCommand,
            range: range ?? .week,
            sources: sources,
            model: model,
            projectFilter: projectFilter,
            json: json,
            redactProjectPaths: redactPaths,
            dbPath: dbPath,
            pricingPath: pricingPath
        ))
    }

    private static func parseSources(_ raw: String) -> Result<Set<SourceMode>?, ParseError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(ParseError(message: "missing value for --source."))
        }

        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        var resolved: Set<SourceMode> = []
        var sawAllOrAuto = false

        for part in parts {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !token.isEmpty else {
                return .failure(ParseError(message: "invalid --source '\(raw)': empty tool entry."))
            }
            if token == "all" || token == "auto" {
                sawAllOrAuto = true
                continue
            }
            guard let source = SourceMode(rawValue: token), source != .auto else {
                let valid = SourceRegistry.orderedSources.map(\.rawValue).joined(separator: ", ")
                return .failure(ParseError(message: "invalid --source '\(token)'. Valid tools: \(valid), all, auto."))
            }
            resolved.insert(source)
        }

        if sawAllOrAuto {
            if !resolved.isEmpty {
                return .failure(ParseError(message: "conflicting --source '\(raw)': cannot combine 'all'/'auto' with specific tools."))
            }
            return .success(nil)
        }

        return .success(resolved)
    }

    static var helpText: String {
        let tools = SourceRegistry.orderedSources.map(\.rawValue).joined(separator: ", ")
        return """
        TokSpeed — local coding-agent token speed & usage analytics

        Analytics Commands:
          --usage                    Show token usage, cache hit rate, projects, and API-equivalent cost
          --speed                    Show token generation speed grouped strictly by measurement basis
          --summary                  Show combined usage and speed overview
          --help, -h                 Show this help message

        Analytics Options:
          --range <range>            Time window: today | 7d (week) | 30d (month) | all  [default: 7d]
          --source <tools>           Tool filter: <tool[,tool]> | all | auto
                                     Tools: \(tools)
          --model <name>             Filter by exact model name
          --project <path|unclassified>
                                     Filter usage by project path or 'unclassified' (usage/summary only)
          --json                     Emit machine-readable JSON to stdout (no extra logs)
          --redact-paths             Redact project paths to repository names / short labels
          --db <path>                Read from a specific TokSpeed SQLite history database
          --pricing <path>           Load custom offline pricing.json overrides

        Live & Integration Commands:
          --once [--source <tool>] [--file <path> | --db <path> | --log <path>]
          --diagnostics
          --install-cursor-hook | --uninstall-cursor-hook
          --install-hermes-plugin [--force] | --uninstall-hermes-plugin
        """
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else { return nil }
        return arguments[idx + 1]
    }

    private static func runDiagnostics() -> Int32 {
        let installed = InstalledTools.detect()
        let now = Date()
        let readers = SourceRegistry.makeReaders()
        print("installed: \(ToolOrder.popular.filter { installed.contains($0) }.map(\.rawValue).joined(separator: ", "))")
        for source in ToolOrder.popular {
            guard let reader = readers[source] else { continue }
            reader.poll(forceScan: true, now: now)
            let snap = reader.snapshot(now: now)
            let tag = installed.contains(source) ? "installed" : "not-installed"
            print("\(source.rawValue) [\(tag)]: \(snap.diagnostic.status)  samples=\(snap.diagnostic.sampleCount)  path=\(snap.diagnostic.path)")
        }
        print("cursor-hook:   \(CursorHookInstaller.status())")
        print("hermes-plugin: \(HermesPluginInstaller.status())")
        return 0
    }

    private static func runOnce(arguments: [String]) -> Int32 {
        let now = Date()
        if let sourceName = value(after: "--source", in: arguments),
           let source = SourceMode(rawValue: sourceName), source != .auto {
            if source == .codex, let file = value(after: "--file", in: arguments) {
                return printRollout(URL(fileURLWithPath: file))
            }
            let reader: any SpeedSourceReader
            if source == .cursor, let path = value(after: "--log", in: arguments) {
                reader = CursorReader(logPath: path)
            } else if source == .opencode, let dbPath = value(after: "--db", in: arguments) {
                reader = OpenCodeReader(dbPath: dbPath)
            } else if let registered = SourceRegistry.descriptor(for: source)?.makeReader() {
                reader = registered
            } else {
                return 1
            }
            reader.poll(forceScan: true, now: now)
            if source == .codex, let codex = reader as? CodexMultiReader,
               !codex.hasOnceData && codex.sessionID.isEmpty {
                print("no rollout found under \(CodexHome.path)")
                return 1
            }
            reader.onceLines(now: now).forEach { print($0) }
            switch source {
            case .hermes, .claude, .codex:
                return 0
            default:
                return reader.hasOnceData ? 0 : 1
            }
        }
        if let file = value(after: "--file", in: arguments) {
            return printRollout(URL(fileURLWithPath: file))
        }
        guard let url = CodexHome.newestRollout() else {
            print("no rollout found under \(CodexHome.path)")
            return 1
        }
        return printRollout(url)
    }

    private static func printRollout(_ url: URL) -> Int32 {
        let reader = RolloutReader()
        reader.read(url)
        print("rollout:   \(url.path)")
        print("session:   \(reader.sessionID)")
        print("model:     \(reader.model)")
        print("responses: \(reader.samples.count)")
        if let s = reader.samples.last {
            print("last:      \(Fmt.tps(s.effectiveTPS)) tok/s effective, \(Fmt.tps(s.visibleTPS)) tok/s visible")
            print("last ttft: \(s.ttft.map { Fmt.secs($0) } ?? "-")  elapsed \(Fmt.secs(s.elapsed))  output \(s.output)")
        }
        print("median:    \(Fmt.tps(reader.medianTPS)) tok/s")
        return 0
    }
}
