# Changelog

## 0.2.2

- Add a true rolling 24-hour filter to Activity statistics.

## 0.2.1

- Show a blue `Updated` confirmation for three seconds after Sparkle replaces
  and relaunches the app.
- Make local and public updater verification deterministic across fast and slow
  update-feed discovery.

## 0.2.0

- Embeds pinned Sparkle 2.9.4 for secure in-app updates.
- Adds Ed25519-signed appcast releases and one-click replacement/relaunch.
- Adds universal Intel and Apple Silicon release builds.
- Adds Developer ID signing, notarization, DMG, and appcast release tooling.
- Adds an automated end-to-end updater test covering download, replacement,
  and relaunch from 0.1.0 to 0.2.0.
- Makes rollout completion events authoritative over stale process-manager
  entries after recent Codex log format changes.
- Uses file size and modification time when caching active rollout state so
  terminal events are not hidden by same-timestamp writes.

## 0.1.0

- Initial public release candidate.
- Adds native macOS menu bar status icon and timer strip for local Codex turns.
- Tracks active turns from local Codex rollout logs and SQLite thread index.
- Shows multiple active timers with overflow handling.
- Adds local Activity stats for turns completed, active time, average duration,
  and longest turn.
- Adds Activity filters for 7D, 30D, 60D, All, and main/subagent work.
- Adds settings for timer strip visibility, max visible timers, icon style,
  shimmer cadence, and launch at login.
- Adds short completed-turn timer state for main chats.
- Adds build, run, package, and verification scripts.
