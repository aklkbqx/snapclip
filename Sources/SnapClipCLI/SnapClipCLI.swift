import AppKit
import Foundation
import SnapClipCore

enum SnapClipVersion {
    static let current = "0.5.1"
}

@main
struct SnapClipCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "help"
        let flags = Array(args.dropFirst())

        do {
            switch command {
            case "run":
                try runDaemon(args: flags)
            case "install":
                try runInstall(args: flags)
            case "uninstall":
                try runUninstall()
            case "status":
                try runStatus(args: flags)
            case "doctor":
                try runDoctor(args: flags)
            case "config":
                try runConfig(args: flags)
            case "clean":
                try runClean(args: flags)
            case "donate", "sponsor":
                try runDonate(args: flags)
            case "version", "--version", "-v":
                print("snapclip \(SnapClipVersion.current)")
            case "help", "--help", "-h":
                printUsage()
            default:
                fputs("Unknown command '\(command)'.\n\n", stderr)
                printUsage()
                exit(2)
            }
        } catch {
            fputs("snapclip error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func runDonate(args: [String]) throws {
        var jsonOutput = false
        var openBrowser = false
        var channel: String?

        for arg in args {
            switch arg {
            case "--json":
                jsonOutput = true
            case "--open":
                openBrowser = true
            default:
                if arg.hasPrefix("-") {
                    throw CLIError.invalidArgument("Unknown option for donate: \(arg)")
                }
                if arg.lowercased() == "open", channel == nil, !openBrowser {
                    openBrowser = true
                } else if channel == nil {
                    channel = arg
                } else {
                    throw CLIError.invalidArgument("Usage: snapclip donate [github] [--open] [--json]")
                }
            }
        }

        let validated = try SnapClipSupport.buildReport(channel: channel, opened: false)
        if openBrowser {
            guard let url = URL(string: validated.url), NSWorkspace.shared.open(url) else {
                throw CLIError.openBrowserFailed(validated.url)
            }
        }

        let report = try SnapClipSupport.buildReport(channel: channel, opened: openBrowser)
        if jsonOutput {
            try printJSON(report)
            return
        }

        print("Support SnapClip")
        print("  GitHub Sponsors:  \(report.githubSponsors)")
        if report.opened {
            print("\nOpened GitHub Sponsors in your browser.")
        } else {
            print("\nRun 'snapclip donate --open' to open in your browser.")
        }
    }

    static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func printUsage() {
        print("""
        SnapClip \(SnapClipVersion.current): macOS screenshot to clipboard, disk, and floating preview

        Usage:
          snapclip <command> [options]

        Commands:
          run [--config <path>] [--clipboard-only] [--no-preview]
              Run the watcher daemon (invoked by LaunchAgent)
          install [--no-load] [--migrate-agent <label>]
              Back up macOS screencapture defaults, configure staging, and install LaunchAgent
          uninstall
              Unload LaunchAgent and restore backed-up screencapture defaults
          status [--json]
              Show daemon and staging summary
          doctor [--json] [--conflict-agent <label>]
              Run diagnostics and exit non-zero on issues
          config [show|init|path]
              Inspect or initialize ~/.config/snapclip/config.json
          clean <file>... [--output <dir>] [--in-place] [--json]
              Save copies of images and mov/mp4 videos without metadata; --in-place replaces the originals
          donate [github] [--open] [--json]
              Show or open the GitHub Sponsors support link
          version
              Print version
        """)
    }
}

enum CLIError: LocalizedError {
    case invalidArgument(String)
    case launchdFailed(String)
    case openBrowserFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return msg
        case .launchdFailed(let msg): return "launchctl bootstrap failed: \(msg)"
        case .openBrowserFailed(let url): return "Could not open browser for \(url)"
        }
    }
}
