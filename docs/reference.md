# Commands and configuration

## Commands

| Command | What it does |
| --- | --- |
| `snapclip install [--no-load] [--migrate-agent <label>]` | Back up `screencapture` settings, point them at the staging folder, and load the `LaunchAgent` |
| `snapclip uninstall` | Unload the `LaunchAgent` and restore the backed-up `screencapture` settings |
| `snapclip status [--json]` | Print agent health, how many captures are waiting, and the destination folder |
| `snapclip doctor [--json] [--conflict-agent <label>]` | Check the binary, folders, `screencapture` settings, `launchd` state, and metadata cleaning |
| `snapclip clean <file>... [--output <dir>] [--in-place] [--json]` | Save copies of images and `.mov` / `.mp4` videos without metadata next to the originals, or in `--output`. `--in-place` replaces originals after cleaning. A video needs temporary space in its folder. Exits with 1 if any file fails; the others are still cleaned |
| `snapclip config [show\|init\|path]` | Print the active config, write the defaults to a file, or print the file path |
| `snapclip donate [github] [--open] [--json]` | Print the GitHub Sponsors URL, or open it in your browser |
| `snapclip version` | Print the installed version |
| `snapclip run [--config <path>] [--clipboard-only] [--no-preview]` | Run the watcher in the foreground. `launchd` starts this for you; run it by hand only to debug |

<p align="center">
  <img src="assets/cli.gif" alt="Terminal recording of snapclip version, snapclip config show, and snapclip donate" width="750" />
</p>

## Configuration

The config file is `~/.config/snapclip/config.json`. Create it with:

```sh
snapclip config init
```

Every key is optional; omitted keys use these defaults:

```json
{
  "clipboardOnThisMacOnly": false,
  "copyScreenRecordingsToClipboard": true,
  "destinationDirectory": "~/Desktop",
  "detectSensitiveText": true,
  "fileNaming": "neutral",
  "includeTiffOnPasteboard": true,
  "keepFile": true,
  "logPath": "~/Library/Logs/snapclip.log",
  "maxLogSizeBytes": 1048576,
  "previewAutoDismissSeconds": 4.5,
  "previewHoverDismissSeconds": 2.5,
  "showFloatingPreview": true,
  "stagingDirectory": "~/.local/state/snapclip/staging",
  "stateDirectory": "~/.local/state/snapclip",
  "stripMetadata": true,
  "watchScreenRecordings": true
}
```

| Key | Meaning |
| --- | --- |
| `destinationDirectory` | Where finished screenshots are saved |
| `keepFile` | `false` enables clipboard-only screenshots. A failed copy can open a [recovery window](how-it-works.md#clipboard-recovery) even with `--no-preview` |
| `stripMetadata` | Remove metadata from screenshots and screen recordings before they are copied or saved. HEIC, TIFF, and WebP images become PNG |
| `fileNaming` | `"neutral"` saves captures under a random name such as `image-7f3a9c2e.png` or `video-7f3a9c2e.mov`; `"original"` keeps the macOS name. With `"original"`, `snapclip clean` names copies `<name>-clean` |
| `detectSensitiveText` | Look for passwords, keys, email addresses, card numbers, phone numbers, Thai ID numbers, and Thai bank account numbers in each screenshot, on this Mac, and warn on the preview card. Needs `showFloatingPreview` |
| `showFloatingPreview` | Show the corner preview card |
| `previewAutoDismissSeconds` / `previewHoverDismissSeconds` | How long the card stays, and how long after the pointer leaves it (minimum 0.5) |
| `includeTiffOnPasteboard` | Also put a TIFF copy on the clipboard next to the PNG |
| `watchScreenRecordings` | Route `Cmd+Shift+5` `.mov` / `.mp4` screen recordings to the destination folder and show a corner preview card |
| `copyScreenRecordingsToClipboard` | Copy finished `mov` / `mp4` screen recordings to the clipboard as a pasteable file URL (`Cmd+V`) |
| `clipboardOnThisMacOnly` | `true` asks macOS not to share copied captures with your other Apple devices through Universal Clipboard. Clipboard history apps on this Mac still see them |
| `stagingDirectory` | The folder macOS writes captures to before SnapClip handles them |
| `stateDirectory`, `logPath`, `maxLogSizeBytes` | Internal state, log file, and log size limit (minimum 16384) |
