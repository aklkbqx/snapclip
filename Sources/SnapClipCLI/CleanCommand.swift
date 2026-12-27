import Foundation
import SnapClipCore

extension SnapClipCLI {
    static func runClean(args: [String]) throws {
        var inputs: [String] = []
        var placement = MediaCleaner.Placement.besideOriginal
        var jsonOutput = false
        var onlyPaths = false
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case _ where onlyPaths || !arg.hasPrefix("-"):
                inputs.append(arg)
            case "--":
                onlyPaths = true
            case "--json":
                jsonOutput = true
            case "--in-place", "--output":
                guard placement == .besideOriginal else {
                    throw CLIError.invalidArgument("Use either --in-place or --output, once")
                }
                if arg == "--in-place" {
                    placement = .inPlace
                } else {
                    idx += 1
                    guard idx < args.count else {
                        throw CLIError.invalidArgument("--output requires a folder path")
                    }
                    placement = .directory(URL(fileURLWithPath: args[idx], isDirectory: true))
                }
            default:
                throw CLIError.invalidArgument("Unknown option for clean: \(arg)")
            }
            idx += 1
        }
        guard !inputs.isEmpty else {
            throw CLIError.invalidArgument("Usage: snapclip clean <file>... [--output <dir>] [--in-place] [--json]")
        }

        let naming = try SnapClipConfig.load().fileNaming
        let cleaner = MediaCleaner()
        let results = inputs.map { input in
            do {
                let output = try cleaner.clean(URL(fileURLWithPath: input), placement: placement, naming: naming)
                return CleanResult(input: input, output: output.path, error: nil)
            } catch {
                return CleanResult(input: input, output: nil, error: error.localizedDescription)
            }
        }

        if jsonOutput {
            try printJSON(results)
        } else {
            for result in results {
                if let output = result.output {
                    print("\(result.input) -> \(output)")
                } else {
                    fputs("\(result.input): \(result.error ?? "failed")\n", stderr)
                }
            }
        }
        if results.contains(where: { $0.error != nil }) { exit(1) }
    }
}

private struct CleanResult: Encodable {
    let input: String
    let output: String?
    let error: String?
}
