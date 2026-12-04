import Foundation

struct SourceRGB: Equatable {
    let red: Double
    let green: Double
    let blue: Double

    var isValid: Bool {
        red.isFinite && green.isFinite && blue.isFinite
            && (0.0...1.0).contains(red)
            && (0.0...1.0).contains(green)
            && (0.0...1.0).contains(blue)
    }
}

struct SourceColorPalette: Equatable {
    let dark: SourceRGB
    let light: SourceRGB

    var isValid: Bool {
        dark.isValid && light.isValid
    }
}

enum SourcePollCadence: Equatable {
    case fast1s
    case medium2s
    case slow5sOrActive
}

enum CacheInputAccounting: Equatable {
    case includedInInput
    case separateFromInput
}

enum ReasoningOutputAccounting: Equatable {
    case includedInOutput
    case separateFromOutput
}

struct InstallDetectionContext {
    let environment: [String: String]
    let home: String
    let fileManager: FileManager
    let executable: (String) -> Bool
    let applicationDirectories: [String]
    let applicationURL: (String) -> URL?

    init(
        environment: [String: String],
        home: String,
        fileManager: FileManager = .default,
        executable: @escaping (String) -> Bool,
        applicationDirectories: [String]? = nil,
        applicationURL: @escaping (String) -> URL? = { _ in nil }
    ) {
        self.environment = environment
        self.home = home
        self.fileManager = fileManager
        self.executable = executable
        self.applicationDirectories = applicationDirectories ?? [
            "/Applications",
            (home as NSString).appendingPathComponent("Applications")
        ]
        self.applicationURL = applicationURL
    }
}

struct InstallDetectionRule {
    let cliNames: [String]
    let extraBinSubdirs: [String]
    let appNames: [String]
    let appBundleID: String?
    let customDetector: ((InstallDetectionContext) -> Bool)?

    init(
        cliNames: [String] = [],
        extraBinSubdirs: [String] = [],
        appNames: [String] = [],
        appBundleID: String? = nil,
        customDetector: ((InstallDetectionContext) -> Bool)? = nil
    ) {
        self.cliNames = cliNames
        self.extraBinSubdirs = extraBinSubdirs
        self.appNames = appNames
        self.appBundleID = appBundleID
        self.customDetector = customDetector
    }
}

struct SourceDescriptor {
    let source: SourceMode
    let label: String
    let fallbackSymbol: String
    let logoName: String
    let palette: SourceColorPalette
    let pollCadence: SourcePollCadence
    let cacheAccounting: CacheInputAccounting
    let reasoningAccounting: ReasoningOutputAccounting
    let usesRecordedLiveCaption: Bool
    let installRule: InstallDetectionRule
    let makeReader: () -> any SpeedSourceReader
    let makeUsageCollector: (() -> any UsageSourceCollector)?
    let makeSpeedBackfiller: (() -> any SpeedBackfillSource)?
}

