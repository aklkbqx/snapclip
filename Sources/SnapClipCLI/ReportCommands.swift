import Foundation
import SnapClipCore

extension SnapClipCLI {
    static func runStatus(args: [String]) throws {
        let report = try collectReport(conflictLabel: nil)
        if args.contains("--json") {
            try printJSON(report)
            return
        }
        print("SnapClip \(SnapClipVersion.current)")
        print("  Status:       \(report.healthy ? "healthy" : "attention needed")")
        print("  LaunchAgent:  \(report.launchAgentLabel) (\(report.launchAgentLoaded ? "loaded" : "not loaded"))")
        print("  Staging:      \(report.stagingPath) (\(report.stuckFilesInStaging) pending)")
        print("  Destination:  \(report.destinationPath)")
    }

    static func runDoctor(args: [String]) throws {
        var jsonOutput = false
        var conflictLabel: String?
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--json":
                jsonOutput = true
            case "--conflict-agent":
                idx += 1
                guard idx < args.count, !args[idx].isEmpty else {
                    throw CLIError.invalidArgument("--conflict-agent requires a LaunchAgent label")
                }
                conflictLabel = args[idx]
            default:
                throw CLIError.invalidArgument("Unknown option for doctor: \(args[idx])")
            }
            idx += 1
        }

        let report = try collectReport(conflictLabel: conflictLabel)
        if jsonOutput {
            try printJSON(report)
        } else {
            print("SnapClip Doctor (\(report.healthy ? "PASS" : "ISSUES FOUND"))")
            for check in report.checks {
                let badge = check.ok ? "[OK]" : "[FAIL]"
                print("  \(badge) \(check.name): \(check.detail)")
            }
        }
        if !report.healthy {
            exit(1)
        }
    }

    static func runConfig(args: [String]) throws {
        let sub = args.first ?? "show"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = SnapClipConfig.expandPath(SnapClipConfig.defaultConfigPath, homeDirectory: home)

        switch sub {
        case "path":
            print(path)
        case "init":
            if FileManager.default.fileExists(atPath: path) {
                print("Config already exists at \(path)")
            } else {
                try SnapClipConfig().save(to: path, homeDirectory: home)
                print("Created default config at \(path)")
            }
        case "show":
            let config = try SnapClipConfig.load(from: path, homeDirectory: home)
            try printJSON(config)
        default:
            throw CLIError.invalidArgument("Unknown config action '\(sub)' (expected: show | init | path)")
        }
    }

    private static func collectReport(conflictLabel: String?) throws -> DoctorReport {
        let config = try SnapClipConfig.load()
        let manager = SystemDefaultsManager()
        let conflictLoaded = conflictLabel.map { isLaunchAgentLoaded(label: $0) } ?? false
        return manager.buildDoctorReport(
            config: config,
            binaryPath: resolveExecutablePath(),
            launchAgentLoaded: isLaunchAgentLoaded(label: SystemDefaultsManager.launchAgentLabel),
            conflictingAgentLabel: conflictLabel,
            conflictingAgentLoaded: conflictLoaded
        )
    }
}
