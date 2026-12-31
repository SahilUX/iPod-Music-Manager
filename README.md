# iPod Music Manager

A native macOS app for converting your self-hosted [Navidrome](https://www.navidrome.org/) FLAC library into Apple Music — with full metadata, artwork, and automatic playlist sync.

---

## App Icons

<p align="center">
  <img src="iPodMusicManager/Assets.xcassets/AppIcon.appiconset/icon_512x512.png" width="160" alt="Waveform icon" />
  &nbsp;&nbsp;&nbsp;&nbsp;
  <img src="iPodMusicManager/Assets.xcassets/AppIcon-ClickWheel.appiconset/icon_512x512.png" width="160" alt="ClickWheel icon" />
</p>
<p align="center">
  <sub>Waveform (default) &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp; ClickWheel</sub>
</p>

Switch icons in **Settings → General → App Icon**.

---

## Features

| | |
|---|---|
| **Navidrome browser** | Browse artists → albums → tracks with artwork, direct from your server |
| **Format & quality choice** | Output AAC, Apple Lossless (ALAC), MP3, or FLAC — with Maximum/High/Medium/Low (320/256/192/128 kbps) tiers for lossy formats, and an album-art embedding toggle |
| **FLAC conversion pipeline** | ffmpeg + Apple's `afconvert` (AAC) with full metadata/artwork injection; verifies each track actually lands in Apple Music |
| **Zero-copy import** | Temp files are deleted once Music confirms its own copy. If Music's copy-to-Media-folder setting is off, the run stops and keeps the file so no track points at a deleted file. |
| **Linked playlist sync** | Mirror any Navidrome playlist to Apple Music — additions and removals — on a configurable timer; reconciles membership every sync |
| **Library-only links** | Optionally import a playlist's songs into the library with no Apple Music playlist (reach the iPod via whole-library sync) |
| **Re-process library** | Scan for tracks with a unique Navidrome FLAC match or a stored database ID from their import (covers local drops and multi-artist tags). Ambiguous or legacy records are skipped. Artwork changes update in place. Format or quality changes require confirmation and can lose play counts, ratings, and date added. |
| **Local FLAC drop** | Drag files or folders straight into the app as an alternative to browsing |
| **Queue panel** | Per-track progress: downloading → converting → importing |
| **History** | Log of every completed or failed conversion in the current session |

> **Note on Apple Music & the iPod:** Apple Music can't import FLAC — choose **Apple Lossless** for lossless. A classic iPod mini plays ALAC only up to 16-bit/48 kHz, so keep hi-res in Apple Music and enable Finder's "Convert higher bit rate songs to 256 kbps AAC" when syncing the iPod.

---

## Requirements

- macOS 14 Sonoma or later
- [ffmpeg](https://formulae.brew.sh/formula/ffmpeg): `brew install ffmpeg`
- A running [Navidrome](https://www.navidrome.org/) instance (any version with Subsonic API)

---

## Installation

1. Download `iPod-Music-Manager-vX.X.zip` from [Releases](../../releases)
2. Unzip and drag **iPod Music Manager.app** to `/Applications`
3. Open the app → **Settings (⌘,)** → enter your Navidrome URL + credentials → **Save & Test**. HTTPS is recommended. HTTP remains available for local servers and sends traffic unencrypted.

---

## Building from source

```bash
# Prerequisites: Xcode 15+, xcodegen
brew install xcodegen

git clone https://github.com/SahilUX/iPod-Music-Manager
cd iPod-Music-Manager
xcodegen generate
open iPodMusicManager.xcodeproj
```

Set your **Team** in Signing & Capabilities, then `⌘R`.

---

## Workflow

```
Navidrome (FLAC)
    │
    ▼  download to $TMPDIR
ConversionPipeline → chosen format/quality
   • AAC : ffmpeg → WAV → afconvert (-b <bitrate>) → inject tags/art
   • ALAC: ffmpeg -c:a alac (single pass, keeps source resolution)
   • MP3 : ffmpeg -c:a libmp3lame -b:a <bitrate>
   • FLAC: passthrough copy
    │
    ▼  osascript (add POSIX file) — returns new track's database ID
Apple Music library (+ playlist, added by database ID)
    │
    ▼  verify Music's copy, cleanup
Temp files deleted after Music's own copy is confirmed
```

Tracks are identified across sources by normalized title + primary artist (so multi-artist / "feat." tracks match), while playlist add/remove/replace operate by Apple Music **database ID** — see `ARCHITECTURE.md` for the architecture and rationale.

---

## Linked Playlist Sync

1. Go to **Linked Playlists** in the sidebar
2. Click **+** → pick a Navidrome playlist → name the Apple Music playlist → set sync interval
3. The app syncs immediately, then on your chosen schedule (15 min → 24 hr)
4. Tracks removed from the Navidrome playlist are removed from the Apple Music playlist on the next sync (the library copy is kept)
5. Each sync reconciles membership — tracks already in your library but missing from the playlist are re-added, and missing tracks are re-downloaded. If Music's library can't be read, the sync stops and retries on the next interval instead of treating the library as empty.
6. Toggle **Library only (no playlist)** on a link to import its songs into the library without creating an Apple Music playlist

> **Finder only lists non-empty playlists** for iPod sync — if a linked playlist doesn't appear, sync it so it has tracks.

---

## Releases

| Version | Notes |
|---|---|
| v2.1 | Playlist-membership reconciliation; library-only links |
| v2.0 | Format/quality selection, album-art toggle, library re-processing, tolerant matching, data-loss-safe replace |
| [v1.0](../../releases/tag/v1.0) | Initial release |

See **`ARCHITECTURE.md`** for current architecture, conventions, and gotchas (start here before changing conversion/sync/import code).

---

## Tech stack

- **SwiftUI** (macOS 14+) — NavigationSplitView, HSplitView, inspector panel
- **Subsonic REST API** — Navidrome library browsing and FLAC download
- **URLSession** async/await — networking
- **Process** — ffmpeg + afconvert shell invocation
- **osascript** — Apple Music control via AppleScript
- **Security framework** — Keychain password storage
- **UserNotifications** — batch complete + playlist sync notifications

## License

Copyright (c) 2026 Sahil Saleem. Licensed under GPL-3.0: you may reuse, change and sell it, but anything you distribute that includes it must stay GPL-3.0 with source. See [LICENSE](LICENSE).
