# Changelog

## 0.5.1 (2026-12-28)

- Retry a failed screenshot copy once. If there is no saved file, offer Retry Copy, Save As, and Discard even with previews off. Resolve recovery windows before quitting.
- Check clipboard ownership again before writing. Edits leave newer clipboard content alone. Option-drag sends screenshot pixels without the file URL.
- Check converted PNG and TIFF data before publishing. Omit capture names, paths, and text categories from normal daemon logs.
- Clean existing videos on a temporary copy before replacing them with `clean --in-place`. Protect files changed during processing and handle failed moves across volumes.
- Restore the previous capture preferences on a failed LaunchAgent upgrade and retain the original uninstall backup.

## 0.5.0 (2026-12-28)

- Add a Cover button to every screenshot card. Drag boxes over anything you want to hide; they become solid black in both the clipboard and the saved file.
- Warn about Thai national ID numbers, Thai bank account numbers, and passwords labelled in Thai. Recognition now makes a second pass for Thai text, so the warning takes a little longer to appear.
- Add `clipboardOnThisMacOnly` (defaults to `false`) to keep copied captures from being shared with your other Apple devices through Universal Clipboard.
- `snapclip clean` now also cleans `.mov` and `.mp4` videos, without compressing them again.
- Release archives no longer contain the build machine's user name or folder paths.

## 0.4.0 (2026-12-26)

- Remove metadata from every screenshot before it reaches the clipboard or `destinationDirectory`: EXIF, XMP, text, timestamps, monitor-specific colour profiles, and the extended attributes macOS adds. PNG and JPEG are cleaned without re-encoding, except when a monitor profile has to be converted; HEIC, TIFF, and WebP become PNG. Finder and Spotlight no longer list saved files as screenshots.
- Remove the author tag, recording times, and extended attributes from screen recordings. This happens inside the file, without exporting it again, and leaves the video and sound data unchanged.
- Never copy or save a capture that could not be cleaned. The preview card shows `Not copied`, and the original stays in `~/.local/state/snapclip/failed`.
- **Changed default:** save captures under a neutral name such as `image-7f3a9c2e.png` or `video-7f3a9c2e.mov`, with no date or time. Set `fileNaming` to `"original"` to keep the macOS name, and `stripMetadata` to `false` to turn cleaning off.
- Warn on the preview card when a screenshot seems to show a password, key, email address, card number, or phone number. Redact covers it with solid boxes in the clipboard and the saved file. Text is read on the Mac and never logged. Turn it off with `detectSensitiveText`.
- Add a frame button to the preview card that puts the screenshot on a background with rounded corners and a shadow, at full size. Click again to undo.
- Add `snapclip clean <image>...` to clean existing images, with `--output`, `--in-place`, and `--json`.
- Add a `metadata_clean` check to `snapclip doctor`.

## 0.3.0 (2026-11-18)

- Copy finalized `Cmd+Shift+5` screen recordings (`.mov` / `.mp4`) to the macOS clipboard as a native file URL (`public.file-url`) after moving them to `destinationDirectory`, enabling direct `Cmd+V` pasting into Finder, chat apps, and browsers.
- Add `copyScreenRecordingsToClipboard` option to `SnapClipConfig` (defaults to `true`) and show a `Copied · m:ss` badge on the video corner preview card when copied.
- Wait for `launchd` teardown and retry `launchctl bootstrap` cleanly in `snapclip install` to avoid transient I/O errors during upgrades.

## 0.2.0 (2026-11-18)

- Route `Cmd+Shift+5` screen recordings (`location-screenrecording`) through staging when `watchScreenRecordings` is enabled so recordings appear in the corner preview card instead of finishing silently when macOS `show-thumbnail` is disabled.
- Check recording completion via `AVFoundation` (`isPlayable` + size stability) so long or paused recordings are never quarantined mid-recording and never block concurrent screenshots.
- Show first-frame corner preview thumbnails with a `Saved` duration badge and play indicator for finished `.mov` / `.mp4` recordings (click to open, drag to share, or move to Trash) while leaving the clipboard untouched.
- Add `screencapture_recording_location` checks to `snapclip doctor` and expanded startup drift warnings in `CaptureWatcher`.

## 0.1.0 (2026-11-14)

- Initial modular Swift Package (`SnapClipCore`, `SnapClipUI`, `SnapClipCLI`) targeting macOS 14+ with zero third-party dependencies.
- Serial staging watcher (`O_EVTONLY`), async stability reader (`StabilityReader`), bounded quarantine retries for unreadable files, and atomic PNG + LZW-compressed TIFF clipboard copy.
- Mouse-screen AppKit preview card (`FloatingThumbnailController`, `ThumbnailPreviewView`) with `1x`-aligned drawing, drag-out, swipe/right-click dismiss, and macOS Trash action.
- Reversible CLI lifecycle (`run`, `install`, `uninstall`, `status`, `doctor`, `config`, `donate`, `version`) with `ProcessFileLock` and clean `SIGINT`/`SIGTERM` shutdown.
- Local verification (`scripts/verify.sh`), universal (`arm64` + `x86_64`) tarball + `SHA256SUMS` packaging (`scripts/package.sh`), and Homebrew tap helper (`scripts/update-homebrew-tap.sh`).