/// Central, pure-Foundation registry of all supported coding-agent data sources.
/// Adding a new platform only requires registering a descriptor here alongside
/// its `SourceMode` case, reader/collector implementations, and monochrome SVG logo.
enum SourceRegistry {
    static let orderedDescriptors: [SourceDescriptor] = [
        SourceDescriptor(
            source: .claude,
            label: "Claude Code",
            fallbackSymbol: "sparkles",
            logoName: "claude",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.88, green: 0.56, blue: 0.43),
                light: SourceRGB(red: 0.77, green: 0.36, blue: 0.21)
            ),
            pollCadence: .slow5sOrActive,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["claude"],
                appNames: ["Claude"],
                appBundleID: "com.anthropic.claudefordesktop"
            ),
            makeReader: { ClaudeReader() },
            makeUsageCollector: { ClaudeUsageCollector() },
            makeSpeedBackfiller: { ClaudeSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .codex,
            label: "Codex",
            fallbackSymbol: "bolt.fill",
            logoName: "codex",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.35, green: 0.79, blue: 0.56),
                light: SourceRGB(red: 0.12, green: 0.55, blue: 0.34)
            ),
            pollCadence: .fast1s,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["codex"],
                appNames: ["Codex"],
                appBundleID: "com.openai.codex"
            ),
            makeReader: { CodexMultiReader() },
            makeUsageCollector: { CodexUsageCollector() },
            makeSpeedBackfiller: { CodexSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .opencode,
            label: "OpenCode",
            fallbackSymbol: "terminal.fill",
            logoName: "opencode",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.40, green: 0.66, blue: 1.00),
                light: SourceRGB(red: 0.15, green: 0.44, blue: 0.84)
            ),
            pollCadence: .medium2s,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .separateFromOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["opencode"],
                extraBinSubdirs: [".opencode/bin"],
                appNames: ["OpenCode"],
                appBundleID: "ai.opencode.desktop"
            ),
            makeReader: { OpenCodeReader() },
            makeUsageCollector: { OpenCodeUsageCollector() },
            makeSpeedBackfiller: { OpenCodeSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .antigravity,
            label: "Antigravity",
            fallbackSymbol: "moon.stars.fill",
            logoName: "antigravity",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.66, green: 0.55, blue: 1.00),
                light: SourceRGB(red: 0.43, green: 0.31, blue: 0.85)
            ),
            pollCadence: .fast1s,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .separateFromOutput,
            usesRecordedLiveCaption: true,
            installRule: InstallDetectionRule(
                cliNames: ["antigravity", "agy"],
                appNames: ["Antigravity"],
                appBundleID: "com.google.antigravity",
                customDetector: { context in
                    let t3Home = context.environment["T3CODE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
                        ?? (context.home as NSString).appendingPathComponent(".t3")
                    let providersRoot = ((t3Home as NSString).expandingTildeInPath as NSString)
                        .appendingPathComponent("userdata/providers/antigravity")
                    guard let entries = try? context.fileManager.contentsOfDirectory(atPath: providersRoot) else {
                        return false
                    }
                    return entries.contains {
                        context.executable("\(providersRoot)/\($0)/antigravity-acp/bin/agentapi")
                    }
                }
            ),
            makeReader: { AntigravityReader() },
            makeUsageCollector: { AntigravityUsageCollector() },
            makeSpeedBackfiller: { AntigravitySpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .hermes,
            label: "Hermes",
            fallbackSymbol: "person.crop.circle.fill",
            logoName: "hermes",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.90, green: 0.71, blue: 0.36),
                light: SourceRGB(red: 0.72, green: 0.49, blue: 0.09)
            ),
            pollCadence: .medium2s,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["hermes"]
            ),
            makeReader: { HermesReader() },
            makeUsageCollector: { HermesUsageCollector() },
            makeSpeedBackfiller: { HermesSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .cursor,
            label: "Cursor",
            fallbackSymbol: "cursorarrow",
            logoName: "cursor",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.35, green: 0.78, blue: 0.85),
                light: SourceRGB(red: 0.07, green: 0.52, blue: 0.59)
            ),
            pollCadence: .fast1s,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["cursor"],
                appNames: ["Cursor"],
                appBundleID: "com.todesktop.230313mzl4w4u92"
            ),
            makeReader: { CursorReader() },
            makeUsageCollector: { CursorUsageCollector() },
            makeSpeedBackfiller: { CursorSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .gemini,
            label: "Gemini CLI",
            fallbackSymbol: "sparkle",
            logoName: "gemini",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.95, green: 0.48, blue: 0.65),
                light: SourceRGB(red: 0.78, green: 0.17, blue: 0.42)
            ),
            pollCadence: .slow5sOrActive,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["gemini"]
            ),
            makeReader: { GeminiReader() },
            makeUsageCollector: { GeminiUsageCollector() },
            makeSpeedBackfiller: nil
        ),
        SourceDescriptor(
            source: .lmstudio,
            label: "LM Studio",
            fallbackSymbol: "cpu.fill",
            logoName: "lmstudio",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.68, green: 0.83, blue: 0.34),
                light: SourceRGB(red: 0.36, green: 0.56, blue: 0.08)
            ),
            pollCadence: .medium2s,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["lms"],
                extraBinSubdirs: [".lmstudio/bin"],
                appNames: ["LM Studio"],
                appBundleID: "ai.elementlabs.lmstudio"
            ),
            makeReader: { LMStudioReader() },
            makeUsageCollector: { LMStudioUsageCollector() },
            makeSpeedBackfiller: { LMStudioSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .pi,
            label: "Pi",
            fallbackSymbol: "function",
            logoName: "pi",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.45, green: 0.82, blue: 0.40),
                light: SourceRGB(red: 0.16, green: 0.56, blue: 0.14)
            ),
            pollCadence: .medium2s,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["pi"]
            ),
            makeReader: { PiReader() },
            makeUsageCollector: { PiUsageCollector() },
            makeSpeedBackfiller: { PiSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: .qwen,
            label: "Qwen Code",
            fallbackSymbol: "wand.and.stars",
            logoName: "qwen",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.88, green: 0.49, blue: 0.94),
                light: SourceRGB(red: 0.66, green: 0.20, blue: 0.72)
            ),
            pollCadence: .medium2s,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["qwen"]
            ),
            makeReader: { QwenReader() },
            makeUsageCollector: { QwenUsageCollector() },
            makeSpeedBackfiller: { QwenSpeedBackfiller() }
        ),
        SourceDescriptor(
            source: ClineFamilyConfig.cline.source,
            label: ClineFamilyConfig.cline.displayName,
            fallbackSymbol: ClineFamilyConfig.cline.fallbackSymbol,
            logoName: ClineFamilyConfig.cline.logoName,
            palette: ClineFamilyConfig.cline.palette,
            pollCadence: .slow5sOrActive,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                customDetector: { context in
                    ClineFamilyConfig.isExtensionInstalled(
                        extensionID: ClineFamilyConfig.cline.extensionID,
                        context: context
                    )
                }
            ),
            makeReader: { ClineFamilyReader(config: .cline) },
            makeUsageCollector: { ClineFamilyUsageCollector(config: .cline) },
            makeSpeedBackfiller: nil
        ),
        SourceDescriptor(
            source: ClineFamilyConfig.roocode.source,
            label: ClineFamilyConfig.roocode.displayName,
            fallbackSymbol: ClineFamilyConfig.roocode.fallbackSymbol,
            logoName: ClineFamilyConfig.roocode.logoName,
            palette: ClineFamilyConfig.roocode.palette,
            pollCadence: .slow5sOrActive,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                customDetector: { context in
                    ClineFamilyConfig.isExtensionInstalled(
                        extensionID: ClineFamilyConfig.roocode.extensionID,
                        context: context
                    )
                }
            ),
            makeReader: { ClineFamilyReader(config: .roocode) },
            makeUsageCollector: { ClineFamilyUsageCollector(config: .roocode) },
            makeSpeedBackfiller: nil
        ),
        SourceDescriptor(
            source: ClineFamilyConfig.kilocode.source,
            label: ClineFamilyConfig.kilocode.displayName,
            fallbackSymbol: ClineFamilyConfig.kilocode.fallbackSymbol,
            logoName: ClineFamilyConfig.kilocode.logoName,
            palette: ClineFamilyConfig.kilocode.palette,
            pollCadence: .slow5sOrActive,
            cacheAccounting: .separateFromInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                customDetector: { context in
                    ClineFamilyConfig.isExtensionInstalled(
                        extensionID: ClineFamilyConfig.kilocode.extensionID,
                        context: context
                    )
                }
            ),
            makeReader: { ClineFamilyReader(config: .kilocode) },
            makeUsageCollector: { ClineFamilyUsageCollector(config: .kilocode) },
            makeSpeedBackfiller: nil
        ),
        SourceDescriptor(
            source: .copilot,
            label: "Copilot CLI",
            fallbackSymbol: "chevron.left.forwardslash.chevron.right",
            logoName: "copilot",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.34, green: 0.83, blue: 0.72),
                light: SourceRGB(red: 0.06, green: 0.56, blue: 0.47)
            ),
            pollCadence: .slow5sOrActive,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["copilot"]
            ),
            makeReader: { CopilotReader() },
            makeUsageCollector: { CopilotUsageCollector() },
            makeSpeedBackfiller: nil
        ),
        SourceDescriptor(
            source: .goose,
            label: "Goose",
            fallbackSymbol: "bird.fill",
            logoName: "goose",
            palette: SourceColorPalette(
                dark: SourceRGB(red: 0.93, green: 0.48, blue: 0.80),
                light: SourceRGB(red: 0.72, green: 0.17, blue: 0.56)
            ),
            pollCadence: .slow5sOrActive,
            cacheAccounting: .includedInInput,
            reasoningAccounting: .includedInOutput,
            usesRecordedLiveCaption: false,
            installRule: InstallDetectionRule(
                cliNames: ["goose"],
                appNames: ["Goose"],
                appBundleID: "com.electron.goose",
                customDetector: { context in
                    GooseHome.isDesktopAppInstalled(context: context)
                }
            ),
            makeReader: { GooseReader() },
            makeUsageCollector: { GooseUsageCollector() },
            makeSpeedBackfiller: nil
        )
    ]

    private static let descriptorsBySource: [SourceMode: SourceDescriptor] = Dictionary(
        uniqueKeysWithValues: orderedDescriptors.map { ($0.source, $0) }
    )

    static let orderedSources: [SourceMode] = orderedDescriptors.map(\.source)

    static func descriptor(for source: SourceMode) -> SourceDescriptor? {
        descriptorsBySource[source]
    }

    static var separateCacheSourceRawValues: [String] {
        orderedDescriptors
            .filter { $0.cacheAccounting == .separateFromInput }
            .map(\.source.rawValue)
    }

    static var separateReasoningSourceRawValues: [String] {
        orderedDescriptors
            .filter { $0.reasoningAccounting == .separateFromOutput }
            .map(\.source.rawValue)
    }

    static var extraBinSubdirs: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for descriptor in orderedDescriptors {
            for subdir in descriptor.installRule.extraBinSubdirs where seen.insert(subdir).inserted {
                result.append(subdir)
            }
        }
        return result
    }

    static func makeReaders() -> [SourceMode: any SpeedSourceReader] {
        var readers: [SourceMode: any SpeedSourceReader] = [:]
        readers.reserveCapacity(orderedDescriptors.count)
        for descriptor in orderedDescriptors {
            readers[descriptor.source] = descriptor.makeReader()
        }
        return readers
    }

    static func makeDefaultUsageCollectors() -> [any UsageSourceCollector] {
        orderedDescriptors.compactMap { $0.makeUsageCollector?() }
    }

    static func makeDefaultSpeedBackfillers() -> [any SpeedBackfillSource] {
        orderedDescriptors.compactMap { $0.makeSpeedBackfiller?() }
    }
}
