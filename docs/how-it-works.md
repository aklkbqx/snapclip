# How SnapClip works

```text
  Cmd+Shift+3 / 4 / 5 --> ~/.local/state/snapclip/staging --> remove metadata --+--> clipboard (PNG + TIFF)
                                                                                +--> ~/Desktop/image-7f3a9c2e.png
                                                                                +--> corner preview on cursor display
```

SnapClip does not capture your screen or listen to the keyboard. macOS's own `screencapture` still takes every screenshot. That is why SnapClip needs no Screen Recording or Accessibility permission.

## What `snapclip install` changes

- Backs up your current `com.apple.screencapture` settings to `~/.local/state/snapclip/backup-defaults.json`.
- Sets `show-thumbnail = 0`. With the stock thumbnail on, macOS holds the file back until the thumbnail goes away (about 5 seconds). With it off, the file is written right away and SnapClip shows its own preview card for both screenshots and finished screen recordings.
- Points screenshots (and screen recordings when `watchScreenRecordings` is enabled) at a staging folder (`~/.local/state/snapclip/staging`).
- Loads a `LaunchAgent` (`com.snapclip.agent`) that runs `snapclip run`.

`snapclip uninstall` reverses all of this.

## The pipeline

`SnapClipCore` watches the staging folder with kernel vnode notifications (`O_EVTONLY`). For each new file it:

