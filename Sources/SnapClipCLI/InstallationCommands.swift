import Foundation
import SnapClipCore

extension SnapClipCLI {
    static func runInstall(args: [String]) throws {
        let (noLoad, migrateLabels) = try installOptions(args)
        let config = try SnapClipConfig.load()
        let manager = SystemDefaultsManager()
        let binaryPath = resolveExecutablePath()
        let plistURL = manager.launchAgentPlistURL()

        try FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let plistData = try manager.renderLaunchAgentPlist(binaryPath: binaryPath, config: config)
        let oldPlist = FileManager.default.fileExists(atPath: plistURL.path) ? try Data(contentsOf: plistURL) : nil
        let label = SystemDefaultsManager.launchAgentLabel
        let wasLoaded = !noLoad && isLaunchAgentLoaded(label: label)
        guard !wasLoaded || oldPlist != nil else {
            throw CLIError.invalidArgument("Loaded LaunchAgent has no plist to restore.")
        }

        let createdBackup: Bool
        do {
            createdBackup = try manager.withInstallDefaults(config: config) {
                try plistData.write(to: plistURL, options: .atomic)
                guard !noLoad else { return }
                if wasLoaded { unloadLaunchAgent(label: label) }
                do {
                    try bootstrapLaunchAgent(plistURL: plistURL)
                } catch {
                    if let oldPlist {
                        try oldPlist.write(to: plistURL, options: .atomic)
                        if wasLoaded && !isLaunchAgentLoaded(label: label) {
                            try bootstrapLaunchAgent(plistURL: plistURL)
                        }
                    } else {
                        try FileManager.default.removeItem(at: plistURL)
                    }
                    throw error
                }
            }
        } catch {
            refreshSystemUIServer()
            throw error
        }
        refreshSystemUIServer()

        for legacyLabel in Set(migrateLabels) {
            unloadLaunchAgent(label: legacyLabel)
            guard !isLaunchAgentLoaded(label: legacyLabel) else {
                throw CLIError.invalidArgument("Could not unload the previous LaunchAgent.")
            }
            let legacyPlist = manager.launchAgentPlistURL(label: legacyLabel)
            if FileManager.default.fileExists(atPath: legacyPlist.path) {
                try FileManager.default.removeItem(at: legacyPlist)
            }
        }

        print("Installed SnapClip (\(binaryPath))")
        print("  Staging:      \(config.stagingURL().path)")
        print("  Destination:  \(config.destinationURL().path)")
        print("  LaunchAgent:  \(plistURL.path)")
        if !migrateLabels.isEmpty {
            print("  Migrated:     \(migrateLabels.joined(separator: ", "))")
        }
        if createdBackup {
            print("  Backup saved: \(manager.backupFileURL(config: config).path)")
        }
        if noLoad {
            print("  Skipped launchctl bootstrap (--no-load).")
        } else {
            print("  Service status: loaded and running.")
        }
    }

    private static func installOptions(_ args: [String]) throws -> (Bool, [String]) {
        var noLoad = false
        var migrateLabels: [String] = []
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--no-load":
                noLoad = true
            case "--migrate-agent":
                idx += 1
                guard idx < args.count, SystemDefaultsManager.isLegacyAgentLabel(args[idx]) else {
                    throw CLIError.invalidArgument("--migrate-agent requires a LaunchAgent label")
                }
                migrateLabels.append(args[idx])
            default:
                throw CLIError.invalidArgument("Unknown option for install: \(args[idx])")
            }
            idx += 1
        }
        return (noLoad, migrateLabels)
    }

    static func runUninstall() throws {
        let config = try SnapClipConfig.load()
        let manager = SystemDefaultsManager()
        let plistURL = manager.launchAgentPlistURL()

        unloadLaunchAgent(label: SystemDefaultsManager.launchAgentLabel)
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
        let restored = try manager.restoreDefaultsFromBackup(config: config)
        refreshSystemUIServer()

        print("Uninstalled SnapClip LaunchAgent.")
        print(restored
            ? "  Restored original com.apple.screencapture preferences."
            : "  No defaults backup found; existing com.apple.screencapture preferences left untouched.")
    }
}
