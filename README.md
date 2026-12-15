<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Portly icon">
</p>

<h1 align="center">Portly</h1>

<p align="center">
  A tiny macOS menu bar app that shows every dev server running on your Mac,<br>
  <b>who started it</b> (IDE, terminal, AI coding agent) and <b>where it listens</b>.
</p>

<p align="center">
  <a href="https://github.com/kgtn/portly/releases/latest">Download</a> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="docs/screenshot.png" width="340" alt="Portly panel: dev servers grouped by the app that started them">
</p>

---

AI coding agents in Cursor, VS Code, Claude Code, Codex and friends love to spin up `npm run dev`, `vite`, `uvicorn` or a Docker container in the background, and then forget about them. A week later your Mac is slow and you have no idea what is listening on `:3000`, `:5173` and `:8000`.

Portly sits in the menu bar with a counter of running servers. Click it to see what they are, who launched them and how much memory they use, and stop the ones you don't need.

## Features

- **Every listening TCP port, grouped by launcher**: Cursor, VS Code, Windsurf, Zed, JetBrains IDEs, iTerm2, Terminal, Warp, Ghostty, Claude, Docker Desktop, OrbStack and any other app.
- **AI agent detection**: shows whether a server was started by Claude Code, Codex, Gemini CLI, Aider, opencode, Amp, Goose, Cursor Agent, Copilot CLI and others.
- **Orphaned processes**: when an agent starts a server in the background and its shell exits, the server is re-parented to `launchd` and the trail is lost. Portly recovers the original author through macOS's *responsible process*, the same one Activity Monitor uses.
- **Network exposure at a glance**:
  - green dot: reachable only from this Mac;
  - orange dot: listening on all interfaces, so reachable from your LAN;
  - blue dot: Docker container.
- **Docker-aware**: published ports are mapped to container names and images, and "Stop" runs `docker stop`.
- **Autostart and tunnels**: processes started by LaunchAgents (including `brew services`) are grouped under "Autostart" with the job label. For `ssh -L` tunnels Portly shows where they lead.
- **Useful details**: project folder, PID, memory including child processes, CPU and uptime.
- **Actions**: open in browser (only offered when the port really speaks HTTP), open via LAN IP, copy the address or full command, reveal the folder in Finder, stop (hold <kbd>⌥</kbd> to force kill), or stop a whole group.
- **Hide what you don't care about**: hidden servers disappear from the menu and the counter, and stay hidden across restarts.
- **Lightweight**: a single Swift file, no dependencies, about 12 MB of memory in the background (around 20 MB after the panel has been opened) and near-zero CPU when idle. The panel only exists while it is open.

- **English and Russian**: the interface follows your system language. To force one, run `defaults write local.portly lang en` (or `ru`) and restart Portly.

## Install

### Download

1. Download `Portly-<version>.zip` from the [latest release](https://github.com/kgtn/portly/releases/latest). It's a universal build for Apple Silicon and Intel.
2. Unzip it and move `Portly.app` to `/Applications` or `~/Applications`.
3. Portly is not notarized by Apple, so macOS will refuse to open it the first time. Remove the quarantine flag once:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Portly.app
   ```

   Alternatively, try to open it, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

### Build from source

All you need is the Xcode Command Line Tools (`xcode-select --install`); full Xcode is not required.

```bash
git clone https://github.com/kgtn/portly.git
cd portly
./build.sh install
```

This builds `Portly.app`, copies it to `~/Applications` and launches it. To start Portly at login, use **Settings → Launch at login** in its menu.

## Command line

The same binary can print the list to your terminal:

```bash
~/Applications/Portly.app/Contents/MacOS/Portly --dump        # what the menu shows
~/Applications/Portly.app/Contents/MacOS/Portly --dump --all  # including system and app ports
```

## How it works

Every 5 seconds Portly runs `lsof -iTCP -sTCP:LISTEN` and `ps` on a background thread. For each listening process it then:

- walks the parent chain to find the app and the AI agent that started it;
- asks macOS for the *responsible process* when the parent is gone;
- checks `launchctl list` to spot LaunchAgent jobs;
- reads the working directory through `proc_pidinfo`;
- sends a single `HEAD /` request to find out whether the port speaks HTTP. Each process and port pair is checked once, and failures are retried after 30 seconds.

Ports that belong to regular GUI apps and system daemons (AirPlay, VPN clients, sync tools) are hidden by default. You can show them from Settings.

Portly only sees processes owned by your user and does not need any special permissions.

## Requirements

macOS 13 Ventura or later.

## Screenshots without a screen

`Portly --render out.png [list|detail|group|settings|hidden|empty]` draws the panel with demo data into a PNG. That's how the screenshot above was made, and it's handy for checking the layout after changes.

## Building a release

```bash
./build.sh release   # universal (arm64 + x86_64) build → dist/Portly-<version>.zip
```

The app icon is drawn in code by `tools/make-icon.swift`. To regenerate it, delete `AppIcon.icns` and rebuild.

## License

[MIT](LICENSE)
