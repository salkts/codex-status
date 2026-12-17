# Codex Status

Codex Status is a small native macOS menu bar app for keeping an eye on local
Codex activity without switching back to the Codex app.

It watches the local Codex state stored under `~/.codex`, shows whether Codex is
idle or active, and displays elapsed timers for active Codex conversations in
the menu bar.

## What It Does

Codex Status runs as a menu bar utility. It does not create Codex sessions or
talk to the OpenAI API directly. Instead, it reads local Codex app state and
turn logs, then presents a compact status view:

- active Codex conversations with elapsed timers
- recently completed Codex conversations for a short retention window
- running/idle Codex app state
- one-click opening of Codex or a specific Codex thread URL
- an optional timer strip next to the status icon

## Features

- **Native macOS menu bar app** built with Swift, Cocoa, and `NSStatusBar`.
- **Animated status icon** while Codex is actively working.
- **Conversation timers** for active Codex turns.
- **Multiple active chats** with a configurable visible timer limit and `+N`
  overflow indicator.
- **Completed-turn flash** for qualifying completed conversations.
- **Thread opening** through `codex://threads/<id>` links when available.
- **Settings window** for launch behavior, timer visibility, icon style, timer
  count, and shimmer cadence.
- **Local activity stats** for completed turns, active time, average duration,
  and longest turn.
- **Bounded recent stats backfill** that scans recently modified rollout logs
  to correct missed or undercounted completed turns.
- **Secure one-click updates** with a Sparkle appcast, Ed25519 archive
  signatures, a blue update badge, automatic replacement, and relaunch.
- **File watching plus polling** for responsive updates when Codex state files
  change.
- **Optional local diagnostics** written to
  `~/.codex/statusbar/codex-status-debug.json` and
  `/tmp/codex-status-debug.json` when debug logging is enabled.

## Requirements

- macOS 12.0 or later.
- Xcode Command Line Tools, including `swiftc`.
- Codex installed at `/Applications/Codex.app` for open-app behavior.
- Local Codex state under `~/.codex`.
- Apple Silicon or Intel. Release builds are universal binaries.

The app is built directly with `swiftc`; there is no Xcode project or Swift
Package Manager manifest. Release builds are signed and notarized separately
from local development builds.

## Install, Build, and Run

Clone the repository, then build the app bundle:

```bash
./build.sh
```

The build script creates:

```text
build/Codex Status.app
```

Run it with:

```bash
open "build/Codex Status.app"
```

To install it manually, copy `build/Codex Status.app` to `/Applications` after
building.

For local development, build and relaunch the menu bar app with:

```bash
./scripts/run-app.sh
```

To create a local DMG:

```bash
./scripts/package-dmg.sh
```

The package script creates:

```text
dist/Codex-Status.dmg
```

Local builds are ad-hoc signed by default. Sparkle 2.9.4 is downloaded from its
official release and verified against a pinned SHA-256 checksum on the first
build.

## Publishing a Release

Public releases require an Apple Developer Program membership, a Developer ID
Application certificate, and a `notarytool` Keychain profile. They also require
the Sparkle private signing seed stored outside the repository at:

```text
~/Library/Application Support/Codex Status Release/sparkle-ed25519-key
```

Build the universal app, notarize it, create the signed update archive and DMG,
and regenerate `appcast.xml` with:

```bash
DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="notarytool-profile-name" \
./scripts/release.sh 0.2.0 2
```

The script refuses to run with a dirty worktree, mismatched `Info.plist`
versions, or unavailable signing and notarization credentials. It leaves the
verified artifacts in `dist/` for review. To publish the GitHub release and then
commit and push only the generated appcast in the correct order, run the same
command with `PUBLISH=1`:

```bash
PUBLISH=1 \
DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="notarytool-profile-name" \
./scripts/release.sh 0.2.0 2
```

Sparkle uses the appcast on `main` as the authoritative update source. The
release assets are published before that feed advertises them, so clients never
receive a download URL that does not exist yet.

### Unsigned Beta

Until Developer ID enrollment is available, an explicitly labeled prerelease
can be built and published without Apple notarization:

```bash
PUBLISH=1 ./scripts/release-beta.sh 0.2.0 2 1
```

