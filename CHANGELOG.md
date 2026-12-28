# Changelog

All notable changes to StorageBar+ are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Planned (v1.3 — Coverage)
- `DiskTruth` from `diskutil apfs list -plist`: every APFS volume, snapshots and purgeable space measured truthfully.
- Reconciliation: sum of categories + unexplained == used, with an **Explain** drill-down for what is left.
- Coverage tab (measurement source + access level per category), `--coverage`, `--explain`, `--snapshot-coverage`.
- Fix SD card volumes showing Zero KB (`volumeAvailableCapacityForImportantUsage` returns 0 on exFAT/FAT32 → fall back to `volumeAvailableCapacity`).

## [1.2] - 2026-12-28

### Added
- **Reclaim window** with tiered items (safe / needs care), per-item explanation, selection total and a confirmation dialog.
- **Docker reclaim** via `DockerProbe`: socket + ping check first (never wakes a stopped daemon), `docker system df` measurement, dangling images, build cache, unused images, stopped containers, `runner-*` cache volumes, orphan 64-hex volumes. Volumes are re-checked live (`docker ps -a --filter volume=…`) and matched against a protected-name denylist.
- **Package cache reclaim**: npm, uv, pip, Homebrew, Go build, Bun, Playwright/Puppeteer/Electron downloads, pnpm store prune.
- **System & temp reclaim**: `$TMPDIR` tool caches older than 24 h, Empty Trash through `FileManager` (no Finder automation permission), per-project `node_modules`.
- **Ledger** at `~/Library/Application Support/StorageBar+/reclaim-log.json` (runID, exact command, bytes, status, df before / +30 s / +90 s).
- **CLI**: `--reclaim-list`, `--reclaim-dry-run`, `--reclaim-run <id> --yes`, `--snapshot-reclaim`.
- **Popover footer**: `Reclaim…` button (estimate uses only sizes the last scan already has).
- **Repo**: `CHANGELOG.md`, `SECURITY.md`, `CONTRIBUTING.md`, issue templates, PR template, GitHub Actions CI and release workflows.

### Changed
- `run()` accepts an `env` override (used to pin `DOCKER_HOST` without touching the host environment).
- Reclaim items smaller than 1 MB are hidden from the list; unmeasurable items show **needs Full Disk Access** instead of a fake zero.

### Notes
- Nothing in Reclaim runs `sudo`, and there is no free-form shell: every command is a fixed template in `reclaim.swift`.
- “Freed” is measured per item; `df` is reported separately because Docker/OrbStack trim space asynchronously.

## [1.1] - 2026-12-19

### Added
- Multi-drive support with `ALL DRIVES` grid, drive switching, eject/unmount fallback.
- Two-lane background scanner (full scan 138–158 s → 49 s on a Mac mini M4).
- Four menu bar modes (Stacked, Inline, Bars, Single) with per-drive visibility, order and 3-char aliases.
- Five-tab Settings window (General, Menu Bar, Cleaning, Alerts, About).
- Separate app identity (`info.gkz.storagebarplus`), icon pack, history at `~/Library/Application Support/StorageBar+/history.json`.
- Release packaging script (`scripts/package.sh`) producing `.dmg`, `.zip` and `SHA256SUMS.txt`.

## [1.0] upstream

Initial StorageBar by Abdul Fatir Aziz — menu bar disk usage analyzer.
