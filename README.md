<div align="center">

<img src="docs/icon.png" width="128" alt="StorageBar+ app icon">

# StorageBar+

**See what's eating your Mac's disk — right from the menu bar.**
A multi-drive fork of StorageBar for developers: internal + external volumes, git worktrees, `node_modules`, caches, dev tools and AI CLIs, media, apps and macOS "System Data" — with safe one-click cleanup and a Reclaim window for Docker, package caches and temp files.

macOS 15+ · Apple Silicon · SwiftUI · MIT · Free

<img src="docs/banner.png" alt="StorageBar+ banner: menu bar disk analyzer with multi-drive popover" width="100%">

</div>

> **Repo:** [gkzlabs/storagebar-plus](https://github.com/gkzlabs/storagebar-plus) · releases carry the `.dmg` / `.zip` + `SHA256SUMS.txt`; `CHANGELOG.md` lists what changed in each version.

> **Privacy:** Runs fully offline. No network calls, analytics, telemetry, or account. The only network activity is the `git fetch` you trigger when cleaning worktrees.

---

## Install

**Requirements:** macOS 15 or newer · Apple Silicon (arm64)

**Homebrew**

```bash
brew install --cask gkzlabs/tap/storagebar-plus
brew upgrade --cask storagebar-plus   # later
```

**Manual** — or grab the DMG:

1. Go to **[Releases](../../releases)** and download the latest
   **`StorageBarPlus-<version>-arm64.dmg`** (recommended) or **`StorageBarPlus-<version>-arm64.zip`**.
2. Open the DMG and drag **StorageBar+** into `~/Applications` (or `/Applications`).
   For the zip: unzip it and move `StorageBar+.app` there.
3. Launch **StorageBar+** — the drive icon appears in the menu bar. Click it to open the popover.

> **First launch:** builds are ad-hoc signed (not notarized). Homebrew quarantines the download, so macOS Gatekeeper asks once: click **Done**, then **System Settings → Privacy & Security → Open Anyway** (or `xattr -dr com.apple.quarantine /Applications/StorageBar+.app`). For the manual DMG: right-click **StorageBar+** → **Open**, or `xattr -dr com.apple.quarantine ~/Applications/StorageBar+.app`.

Optional setup inside the app:

- **Full Disk Access** (to measure Trash): System Settings → Privacy & Security → Full Disk Access → add `StorageBar+.app`.
- **Launch at login**: Settings → General → *Launch StorageBar+ at login* (`SMAppService.mainApp`).

**Upgrading from upstream `StorageBar`:** Quit the upstream app and disable its login item first. StorageBar+ uses its own bundle ID (`info.gkz.storagebarplus`), preferences, and `~/Library/Application Support/StorageBar+/` (migrating legacy history on first launch). Full Disk Access must be granted separately for `StorageBar+.app`.

<details>
<summary>Build from source, package &amp; regenerate media</summary>

Requirements: Apple Command Line Tools (`xcode-select --install`). No Xcode or third-party packages. Targets `arm64-apple-macosx15.0`.

```bash
git clone https://github.com/gkzlabs/storagebar-plus.git ~/projects/storagebar-plus
cd ~/projects/storagebar-plus
./assets/build_icns.sh                                      # rebuild AppIcon.icns from assets/AppIcon.iconset (build.sh does this if missing)
./build.sh                                                  # compiles to ~/Applications/StorageBar+.app and launches it
./install.sh                                                # optional: installs LaunchAgent for autostart
./scripts/package.sh ~/Applications/StorageBar+.app v1.1    # produces dist/ zip + dmg
```

Regenerate README media (after UI changes):

```bash
BIN=~/Applications/StorageBar+.app/Contents/MacOS/StorageBar   # CFBundleExecutable = StorageBar
$BIN --snapshot docs/screenshot-light.png
$BIN --snapshot docs/screenshot-dark.png dark
$BIN --snapshot-settings docs/settings-general.png general   # general | menuBar | cleaning | alerts | coverage | about
$BIN --snapshot-coverage docs/coverage-light.png              # [dark] [technical]
swift tools/make-banner.swift docs/icon.png docs/screenshot-dark.png docs/banner.png
```

Project layout: `main.swift` (menu bar item, popover, Settings window, Store), `scanner.swift` (measuring), `Info.plist`, `assets/` (icon pack: `AppIcon.iconset`, `MenuBarIcon`), `scripts/package.sh`, `tools/` (icon/banner renderers).

</details>

---

## Screenshots

<p align="center">
  <img src="docs/screenshot-light.png" alt="StorageBar+ popover in light mode: ALL DRIVES cards, CLEANABLE, LARGEST ITEMS" width="360">
  &nbsp;&nbsp;
  <img src="docs/screenshot-dark.png" alt="StorageBar+ popover in dark mode" width="360">
</p>

<p align="center">
  <img src="docs/reclaim-light.png" alt="StorageBar+ Reclaim window: Docker, package caches, needs-care group, selected total" width="420">
  &nbsp;&nbsp;
  <img src="docs/reclaim-dark.png" alt="StorageBar+ Reclaim window in dark mode" width="420">
</p>

<p align="center">
  <img src="docs/coverage-light.png" alt="StorageBar+ Settings: Coverage tab — explained vs unexplained on the Data volume" width="420">
  &nbsp;&nbsp;
  <img src="docs/coverage-dark.png" alt="StorageBar+ Settings: Coverage tab in dark mode" width="420">
</p>

<p align="center">
  <img src="docs/settings-menuBar.png" alt="StorageBar+ Settings: Menu Bar tab with live preview and drive aliases" width="420">
  &nbsp;&nbsp;
  <img src="docs/settings-about.png" alt="StorageBar+ Settings: About tab" width="420">
</p>

---

## Usage

- **Popover:** Click the menu bar item. Click a card in **ALL DRIVES (N)** to switch both the panel and the menu bar to that drive; click a row to expand its folders; click a folder to open it in Finder.
- **Clean worktrees:** Toolbar button (**Clean worktrees** / **Free up …**) removes only worktrees that have no uncommitted changes, whose commits are already merged or pushed, and that no app or terminal is using. It asks first and respects **Settings → Cleaning** (move to Trash vs `git worktree remove`, confirmation, merged/pushed-only).
- **Reclaim (v1.2):** The **Reclaim…** button in the footer opens a window that measures what can actually be freed — Docker images/build cache/volumes (only when the Docker daemon is already running), package-manager caches, browser downloads, `$TMPDIR` tool caches, Trash and `node_modules`. Safe items are pre-ticked; anything riskier sits in a separate **Needs care** box you have to tick yourself. Every run asks for confirmation first, records the exact command it ran in `reclaim-log.json`, and verifies the result.
- **Settings:** Gear button opens the 6-tab window — changes apply immediately, no restart.
- **Rescan / Quit:** `⟳` triggers a full scan now; the power button quits.
- **Dev folders:** Settings → Cleaning → **+ Add Folder** (defaults to the legacy `~/Developer`, `~/Projects`, `~/code`… roots that exist on the Mac).

<details>
<summary>CLI diagnostics & snapshots</summary>

| Flag | Purpose |
| --- | --- |
| `--volumes` | List mounted local volumes with used / free |
| `--folders <mount>` | Measure the top-level folders of one volume |
| `--worktrees` | List worktrees with state, dirty count and size |
| `--report` | Print one scan report as text |
| `--bench` | One scan with per-step timings (adds per-path `du` for `home-normal`) |
| `--roots` | Print the resolved developer scan roots |
| `--login-status` | Print `launchAtLogin` pref + `SMAppService` status |
| `--store-test` | Exercise the async Store init / refresh path |
| `--snapshot out.png [dark] [--watch <mount>]` | Render the popover off-screen |
| `--snapshot-settings out.png [tab] [dark]` | Render a Settings tab (`general`, `menuBar`, `cleaning`, `alerts`, `about`) |
| `--snapshot-bar out.png [stacked\|inline\|bars\|single]` | Render the real menu bar button |
| `--reclaim-list [--scan]` | List reclaim items as `id\|tier\|bytes\|state` (`--scan` adds `node_modules`) |
| `--reclaim-dry-run [id ...]` | Measure only; print the command each item would run |
| `--reclaim-run <id> --yes` | Run one reclaim item and append it to the ledger |
| `--snapshot-reclaim out.png [dark]` | Render the Reclaim window off-screen |
| `--coverage` | Reconcile the measured areas against the APFS truth (`diskutil apfs list -plist`) and print the coverage table |
| `--explain` | Fresh top-level walk of the places unexplained space can hide (TCC-aware; shows `needs Full Disk Access`) |
| `--snapshot-coverage out.png [dark]` | Render the Settings › Coverage tab off-screen |
| `--fastwalk <paths…> [--compare]` | Size paths with getattrlistbulk; `--compare` runs `du -skx` too and prints the diff |
| `--check-update` | Check GitHub for a newer release: `current\|latest\|up-to-date[\|brew]` (exit 1 + `error\|…` on failure) |

</details>

---

## What this fork adds

### 1. Multi-drive (internal + external)

- **ALL DRIVES (N)** card grid for local writable volumes: used-space bar, free space, low-space tint, spinner while measuring.
- Selecting an external drive switches the panel and the menu bar to it (`externaldrive` icon, persistent `watchedMount`). Its panel shows top-level folders sized with `du -skx` plus a **Hidden & system files** bucket.
- Ejecting or losing the watched drive (mount/unmount notifications, sleep/wake, or manual refresh) evicts cached folder sizes, discards stale results from in-flight scans (`volumeScanGen`), and falls back to `/`.

### 2. Redesigned popover

- **CLEANABLE:** `node_modules`, `Caches`, `Worktrees`, `Trash` — the whole row expands via chevron; Trash without Full Disk Access shows an orange **Grant Access ↗** pill.
- **LARGEST ITEMS:** top 3 categories + collapsible **System & Dev** group (`macOS`, `Swap`, `Dev tools & AI CLIs`, `System data` / `id: "other"`).
- **Summary:** free-of-total readout, 48 pt used-% donut, inline 7-day sparkline + delta that expands into the full trend chart; shimmer bar while external folders are measured.

### 3. Menu bar modes (`Settings → Menu Bar`)

| Mode | Look |
| --- | --- |
| **Stacked** | 2 lines, up to 4 drives (`HD 73G` / `WD 797G`) |
| **Inline** | `73G · 797G` |
| **Bars** | bottom-aligned mini bars scaled by used ratio |
| **Single** | app/drive icon + watched drive free space |

Per-drive options: visibility, reorder, 3-character ASCII alias (`A–Z`, `0–9`, auto-uppercase, orange border on duplicates, auto fallback when empty), compact units (`73G` vs `73.4 GB`), low-space coloring.

*Stacked mode notes:* drawn into a 22 pt raster `NSImage` (2×) because a two-line `NSAttributedString` title gets its bottom row clipped by `NSStatusBarButton`. The bitmap is rendered eagerly (not via a lazy `NSImage` drawing handler): a lazy handler receives a different flippedness in the real status bar than in off-screen snapshots, which swapped the two lines and pinned **Bars** to the top edge.

### 4. Settings window — 6 tabs

- **General:** Launch at login (`SMAppService.mainApp`), free-space refresh (`1`/`5`/`15` min), full scan (`30 min`/`1 h`/`Manual only`), Full Disk Access status + links, two-click reset to defaults.
- **Menu Bar:** live preview + measured width, layout mode, compact/color toggles, drives & aliases editor (with validation).
- **Cleaning:** merged/pushed-only, confirm before delete, move to Trash vs `git worktree remove`, dev scan folders via `NSOpenPanel` (de-duplicated), hide categories under `100 MB` / `500 MB`.
- **Alerts:** low-space rule (`5–500 GB` or `5–50%`), apply to external drives, `UNUserNotificationCenter` notifications with optional once-per-day cap (`al.lastNotified`), dashed threshold line on the 7-day chart.
- **Coverage (v1.5 UI):** **ACCOUNTED FOR** vs **HIDDEN & SYSTEM** (orange when unexplained > 5%) with a blue/orange split bar, one purgeable line, **Details ⌄** for the APFS container line; a single orange banner (**N areas are hidden by macOS privacy** + **Allow Access**) covers every TCC-blocked row (rows show a `Locked` pill); plain-language rows with SF Symbols (macOS System Files, System Temp & Logs, Homebrew Packages, App Support & Settings, Shared Users, Docker & Container VM); source/path live in hover tooltips (`<path> · measured via <source>`), hover quick actions (**Reclaim**, Reveal in Finder); footer **Inspect <X GB>** + **Technical** switch (full paths + source column).
- **About (v1.5 UI):** `STORAGE & PRIVACY`, `UPDATES` (status line + **Check for Updates** → **Open Release ↗** + **Copy brew upgrade** on Homebrew installs), `DIAGNOSTICS` (**Copy Diagnostics**), `ATTRIBUTION`.
- **Alerts:** low-space threshold + notifications & chart, plus **RECLAIMABLE SPACE** — notify when reclaimable (node_modules + caches + Trash) exceeds 5/10/20/50 GB (default 10 GB), at most once a day; tapping the notification opens Reclaim (no auto-delete).

### 5. Mount / unmount / wake awareness

Debounced `NSWorkspace` observers (mount, unmount, rename, wake) refresh volumes off the main thread, evict stale `volumeItems` entries, bump `volumeScanGen`, and restart timers after wake.

### 6. Branding & icons

- `assets/AppIcon.iconset` → `AppIcon.icns` (rebuild with `./assets/build_icns.sh`).
- `assets/MenuBarIcon/` template image → `Contents/Resources/MenuBarIcon.png` + `@2x`; used in **Single** mode for **every** drive (internal and external show the same glyph; SF `internaldrive` is only a fallback when the resource is missing). Loading the 1x bitmap and letting the button upscale blurs the outline; the app loads the `@2x` rep.
- History lives in `~/Library/Application Support/StorageBar+/history.json` (separate from upstream `StorageBar/`).

### 7. Reclaim (v1.2)

Measure → confirm → run → verify, with a fixed allowlist of commands in `reclaim.swift` (no free-form shell, no `sudo`).

| Group | Items | Tier |
| --- | --- | --- |
| Docker | dangling images · build cache (`docker builder prune -a -f`) · unused images · stopped containers · `runner-*` cache volumes · orphan 64-hex volumes | safe / careful |
| Package caches | npm cache · uv · pip · Homebrew · Go build · Bun · Playwright/Puppeteer/Electron downloads · pnpm store (`pnpm store prune`) | safe (pnpm: careful) |
| System & temp | `$TMPDIR` tool caches (files older than 24 h only) | careful |
| Trash | Empty Trash via `FileManager` — no Finder automation prompt | careful |
| node_modules | one row per project, sizes reused from the last scan | careful |

Safety rules:

- Docker is only probed when a socket already exists (`DOCKER_HOST`, `~/.orbstack/run/docker.sock`, `/var/run/docker.sock`) — a stopped OrbStack/Docker Desktop is never woken up. No daemon → no Docker rows.
- Volumes are deleted only when the name matches `^runner-.*-cache-.*$` or `^[0-9a-f]{64}$`, has no container referencing it (checked again live at click time), and is not on the protected list (`*_pgdata`, `*_redisdata`, `reranker_models`, named volumes).
- “Freed” is measured per item (before − after / tool output), never from `df`; `df` is reported as a separate “Disk free now … (syncing)” line because Docker/OrbStack trim space asynchronously (+30 s and +90 s readings are patched into the ledger).
- Items that cannot be measured show **needs Full Disk Access** (sentinel `-1`), never a fake 0.
- `Reclaim-log.json` in `~/Library/Application Support/StorageBar+/` keeps the last 200 runs (id, bytes, status, exact command, df before/30s/90s).
- Root-only work (Time Machine local snapshots, Preboot, system logs) is deliberately not automated.

### 8. Coverage (v1.3)

The popover answers "what is big"; Coverage answers "does the math add up". It reconciles everything measured against `diskutil apfs list -plist`:

- **Truth:** container used/free, per-volume bytes (Data, System, Preboot, Recovery, Update, VM), local snapshots, and `purgeable = freeImportant − freeAvail`.
- **Areas on the Data volume:** the same slices the popover shows, plus the places it never looked at — `/Library`, `/opt/homebrew`, `/private/var`, `/System/Volumes/Data/System`, `/Users/Shared`, `~/Library` folders outside Caches / Application Support / Containers — each with its source and access level.
- **Unexplained** = `max(0, Data volume − Σ areas)`, highlighted orange above 5%. If the sum exceeds the Data volume the excess is shown as an APFS-clone note instead of being hidden.
- **Sentinel:** a folder that cannot be listed (TCC) is `-1` / *needs Full Disk Access* — never `0 B`. An all-locked parent such as `~/Library/Group Containers` reports `-1` too.
- **No double counting:** Docker's images / volumes / build cache come from `docker system df` as a breakdown of a `-1` *Container disk* row; swap is a child of the APFS `VM` volume. Neither is added to the sum.
- **Explain unexplained** runs a fresh read-only walk of the candidate roots and lists them with sizes (TCC-blocked ones flagged).

## Performance & optimizations

Measured on a Mac mini M4 (24 GB) with `--bench` — profile mode adds per-path `du` overhead for `home-normal`, so real scans are a bit faster than these numbers:

| Metric | Before (`--bench`) | After (`--bench`) |
| --- | --- | --- |
| Full scan (wall) | 138–158 s | 49 s (v1.1) → 11.5 s (v1.4 fastwalk) → **6.7 s** (v1.5 single-pass) |
| `scanFolders` | 101–107 s | 43 s → 6.2 s → **6.4 s** (now includes node_modules) |
| `scanNodeModules` | 20–31 s | 7.3 s → merged into the single pass (no separate traversal) |
| `scanApps` | 10–12 s | 11 s → 1.5 s → 1.1 s |
| `scanWorktrees` | 0.87 s | 0.6–0.8 s → 1.7 s → 1.0 s |

- **fastwalk (v1.4):** `fastwalk.swift` sizes directories with `getattrlistbulk(2)` — 128 KB attribute buffers, 2–10 worker threads on the same volume, `ATTR_CMN_FILEID` dedupe for hardlinks, `ATTR_DIR_MOUNTSTATUS` so mount points (e.g. `~/OrbStack` NFS) are never crossed, `ATTR_FILE_ALLOCSIZE` for on-disk bytes. Numbers match `du -skx` exactly (checked with `--fastwalk --compare` and `STORAGEBAR_DU=1 --report`: identical output), TCC-guarded home folders still go through the timed `du` path so a privacy prompt cannot stall the scan.
- **Single-pass dev scan (v1.5):** one walk of the dev roots measures the dev folders *and* captures every `node_modules` subtree in the same traversal (`Fastwalker.run(roots:buckets:capture:)` — bucket accumulators for the dev paths, name-based capture that stops nesting inside a capture, hardlink dedupe per capture group). `scanNodeModules` no longer runs a second `find` + walk; `--report` output is byte-identical to the `STORAGEBAR_DU=1` du path (checked on all 1082 folders + 34 node_modules), CI asserts it on a fixture (`--single-pass`). Case-insensitive bucket matching and `realpath` of the parent keep `~/Projects` spellings intact.
- **Cached `df` / roots:** `systemVolumes` and `devRootsSnapshot` live on `Report` — no `/bin/df` inside a SwiftUI body.
- **Two `qos: .background` lanes:** lane 1 = `scanFolders`; lane 2 = worktrees → `node_modules` → apps → caches → media (`NSLock` guards bench timings).
- **Deduplicated `du` & APFS lowercase:** `du -skx -I node_modules` for dev folders, `.cache`/`.npm` skipped in the home walk, lowercased skip comparisons (`~/projects` vs `~/Projects`).
- **Leaner `git`:** skip repos with no `.git/worktrees`, parse `HEAD` from `worktree list --porcelain`, one `git for-each-ref` per repo (main ref + main SHA + remote tips), `--no-optional-locks` on every call.
- **Subprocess & syscall hygiene:** `DispatchSourceTimer` releases each `Process` as soon as it ends, `SIGTERM` → 2 s `SIGKILL` fallback, background QoS, `autoreleasepool` in `children()` / `scanMedia()`, one `resourceValues` call per directory entry, cached `ByteCountFormatter` behind `NSLock`.
- **Async Store & queues:** history/volumes load off the main thread, dirty-checked `refreshFree()` without copying `Report` every minute, atomic history writes, `fullScanQueue` vs `volumeScanQueue`, `onFreeChanged`-driven menu bar updates.

---

## Uninstall

1. Quit **StorageBar+** from the menu bar (power button).
2. Turn off **Launch at login** in **Settings → General** (or remove StorageBar+ from System Settings → General → Login Items).
3. Move **StorageBar+.app** from Applications (or `~/Applications`) to the Trash.
4. Optional — remove leftover data:
   - `~/Library/Application Support/StorageBar+/` (free-space history)
   - preferences stored under `info.gkz.storagebarplus`
   - the StorageBar+ entry in System Settings → Privacy & Security → Full Disk Access

<details>
<summary>Terminal cleanup (optional)</summary>

```bash
defaults delete info.gkz.storagebarplus 2>/dev/null
rm -rf "$HOME/Library/Application Support/StorageBar+"
# Only if you built from source and ran ./install.sh:
rm -f "$HOME/Library/LaunchAgents/info.gkz.storagebarplus.plist"
```

If the repository is cloned locally, `./uninstall.sh` does the same for a source install (including a legacy upstream `StorageBar.app` / LaunchAgent if present).

</details>

---

<details>
<summary>Fixes over upstream</summary>

- Included `~/Library/Mobile Documents` so iCloud media appears under **Media**.
- Fixed Trash permission detection (`bytes < 0` = missing Full Disk Access) with a 20 s `du` timeout.
- Sized guarded folders (`Desktop`, `Documents`, `Downloads`, `Music`, `Pictures`, `Movies`) individually with a 20 s timeout so a pending privacy prompt cannot hang a scan.
- Fixed APFS case-insensitive skip mismatches (`~/projects` vs `~/Projects`) that made `du` walk the Projects tree twice.
- Sized `node_modules` once (`scanNodeModules`) and skipped it during the dev-folder walk (`du -I node_modules`).
- Renamed the app delegate to `StorageBarApp` to avoid colliding with SwiftUI's `App` in top-level CLI code.
- Fixed a `--bench` crash caused by a dangling `NSString.utf8String` passed to `String(format:)`.
- `--no-optional-locks` on all `git` calls: `git status` no longer rewrites `.git/index` during scans.

</details>

<details>
<summary>Preferences reference</summary>

| Key | Meaning |
| --- | --- |
| `gen.launch`, `gen.freeMins`, `gen.scanMins` | Login item, free-space interval (min), full scan interval (min; `0` = manual) |
| `mb.mode`, `mb.compact`, `mb.colorLow`, `mb.hideDisc`, `mb.drives` | Menu bar layout, compact units, low-space color, hide disconnected, drive config JSON |
| `cln.merged`, `cln.confirm`, `cln.trash`, `cln.paths`, `cln.minMB` | Cleaning safety rules, move-to-Trash, dev scan folders, minimum category size |
| `al.mode`, `al.gb`, `al.pct`, `al.ext`, `al.notif`, `al.once`, `al.line`, `al.lastNotified` | Low-space rule, external drives, notifications, once-per-day, chart threshold line, last notified date |
| `watchedMount` | Mount path shown in the menu bar |

</details>

<details>
<summary>Known limitations</summary>

- No cancel token for an in-flight full scan (`scanning` guard ignores duplicate triggers); `volumeScanGen` discards stale results rather than killing running `du` processes.
- Ad-hoc signing requires manual Gatekeeper approval on first launch and manual Full Disk Access grants.
- Notification delivery requires granting `UNUserNotificationCenter` permission on first alert.
- Apple Silicon only (the build targets `arm64`).

</details>

---

## Contributing

Issues and pull requests are welcome — new cache locations, other package managers, translations, UI polish. Please test changes with `--bench` and `--snapshot` before opening a PR.

## License

[MIT](LICENSE) — original work © [Abdul Fatir Aziz](https://github.com/abdulfatiraziz); fork changes © GKzLabs.

<sub>Keywords: mac disk space analyzer, macOS storage cleaner, menu bar disk usage, free up space on Mac, System Data too large, delete node_modules mac, git worktree cleanup, Claude Code worktrees, Codex worktrees, developer disk cleanup, multi-drive disk monitor, external drive free space menu bar, SwiftUI menu bar app, open source DaisyDisk alternative, CleanMyMac alternative for developers, StorageBar+.</sub>