This path is intentionally separate from `release.sh`: it asserts that the app
is only ad-hoc signed, marks the GitHub release as a prerelease, publishes SHA-256
checksums, signs the Sparkle archive with Ed25519, and verifies the downloaded
public asset before succeeding. New users must Control-click the app and choose
**Open**, or approve it under **System Settings > Privacy & Security**, on first
launch. A later notarized release must use a higher `CFBundleVersion` than the
beta so Sparkle can upgrade beta installations.

Verify the complete replacement-and-relaunch path locally with:

```bash
./scripts/test-one-click-update.sh
```

The test uses temporary builds and a temporary Sparkle keypair. Neither test
version starts activity tracking or uses the production release signing key.
GitHub Actions runs the same replacement, signature-rejection, and relaunch
fixture on every change.

## How Status Is Detected

Codex Status reads these local files and locations:

- `~/.codex/process_manager/chat_processes.json` for live command/process
  records.
- `~/.codex/session_index.jsonl` for recent thread titles and session metadata.
- `~/.codex/state_5.sqlite` and `~/.codex/state_5.sqlite-wal` for indexed thread
  records and rollout paths.
- `~/.codex/sessions` for rollout JSONL files when the SQLite thread index is
  unavailable or incomplete.
- macOS process/application metadata to detect whether Codex is running.

It also checks that recorded process IDs are still alive before treating command
records as live.

The app opens the thread index read-only with the system SQLite library. File
events trigger a refresh, with a 2.5-second check for missed events. Unchanged
rollouts reuse their last status. For appended data, the reader resumes at the
previous record boundary and checks that the log still matches the saved
position. Large messages and tool outputs are processed in chunks. The
reader keeps only turn metadata between checks.

Activity stats are stored locally at:

```text
~/Library/Application Support/Codex Status/usage-store.json
```

The app keeps recent turn IDs, timing, work type and completion reason for
60 days plus the cutoff day. Daily counts, summed seconds and longest durations
are kept indefinitely for `All`. The activity file contains no prompts,
responses, file paths or conversation titles. The app writes it atomically
when records change or old details expire. If the file cannot be decoded or
its counts disagree, the app leaves it untouched. Back up this file before
testing a different build. Older releases cannot read the compact format
and may reset the file.

On launch, a background pass checks up to 48 rollout files modified in the
last 24 hours for missed turns within the retained period. It also checks up
to 16 long turns for earlier starts. Both share a 2 GiB read budget. New live
events continue to update the menu bar while this runs.

## Menu and Settings

Click the Codex Status icon to open the app menu:

- **Open Codex** opens the installed Codex app.
- **Settings...** opens the Codex Status settings window.
- **Quit Codex Status** exits the menu bar app.

Click the timer strip to open a conversation when only one active conversation
is shown. When multiple conversations are active, the timer strip opens a list
of active conversations.

Settings are stored in macOS `UserDefaults` for this app:

- **Launch at login**: open Codex Status when you sign in. On macOS 13+, this
  uses `SMAppService`.
- **Show timer strip**: show or hide elapsed timers next to the icon.
- **Max visible timers**: choose how many active timers appear before extra
  conversations collapse into `+N` (1 to 12).
- **Icon style**: choose Outline, Solid, or Codex artwork.
- **Shimmer cadence**: choose how frequently the active icon sweep repeats.

The Activity section includes:

- **Turns completed**: local Codex turns recorded since tracking began.
- **Total active time**: summed active timer duration. Concurrent main/subagent work
  is summed as Codex work time, not de-overlapped wall-clock time.
- **Average duration**: active time divided by recorded turns.
- **Longest turn**: longest recorded completed turn.
- **Date filters**: `24H` (rolling), `7D`, `30D`, `60D` (local calendar days),
  and `All`.
- **Work filters**: `All work`, `Main`, and `Subagents`.

## Development

Run `./scripts/test.sh` for the tracking, storage and file-watching tests.
They use temporary fixtures and require no Codex account or Sparkle download.

Main source files:

- `Sources/main.swift`: AppKit, menu actions, settings and Sparkle.
- `Sources/ActivitySource.swift`: combines local processes and turn state.
- `Sources/ThreadIndex.swift` and `Sources/RolloutDirectory.swift`: SQLite
  lookups and session file discovery.
