<div align="center">

# SnapClip

**Every macOS screenshot goes to your clipboard and your Desktop right away.**

[![Release](https://img.shields.io/github/v/release/aklkbqx/snapclip?color=FF891A&label=Release&style=flat-square)](https://github.com/aklkbqx/snapclip/releases)
[![Homebrew](https://img.shields.io/badge/Homebrew-aklkbqx%2Fsnapclip-FBB040?style=flat-square&logo=homebrew&logoColor=white)](#install)
[![License: MIT](https://img.shields.io/badge/License-MIT-34C759.svg?style=flat-square)](LICENSE)

<img src="docs/assets/showcase.gif" alt="SnapClip copying a Cmd+Shift+4 screenshot to the clipboard, saving the PNG to Desktop immediately, pasting it with Cmd+V, and showing a corner preview card with Trash and Close buttons" width="800" />

</div>

## What it does

With stock macOS, `Cmd+Shift+4` saves a file but does not copy it, and the file waits about 5 seconds for the corner thumbnail to go away. `Cmd+Ctrl+Shift+4` copies but saves no file. SnapClip gives you both:

- **Copied at once.** Press `Cmd+Shift+3`, `4`, or `5`, then paste with `Cmd+V`.
- **Saved at once.** The file lands on your Desktop with no 5-second wait.
- **No hidden details.** Screenshots are cleaned of metadata before they are copied or saved, and get a neutral name such as `image-7f3a9c2e.png` with no date or time.
- **Warns about secrets.** If a screenshot seems to show a password, key, email address, card number, phone number, Thai ID number, or Thai bank account number, the card offers to cover it. The check runs on your Mac.
- **No permissions.** macOS still takes the screenshot, so SnapClip needs no Screen Recording or Accessibility access.

A small preview card shows up in the corner without taking focus. Drag it into another app (hold Option to send only the screenshot pixels), click to open it in Preview, or hover for Trash, Close, a button that covers areas you choose with solid black boxes, and a button that adds a presentation frame.

## Install

macOS 14 or newer, Apple silicon or Intel.

```sh
brew install aklkbqx/snapclip/snapclip
snapclip install
```

That is all. Take a screenshot to try it. `snapclip doctor` checks the setup if something looks off.

Other ways to install (release archive, build from source): [docs/install.md](docs/install.md).

To undo everything and restore your original screenshot settings:

```sh
snapclip uninstall
```

## Settings

The two most common changes go in `~/.config/snapclip/config.json`:

```json
{
  "destinationDirectory": "~/Pictures/Screenshots",
  "keepFile": true
}
```

- `destinationDirectory`: where screenshots are saved (default `~/Desktop`).
- `keepFile`: set to `false` for clipboard-only screenshots. If the copy fails twice, choose Retry Copy, Save As, or Discard in a recovery window. This works even with previews off. Resolve these windows before quitting or upgrading. See [recovery and storage](docs/how-it-works.md#clipboard-recovery).

- `fileNaming`: set to `"original"` to keep the macOS name, such as `Screenshot 2026-12-25 at 10.30.00.png`.
- `clipboardOnThisMacOnly`: set to `true` so copies are not shared with your iPhone, iPad, or other Macs through Universal Clipboard.

All options and commands: [docs/reference.md](docs/reference.md).

## Clean images and videos you already have

```sh
snapclip clean photo.jpg old-screenshot.png recording.mov
```

This saves cleaned copies next to the originals. Add `--in-place` to replace the originals. Allow space for a temporary copy of each video. Some videos, such as those with extra location or motion tracks from a phone, are refused rather than partly cleaned.

## FAQ

**What does cleaning remove?**
EXIF, XMP, text comments, timestamps, GPS, and colour profiles that belong to one monitor, plus the tags macOS attaches to screenshot files. PNG and JPEG pixels are not changed, unless the image uses a monitor's own colour profile; then it is converted to a standard one. Screen recordings lose their author tag and recording time; the video and sound are not changed. If a capture cannot be cleaned, SnapClip does not copy or save it and tells you so. Cleaning does not hide what is visible in the picture. Details: [docs/how-it-works.md](docs/how-it-works.md#metadata-cleaning).

**Can I rely on the sensitive text warning?**
Treat it as a second pair of eyes. It can miss text, and the first version is already on the clipboard when the warning appears, so a clipboard manager may have kept it. Details: [docs/how-it-works.md](docs/how-it-works.md#sensitive-text-warning).

**How does it work without Screen Recording permission?**
SnapClip does not record the screen or watch the keyboard. `snapclip install` points macOS's own screenshots at a private folder, and SnapClip copies and moves each finished file from there. Details: [docs/how-it-works.md](docs/how-it-works.md).

**Does it work with screen recordings and non-English macOS?**
Yes. Finished `Cmd+Shift+5` recordings move to the same folder, copy to the clipboard as a pasteable video file (`Cmd+V`), and show a corner preview card. Files are matched by type, not by an English name.

**Does it send anything over the network?**
No. No network connections and no telemetry. See [SECURITY.md](SECURITY.md).

## More

[How it works](docs/how-it-works.md) ·
[Contributing](CONTRIBUTING.md) ·
[Security](SECURITY.md) ·
[Sponsor](https://github.com/sponsors/aklkbqx) ·
[MIT License](LICENSE)
