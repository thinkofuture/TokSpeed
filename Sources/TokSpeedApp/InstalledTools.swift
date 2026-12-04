import AppKit

enum InstalledTools {
    private static let defaultHomeBinSubdirs = [
        ".local/bin",
        ".bun/bin",
        ".npm-global/bin",
        ".volta/bin",
        ".asdf/shims",
        ".local/share/mise/shims"
    ]

    static func detect(environment: [String: String] = ProcessInfo.processInfo.environment,
                       home: String = NSHomeDirectory(), fileManager: FileManager = .default,
                       systemBinDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin"],
                       applicationDirectories: [String]? = nil,
                       applicationURL: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) -> Set<SourceMode> {
        // Finder does not inherit shell PATH. Include common CLI installation roots
        // without launching a shell, invoking agents, or treating old logs as installs.
        var directories = (environment["PATH"] ?? "").components(separatedBy: ":").filter { $0.hasPrefix("/") }
        directories += systemBinDirectories
        directories += (defaultHomeBinSubdirs + SourceRegistry.extraBinSubdirs).map {
            (home as NSString).appendingPathComponent($0)
        }
        for root in [".nvm/versions/node", ".local/share/fnm/node-versions", "Library/Application Support/fnm/node-versions"] {
            let path = (home as NSString).appendingPathComponent(root)
            for version in (try? fileManager.contentsOfDirectory(atPath: path)) ?? [] {
                directories.append((path as NSString).appendingPathComponent(version + (root.contains("fnm") ? "/installation/bin" : "/bin")))
            }
        }
        func executable(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &directory)
                && !directory.boolValue && fileManager.isExecutableFile(atPath: path)
        }
        func installedApp(_ url: URL) -> Bool {
            guard !url.pathComponents.contains(".Trash"),
                  let path = Bundle(url: url)?.executableURL?.path else { return false }
            return executable(path)
        }
        let directorySet = Set(directories)
        let appRoots = applicationDirectories ?? ["/Applications", (home as NSString).appendingPathComponent("Applications")]
        return withoutActuallyEscaping(applicationURL) { escapingApplicationURL in
            let context = InstallDetectionContext(
                environment: environment,
                home: home,
                fileManager: fileManager,
                executable: executable,
                applicationDirectories: appRoots,
                applicationURL: escapingApplicationURL
            )
            return Set(SourceRegistry.orderedDescriptors.compactMap { descriptor in
                let rule = descriptor.installRule
                if rule.cliNames.contains(where: { command in
                    directorySet.contains(where: { executable(($0 as NSString).appendingPathComponent(command)) })
                }) {
                    return descriptor.source
                }
                if let customDetector = rule.customDetector, customDetector(context) {
                    return descriptor.source
                }
                if let bundleID = rule.appBundleID, let url = applicationURL(bundleID), installedApp(url) {
                    return descriptor.source
                }
                if !rule.appNames.isEmpty {
                    let foundApp = appRoots.contains { root in
                        rule.appNames.contains { name in
                            installedApp(URL(fileURLWithPath: root).appendingPathComponent("\(name).app"))
                        }
                    }
                    if foundApp { return descriptor.source }
                }
                return nil
            })
        }
    }
}

enum SingleInstanceGuard {
    static func ensureSingleInstance(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return true }
        let currentPID = NSRunningApplication.current.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        return !running.contains { $0.processIdentifier != currentPID }
    }
}