- `Sources/RolloutReader.swift`, `Sources/JSONLines.swift` and
  `Sources/FileStamp.swift`: incremental log reading and turn boundaries.
- `Sources/UsageLedger.swift` and `Sources/UsageMaintenance.swift`: activity
  storage, filtering and background recovery.
- `Info.plist`: app bundle, Sparkle feed, and update verification metadata.
- `build.sh`: direct `swiftc` build script.
- `Assets/`: local menu bar artwork used by the build.
- `scripts/probe-state.sh`: diagnostic helper for inspecting local Codex state.
- `scripts/run-app.sh`: build and relaunch helper for development.
- `scripts/fetch-sparkle.sh`: pinned and checksummed Sparkle acquisition.
- `scripts/release-preflight.sh`: signing, notarization, key, Git, and GitHub
  release checks.
- `scripts/release.sh`: signed, notarized release and appcast generation.
- `scripts/release-beta.sh`: deliberately unsigned prerelease packaging and
  publication with Sparkle and checksum verification.
- `scripts/test-one-click-update.sh`: local `0.1.0 -> 0.2.0` update test.
- `scripts/test-public-update.sh`: installed-app verification against the live
  GitHub appcast and release archive. Use a clean macOS account because
  the downloaded release will use that account's real app settings and data.
- `scripts/verify-release.sh`: plist, code-signing, and DMG verification helper.

Disable ad-hoc signing during development with:

```bash
CODESIGN=0 ./build.sh
```

Sparkle is embedded by default. To use an already downloaded framework, pass:

```bash
SPARKLE_FRAMEWORK="/path/to/Sparkle.framework" ./build.sh
```

Set `WITH_SPARKLE=0` only for a development build that intentionally excludes
the updater. The update badge is driven by Sparkle's appcast probe, so it only
appears when the feed contains a valid update that the installed app can use.

## Troubleshooting

If the icon only shows idle or "No active chats":

1. Confirm Codex is installed and running:

   ```bash
   open /Applications/Codex.app
   ```

2. Check whether Codex local state exists:

   ```bash
   ls ~/.codex/session_index.jsonl ~/.codex/process_manager/chat_processes.json
   ```

3. Run the included diagnostic script:

   ```bash
   ./scripts/probe-state.sh
   ```

4. Enable debug logging and inspect the latest Codex Status debug snapshot:

   ```bash
   defaults write com.sal.codex-status debugLogging -bool true
   ./scripts/run-app.sh
   ```

   ```bash
   cat ~/.codex/statusbar/codex-status-debug.json
   cat /tmp/codex-status-debug.json
   ```

If build fails with `swiftc: command not found`, install the Xcode Command Line
Tools:

```bash
xcode-select --install
```

If launch-at-login does not stick, check macOS System Settings > General >
Login Items and confirm Codex Status is allowed.

## Limitations

- macOS only.
- Local-state only; it does not query OpenAI services or remote Codex servers.
- Status accuracy depends on Codex's current local file formats under
  `~/.codex`.
- Activity tracking starts at first launch. Recovery is bounded and does not
  import arbitrary earlier chat history.
- Local builds target the current Mac. Use `UNIVERSAL=1 ./build.sh` for
  Apple Silicon and Intel.
- Public releases should be Developer ID signed and notarized. Local builds are
  ad-hoc signed unless `CODESIGN=0` is set.
- Completed conversations are shown only briefly and only when the recorded turn
  duration meets the app's completion threshold.
- Subagent completions are not shown in the completed-conversation flash.
- Launch-at-login support is best on macOS 13+.

## Trademark Notice

Codex Status is an independent project and is not affiliated with, endorsed by,
or sponsored by OpenAI. Codex, OpenAI, and related marks are trademarks or
registered trademarks of OpenAI. See `NOTICE`.

## Release Notes

### 0.1.0

- Initial public README for the native macOS menu bar utility.
- Tracks local Codex running, active, completed, and idle states.
- Shows active conversation timers and multi-chat overflow.
- Adds settings for launch at login, timer strip visibility, visible timer
  count, icon style, and shimmer cadence.
- Includes optional local debug snapshots and a state probing script for
  troubleshooting.
