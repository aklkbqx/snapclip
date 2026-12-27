import AppKit
import SnapClipUI
import Foundation
import SnapClipCore

extension SnapClipCLI {
    static func runDaemon(args: [String]) throws {
        var configPath: String?
        var clipboardOnly = false
        var noPreview = false
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--config":
                idx += 1
                guard idx < args.count else {
                    throw CLIError.invalidArgument("--config requires a file path")
                }
                configPath = args[idx]
            case "--clipboard-only":
                clipboardOnly = true
            case "--no-preview":
                noPreview = true
            default:
                throw CLIError.invalidArgument("Unknown option for run: \(args[idx])")
            }
            idx += 1
        }

        var config = try SnapClipConfig.load(from: configPath)
        if clipboardOnly { config.keepFile = false }
        if noPreview { config.showFloatingPreview = false }

        let daemonLock = ProcessFileLock(stateDirectory: config.stateURL())
        try daemonLock.acquire()

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)

            let previewController = FloatingThumbnailController()
            // The warning lives on the card, so without a card there is nothing to scan for.
            let detector = config.detectSensitiveText && config.showFloatingPreview
                ? VisionSensitiveContentDetector() : nil
            detector?.preload()
            let pipeline = SnapClipPipeline(
                config: config,
                pasteboardWriter: SystemPasteboardWriter(thisMacOnly: config.clipboardOnThisMacOnly),
                previewPresenter: previewController,
                sensitiveContentDetector: detector
            )
            let watcher = CaptureWatcher(config: config, pipeline: pipeline)

            do {
                try watcher.start()
            } catch {
                daemonLock.release()
                fputs("snapclip failed to start: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

            let signalSources = installSignalHandlers {
                watcher.stop()
                daemonLock.release()
                app.terminate(nil)
            }
            withExtendedLifetime(signalSources) {
                app.run()
            }
            watcher.stop()
            daemonLock.release()
        }
    }

    private static func installSignalHandlers(onShutdown: @escaping @MainActor () -> Void) -> [DispatchSourceSignal] {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        return [SIGINT, SIGTERM].map { sig in
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    onShutdown()
                }
            }
            source.resume()
            return source
        }
    }
}
