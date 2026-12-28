# Changelog

All notable changes to StorageBar+ are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [1.5] - 2026-12-28

### Changed
- **Settings UX/UI overhaul (v1.5, all 6 tabs, 480×540 unchanged):** one design system — uppercase grey section headers (`.caption.weight(.semibold)` + secondary), 10pt grouped cards (`CardBox`), standard action rows (`ActionRow`: title/subtitle left, control right).
  - **About:** `STORAGE & PRIVACY` / `UPDATES` / `DIAGNOSTICS` / `ATTRIBUTION` cards; Updates is one action row (status line left, **Check for Updates** → **Open Release ↗** + **Copy brew upgrade** when a Homebrew install); Diagnostics row with **Copy Diagnostics** → `Copied ✓` for 1.5 s.
  - **Coverage:** summary card renamed **ACCOUNTED FOR** / **HIDDEN & SYSTEM**, single purgeable line, `Details ⌄` disclosure for the APFS container line; one orange **FDA banner** (`N areas are hidden by macOS privacy` + **Allow Access**) replaces the per-row Grant buttons (rows show a `Locked` pill); table uses SF Symbols + plain names (macOS System Files, System Temp & Logs, Homebrew Packages, App Support & Settings, Shared Users, Docker & Container VM with `Docker ~X GB · needs FDA for VM disk`); source column + legend replaced by hover tooltips (`<path> · measured via <source>`); hover quick actions (**Reclaim**, Reveal in Finder); footer **Inspect <X GB>** + **Technical** switch.
  - **General:** Full Disk Access subtitle now *Required for Trash, Shared, and Container VM sizes*.
  - **Cleaning:** `Hide categories smaller than` → **None (show all)**; new **RECLAIM** card with **Open Reclaim…** (opens the Reclaim sheet from Settings).
  - **Alerts:** new **RECLAIMABLE SPACE** group (see Added).
  - **Menu Bar:** unchanged reference layout (same header/card tokens now shared by every tab).
  - CLI: `--snapshot-settings out.png coverage` renders the real Coverage tab (sync scan); `--snapshot-coverage out.png [dark] [technical]`.
- **Single-pass fastwalk (v1.5 perf):** `scanFolders` and `scanNodeModules` now share one `getattrlistbulk(2)` traversal of the dev roots — the walker records the dev-folder buckets and *captures* `node_modules` subtrees by name (`Fastwalker.run(roots:buckets:capture:)`), so the separate `find` + second walk is gone. `--bench` **11.53 s → 6.7 s** (full `--report` 11.35 s → ~6.3 s); `scanFolders` 6.4 s incl. node_modules (dev single pass 1.95 s, home-normal 2.7 s), `scanApps` 1.1 s, `scanWorktrees` 1.0 s.
- fastwalk now uses `min(10, cpu)` workers (was 4) — a short background burst instead of a long tail.
- Node_modules totals unchanged: 34 dirs · 6.61 GB; `--report` folders/node_modules identical to `STORAGEBAR_DU=1 --report` (only actively-written dirs like `.hermes` / `OpenBot` drift by a few KB between runs).
- New CLI helper `--single-pass <devRoot…>` (TSV `F`/`N` rows; used by the CI fixture test). `STORAGEBAR_TIMING=1` prints the per-stage `scanFolders` timings.

