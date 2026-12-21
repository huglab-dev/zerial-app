# Zerial

A fast, native macOS serial terminal built with SwiftUI, IOKit, and [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), styled with a clean **Catppuccin Mocha** interface.

![Zerial Demo](docs/demo.png)

## Features

![Zerial features](docs/features.png)

- **Native macOS Terminal** — Powered by SwiftTerm with full ANSI/VT100 color support, smooth scrolling, scroll-to-bottom indicator, and zoom controls.
- **Automatic Port Discovery** — Real-time `/dev/cu.*` monitoring via IOKit with USB product/vendor names and optional filtering of system ports (Bluetooth, debug).
- **Live Serial Parameters** — Change baud rate (standard rates from 300 to 921600 plus custom baud rates), data bits (5–8), parity (None/Even/Odd), stop bits (1–2), and Backspace mode (`DEL 0x7F` or `BS 0x08`) on the fly.
- **Saved Profiles** — Switch between built-in or custom serial profiles with one click.
- **Auto-Reconnect** — Automatically reconnects when a USB-to-serial adapter is unplugged and plugged back in.
- **Session Logging** — Record sessions to disk with optional ANSI escape-code stripping, per-line `[HH:mm:ss]` timestamps, auto-start on connect, and one-click Finder reveal.
- **Safe Paste Preview** — Preview clipboard contents before sending (`⌘V`), with a warning for multi-line pastes so you never accidentally execute unintended commands.
- **Serial Break & Local Echo** — Send a hardware Break signal (`⌘B`) and toggle local echo directly from the toolbar/settings popover.
- **Virtual Test Port (PTY)** — Built-in POSIX PTY simulator (`help`, `colors`, `ping`, `unplug`) for testing the full serial pipeline without physical hardware.
- **Automatic Daily GitHub Updates** — Checks GitHub Releases once per day (with manual **Zerial → Check for Updates…**), verifies that updates are signed with the same certificate, and installs & relaunches in place.

## Installation

### Download Release

1. Download the latest `Zerial-v*-macOS.zip` from the [Releases](https://github.com/huglab-dev/zerial-app/releases) page.
2. Unzip and drag `Zerial.app` into `/Applications`.
3. Releases are signed consistently with the `Zerial Developer` certificate so macOS preserves your trust across updates. On first install, right-click `Zerial.app` → **Open**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Zerial.app
   ```

### Build from Source

**Requirements:** macOS 14.0+ and Xcode 16.0+.

```bash
git clone https://github.com/huglab-dev/zerial-app.git
cd zerial-app
open Zerial.xcodeproj
```

Or build from the command line:

```bash
xcodebuild -project Zerial.xcodeproj -scheme Zerial -configuration Release -skipPackagePluginValidation build
```

> If you modify `project.yml`, regenerate the Xcode project with `xcodegen generate`.

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘⇧C` | Connect / Disconnect |
| `⌘L` | Start / Stop session logging |
| `⌘B` | Send serial Break signal |
| `⌘K` | Clear terminal |
| `⌘+` / `⌘-` / `⌘0` | Zoom in / Zoom out / Actual size |

## Project Structure

- `SerialTerm/SerialTermApp.swift` — App entry point and menu bar commands
- `SerialTerm/ContentView.swift` — Unified toolbar, settings popover, status bar, and sheets
- `SerialTerm/SerialSession.swift` — POSIX serial I/O, termios configuration, and auto-reconnect
- `SerialTerm/PortMonitor.swift` — IOKit serial port enumeration and hot-plug notifications
- `SerialTerm/TerminalViewWrapper.swift` — SwiftTerm bridge, Catppuccin Mocha theme, and paste preview
- `SerialTerm/SessionLogger.swift` — Asynchronous session file logging with ANSI stripping & timestamps
- `SerialTerm/VirtualPortResponder.swift` — Built-in POSIX PTY virtual test console
- `SerialTerm/UpdateChecker.swift` — Daily GitHub Releases update checker with signature-verified in-place install
- `SerialTerm/Models.swift` — Serial settings, profiles, and theme palette
- `scripts/release.sh` — Consistently signed Release build, verification, and GitHub Release script
