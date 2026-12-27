import MachO
import Foundation
import SnapClipCore

extension SnapClipCLI {
    static func resolveExecutablePath() -> String {
        SystemDefaultsManager.resolveLaunchAgentExecutablePath(
            argumentZero: CommandLine.arguments[0],
            environmentPATH: ProcessInfo.processInfo.environment["PATH"],
            fallbackMachOPath: queryMachOExecutablePath()
        )
    }

    private static func queryMachOExecutablePath() -> String? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func launchdDomain() -> String {
        "gui/\(getuid())"
    }

    static func isLaunchAgentLoaded(label: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["print", "\(launchdDomain())/\(label)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    static func unloadLaunchAgent(label: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["bootout", "\(launchdDomain())/\(label)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return }
        proc.waitUntilExit()

        // launchd can continue tearing down the service briefly after bootout exits.
        for _ in 0..<30 where isLaunchAgentLoaded(label: label) {
            usleep(50_000)
        }
    }

    static func bootstrapLaunchAgent(plistURL: URL) throws {
        var lastError = ""
        for attempt in 0..<4 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            proc.arguments = ["bootstrap", launchdDomain(), plistURL.path]
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            try proc.run()
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                return
            }
            lastError = errText.trimmingCharacters(in: .whitespacesAndNewlines)
            if attempt < 3 {
                usleep(250_000)
            }
        }
        throw CLIError.launchdFailed(lastError)
    }

    static func refreshSystemUIServer() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        proc.arguments = ["SystemUIServer"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return }
        proc.waitUntilExit()
    }
}