### Added
- **Reclaimable-space alert** (Settings › Alerts › RECLAIMABLE SPACE): toggle + threshold (5 / 10 / 20 / 50 GB, default 10 GB), at most one notification per day (`al.lastReclaimNotified`), never deletes anything — tapping the notification opens the Reclaim sheet. Threshold lives in `reclaimAlertGB` (`al.reclaimGB`). CLI check: `--reclaim-alert-test <reclaimableGB> <thresholdGB> <none|today|yesterday>`.
- **Homebrew tap** — `brew install --cask gkzlabs/tap/storagebar-plus` ([gkzlabs/homebrew-tap](https://github.com/gkzlabs/homebrew-tap)); livecheck via GitHub latest release, `depends_on arch: :arm64`, `macos: :sequoia`, caveats for the ad-hoc signature + Full Disk Access.
- **Check for Updates** (`updater.swift`): plain `URLSession` call to `api.github.com/repos/gkzlabs/storagebar-plus/releases/latest` (8 s timeout, no Sparkle, no third-party code). About tab shows *vX available* + **Open Release**, and **Copy brew upgrade** when the app runs from `/Applications` and a Homebrew Caskroom receipt exists. CLI: `--check-update` prints `current|latest|up-to-date[|brew]` (exit 1 + `error|…` on failure). `STORAGEBAR_UPDATE_ENDPOINT` overrides the endpoint for offline tests.

## [1.4] - 2026-12-28

### Added
- **`fastwalk.swift`** — directory sizer on `getattrlistbulk(2)` replacing the per-batch `du -skx` subprocesses: 128 KB attribute buffers, 2–4 workers per volume, `ATTR_CMN_FILEID` hardlink dedupe, `ATTR_DIR_MOUNTSTATUS` so other file systems (e.g. the `~/OrbStack` NFS mount) are skipped like `du -x`, `ATTR_FILE_ALLOCSIZE` for on-disk bytes.
- CLI `--fastwalk <paths…> [--compare]` (also prints the `du` time and diff).
- Escape hatch: `STORAGEBAR_DU=1` forces the old `du` walk (A/B checks).

### Changed
- **Full scan 49 s → 11.5 s** on a Mac mini M4 (`--report` wall time 46 s → 11.4 s); `--report` output identical before/after. `scanNodeModules` 7.3 s, `scanFolders` 6.2 s, `scanApps` 1.5 s.
- TCC-guarded home folders (Desktop, Documents, Downloads, Music, Pictures, Movies) still use the timed `du` path so a pending privacy prompt cannot stall a worker.
- CI: builds `fastwalk.swift`, new smoke step asserts `--fastwalk --compare` matches `du -skx` (including a hardlink fixture).

## [1.3] - 2026-12-28

### Added
- `coverage.swift`: `DiskTruth` from `diskutil apfs list -plist` (container, Data / System / Preboot / Recovery / Update / VM volumes, local snapshots) plus `freeImportant − freeAvail` for purgeable space.
- **Reconciliation**: `unexplained = max(0, Data volume − Σ measured areas)`. If the measured sum exceeds the Data volume the excess is reported as an APFS-clone/hardlink note instead of hiding.
- New walks the popover never did: `/Library`, `/opt/homebrew`, `/private/var`, `/System/Volumes/Data/System`, `/Users/Shared`, and `~/Library` folders outside Caches/Application Support/Containers.
- **Sentinel rule**: a folder that cannot be listed (TCC) is reported as `-1` / *needs Full Disk Access*, never as 0 B — including an all-locked parent such as `~/Library/Group Containers`.
- **Sub-breakdowns without double counting**: Docker images/volumes/build cache come from `DockerProbe` (`docker system df`) as children of a `-1` *Container disk* row; swap is a child of the APFS `VM` volume.
- CLI: `--coverage` (areas × bytes × source × access + covered/unexplained), `--explain` (fresh top-level walk of the candidates) and `--snapshot-coverage out.png [dark]`.
- **Settings › Coverage tab (6th tab)** for every user (the CLI above was the P1 foundation): explained-vs-unexplained card with a blue/orange split bar, area list with size + source + access pill, **Grant Access ↗** for TCC-blocked rows, **Explain unexplained** drill.
- Fixed a case-sensitivity bug: `projects` was measured but landed in the wrong bucket because the disk returns `~/projects` while the configured root is `~/Projects`.

### Fixed
- **exFAT / FAT32 volumes (SD cards, disk images) showed `Zero KB` free and 100% used.** `volumeAvailableCapacityForImportantUsage` returns 0 on those filesystems even when the volume is empty; `diskSpace(at:)` and `localVolumes()` now fall back to `volumeAvailableCapacity` (`important > 0 ? important : avail`), and removable volumes whose `volumeIsInternal` is nil count as external.
- UI guards for unreadable volumes (`total <= 0`): the free-space readout, donut and menu bar show `—` / "capacity unavailable" instead of `Zero KB` or `100%`.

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
