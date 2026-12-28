# Shatisfy

**Spotify lyrics as a living constellation.** Word-synced, full-screen, and coloured dynamically from your album art — packaged as a single self-contained macOS launcher.

[**Launch Live Demo →**](https://shastolen.github.io/Shatisfy/) · [**Download `Shatisfy.command`**](https://github.com/Shastolen/Shatisfy/raw/main/Shatisfy.command)

---

## About

Shatisfy turns whatever is playing in Spotify on macOS into a calm, full-screen night sky where each lyric line becomes a constellation connected by glowing comets, diffraction spikes, and sparks. Every control hides away automatically until you move the mouse, and your display stays awake while it runs.

Under the hood, `Shatisfy.command` compiles a tiny native Swift + `WKWebView` app (`~/.shatisfy/Shatisfy.app`) on its first run (~20 seconds) using Apple's Command Line Tools. Every launch after that opens instantly.

### Highlights

- **Living constellation renderer** — layered parallax starfield, fbm nebula clouds, bokeh orbs, shooting stars, and curved bridges between lyric lines
- **Word-synced lyrics** — fetches synced lyrics from LRCLIB and upgrades to word-level timing via `lyricsfile` / NetEase when available
- **Album-art colour palettes** — automatically extracts colours from the current cover art, plus 8 curated presets and a cycling **Prism** mode
- **Auto-hiding glass UI** — frosted floating controls fade out when idle and wake as soon as you move the mouse
- **Multi-monitor & sleep-aware** — blacks out secondary displays and keeps the screen awake via `caffeinate` until you exit
- **Built-in playback & library drawer** — control play/pause, seek, shuffle, repeat, volume, likes, search, playlists, queue, and quick-add to a playlist

---

## Live HTML Demo

Want to try it without installing anything? Open the [**browser demo**](https://shastolen.github.io/Shatisfy/) right in your browser:

- Plays 3 built-in demo tracks with generated album art and live **Auto** palette extraction
- Switch between all visual palettes (**Auto**, **Midnight**, **Rose**, **Gold**, **Aurora**, **Ice**, **Ember**, **Vapor**, **Mono**, **Prism**)
- Tweak star density, glow, text size, shooting stars, title card, and lyric offset
- Open the **Tracks & Custom Lyrics** drawer (`S`) to paste your own lines and preview them as a constellation
- Includes an optional muted-by-default ambient Web Audio pad (click the volume icon or press `M`)

---

## Quick Start (macOS)

1. Download [`Shatisfy.command`](https://github.com/Shastolen/Shatisfy/raw/main/Shatisfy.command).
2. Double-click it to launch (if macOS blocks an unsigned downloaded script, right-click → **Open**, or run once in Terminal):
   ```bash
   chmod +x Shatisfy.command
   xattr -d com.apple.quarantine Shatisfy.command
   ./Shatisfy.command
   ```
3. On first launch, Shatisfy compiles a small native bundle into `~/.shatisfy/Shatisfy.app` (requires Xcode Command Line Tools — macOS will prompt if not installed).
4. Grant Automation permission when asked so Shatisfy can read the current track and control Spotify.

> **Requirements:** macOS 12.0+ and the Spotify desktop app.

---

## Controls & Shortcuts

| Key | Action |
| --- | --- |
| `fn` | Exit Shatisfy (macOS app) |
| `Space` | Play / pause |
| `←` / `→` | Seek −5s / +5s (`Shift` for ±15s) |
| `[` / `]` | Previous / next track |
| `↑` / `↓` | Volume up / down |
| `M` | Mute / unmute (ambient pad in demo) |
| `C` | Cycle colour palette |
| `S` or `/` | Open Search & library drawer (custom lyrics in demo) |
| `F` | Toggle Liked Songs |
| `P` or `R` | Add current track to your `🌹` playlist (macOS app) |
| `,` / `.` | Nudge lyric timing −0.2s / +0.2s |
| `Esc` | Close drawers / settings |

---

## Optional Spotify Web API Setup

Basic playback, track info, album-art palettes, and lyrics work out of the box via AppleScript with no setup.

To unlock **Search**, **Playlists**, **Liked Songs**, **Queue**, and the **🌹** quick-add button in the macOS app:

1. Create a free app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) and tick **Web API**.
2. Add Redirect URI: `http://127.0.0.1:8888/callback`
3. Press `S` in Shatisfy, click **Connect**, and paste your **Client ID**.

Credentials and preferences are stored locally in `~/.shatisfy/spot.json` with `0600` permissions.

---

## License

[MIT](LICENSE) © Shastolen
