## StorageBar+ v1.5 — Settings, refined + faster scans

**A calmer Settings window on every tab, one-tap update checks, a reclaimable-space alert, and a full scan that now finishes in ~6.7 s.**

### Highlights

- **Settings UX/UI overhaul (all 6 tabs, still 480×540):** one design system — uppercase grey section headers, 10 pt grouped cards, standard action rows (title/subtitle left, control right).
  - **About:** `STORAGE & PRIVACY` · `UPDATES` · `DIAGNOSTICS` · `ATTRIBUTION`; **Check for Updates** shows the status inline, **Open Release ↗** and **Copy brew upgrade** (Homebrew installs), **Copy Diagnostics** → `Copied ✓`.
  - **Coverage:** **ACCOUNTED FOR** / **HIDDEN & SYSTEM**, one purgeable line, `Details ⌄` for the APFS container line; a single orange banner (**N areas are hidden by macOS privacy** + **Allow Access**) replaces the per-row buttons (rows show a `Locked` pill); plain-language rows with SF Symbols (macOS System Files, System Temp & Logs, Homebrew Packages, App Support & Settings, Shared Users, Docker & Container VM); source/path in hover tooltips; hover quick actions (**Reclaim**, Reveal in Finder); footer **Inspect <X GB>** + **Technical** switch (full paths + source column).
  - **General:** Full Disk Access subtitle now covers Trash, Shared and Container VM sizes.
  - **Cleaning:** `None (show all)` filter option; new **RECLAIM** card with **Open Reclaim…**.
  - **Alerts:** new **RECLAIMABLE SPACE** — notify when reclaimable space exceeds 5 / 10 / 20 / 50 GB (default 10 GB), at most once a day, never deletes anything; tapping the notification opens Reclaim.
- **Check for Updates** (`updater.swift`): plain `URLSession` call to the GitHub Releases API (8 s timeout, no Sparkle / third-party code). CLI `--check-update` → `current|latest|up-to-date[|brew]`.
- **Single-pass fastwalk:** `scanFolders` and `scanNodeModules` now share one `getattrlistbulk(2)` walk of the dev roots — buckets for the dev folders plus named captures for every `node_modules` subtree, hardlink dedupe per group. **`--bench` 11.53 s → 6.7 s** (full `--report` 11.35 s → ~6.3 s); folders/node_modules identical to the `du` path on all 1082 folders + 34 node_modules. Workers scale to `min(10, cpu)`.
- **CLI helpers:** `--check-update`, `--single-pass <devRoot…>`, `--reclaim-alert-test <reclaimableGB> <thresholdGB> <none|today|yesterday>`, `--snapshot-coverage out.png [dark] [technical]`.

### Install

1. Download **`StorageBarPlus-v1.5-arm64.dmg`** (recommended) or **`.zip`** below.
2. Drag **StorageBar+** into `~/Applications` and launch it.
3. First launch is ad-hoc signed: right-click → **Open**, or `xattr -dr com.apple.quarantine ~/Applications/StorageBar+.app`.
4. Optional: grant **Full Disk Access** so Trash, `~/Library/Group Containers` and Docker's disk file can be measured.

Homebrew: `brew install --cask gkzlabs/tap/storagebar-plus` (then `brew upgrade --cask storagebar-plus`).

### Assets

* `StorageBarPlus-v1.5-arm64.dmg`
* `StorageBarPlus-v1.5-arm64.zip`
* `SHA256SUMS.txt` — verify with `shasum -a 256 -c SHA256SUMS.txt`