1. Sorts pending captures oldest-first, so quick bursts keep their order.
2. Waits until the media is complete: images check format trailers, byte stability, and `ImageIO` pixel dimensions; screen recordings wait without blocking screenshots until `AVFoundation` reports a finalized playable asset and size stops changing.
3. For screenshots, removes metadata in memory and checks the result (see [Metadata cleaning](#metadata-cleaning)).
4. Writes the cleaned PNG and, when enabled and verified, an LZW-compressed TIFF onto a single `NSPasteboardItem`.
5. With `keepFile` enabled, saves the cleaned image as a new file in `destinationDirectory` (adding a number if the name is taken) and removes the staged original.
6. For screen recordings, removes metadata inside the file, moves it into `destinationDirectory`, and copies its URL to the clipboard (`public.file-url`) when `copyScreenRecordingsToClipboard` is on.
7. Displays the bottom-right corner preview card when enabled. Drag a saved file normally or Option-drag a screenshot to send its pixels. A recording always needs its file. If an edit cannot update the file, dragging sends only the edited image.

Files are matched by extension (`png`, `jpg`, `jpeg`, `heic`, `tiff`, `tif`, `webp`, plus `mov` / `mp4` when `watchScreenRecordings` is on), not by an English `Screenshot` prefix, so localized macOS file names work.

## Clipboard recovery

SnapClip checks the clipboard change count again after encoding. A new capture or a copy from another app cancels pending automatic writes and edits to the old clipboard item. A failed screenshot write gets one retry after 120 ms. If the file was saved, the preview says `Saved only`.

If neither destination received the screenshot, a separate window offers **Retry Copy**, **Save As**, or **Discard**, even with previews off. Retry Copy is an explicit request to replace the current clipboard. The window holds the image in memory with your metadata settings applied. It has no timeout. Quitting, restarting, or upgrading SnapClip closes it and loses that in-memory copy.

In clipboard-only mode SnapClip removes the staging file after a successful copy or handoff to a recovery window. Up to three windows can be open. Further unsent screenshots remain in staging for a later scan. With file saving enabled, a failed save moves the original to the `failed` folder under the state directory when possible. Staged and failed originals can still have metadata. Review them before sharing.

## Metadata cleaning

A stock macOS screenshot says "Screenshot" in its EXIF and XMP data, has the capture time in its name, and carries file tags with the capture type and screen area. With `stripMetadata` on (the default), SnapClip handles images like this:

- **PNG:** rebuilt from only the parts needed to display it. Compressed pixel data is copied as is.
- **JPEG:** metadata segments are dropped without compressing the picture again. Rotation is kept.
- **HEIC, TIFF, WebP:** converted to PNG, because macOS cannot reliably strip these formats.
- **Colour profiles:** sRGB, Display P3, and Adobe RGB are kept, written from macOS's own standard copy. Any other profile can identify a monitor, so the image is converted to sRGB or Display P3. Damaged files and PNGs with a rotation tag are also encoded again; every other PNG and JPEG keeps its exact pixels.
- **File tags:** the result is a new file, so it has none of the original's extended attributes. macOS may add its own `com.apple.provenance`. Finder and Spotlight no longer list the file as a screenshot.

Screen recordings are cleaned inside the file, so even a very long one needs no extra disk space and no export. SnapClip blanks the author tag and other metadata, sets the recording times to zero, and removes the file tags. The video and sound data are not touched.

The result is checked again before use. If anything unexpected is left, or the file cannot be read, nothing is copied or saved: the preview card shows `Not copied`, and the original stays in `~/.local/state/snapclip/failed`.

What cleaning does not cover:

- Anything visible in the picture, such as names, tabs, or the clock.
- Technical details a player needs, such as the picture size, frame rate, and codec of a recording.
- The file's creation date on your own disk.

`snapclip clean` treats existing files the same way. A cleaned copy of a video gets new file dates. For an existing video, `--in-place` cleans and checks a temporary copy in the same folder before replacing the original. This keeps its creation date and can require space for another full copy. Videos with a kind of track SnapClip does not know, such as the location or motion data some phones add, are refused and left unchanged.

`snapclip doctor` cleans a small test image (`metadata_clean`) to confirm this still works on your macOS version.

## Sensitive text warning

After a screenshot is copied, saved, and shown, SnapClip reads its text with Apple's Vision framework on your Mac. If it finds something that looks like a password, key, email address, card number, phone number, Thai national ID number, or Thai bank account number, the card shows `Sensitive` and a Redact button. Redact paints solid black boxes into the picture and replaces both the clipboard and the saved file, so the covered text is not in either one.

The daemon logs detection without including the recognized text, its category, or the capture path. Set `detectSensitiveText` to `false` to turn this off.

What the warning does not cover:

- The first version is already on the clipboard when the warning appears. A clipboard manager or a synced clipboard may have kept it. Set `clipboardOnThisMacOnly` to `true` to keep copies off your other Apple devices; it does not stop clipboard history apps on this Mac.
- Recognition can miss text, especially small or stylized text. Check the picture before you share it.
- It reads English and Thai. Thai ID and account numbers written without dashes or spaces are found only next to a label such as `เลขบัตรประชาชน` or `เลขบัญชี`, because order numbers and timestamps look the same.
- Screen recordings are not checked.
- After SnapClip starts, macOS can take up to a minute to load the recognition model. A card that closes before then shows no warning.

## Cover areas by hand

Every screenshot card has a Cover button, whether or not a warning appeared. It opens the screenshot in a larger window. Drag a box over each thing you want to hide, then press Cover (Return). Undo (⌘Z) removes the last box, and Cancel (Esc) closes the window without changing anything.

The boxes are painted solid black into the picture, which then replaces both the clipboard and the saved file. Nothing outside the boxes changes, and adding or removing the frame later does not bring the covered parts back. The card stays open while you choose.

- The first version is already on the clipboard while you choose, so paste only after the card shows `Covered`.
- If you take another screenshot in the meantime, the clipboard keeps the newer one, and only the saved file is covered.
- If the saved file was moved, edited, or locked, it is left alone and SnapClip says so.
- Very tall screenshots are shown small, because the window has no zoom.

## Presentation frame

Hover over the card and click the frame button to put the screenshot on a soft background with rounded corners and a shadow. This replaces both the clipboard and the saved file; click again while the card is open to undo it. The screenshot keeps its full size and is not scaled. Nothing is framed unless you click.

Neither edit touches a file that another app has moved or changed, or a clipboard that already holds a newer capture. The card says so when that happens.

Custom workflows can hook in through the `CapturePostProcessor` and `CaptureActionSink` protocols without changing the watcher.
