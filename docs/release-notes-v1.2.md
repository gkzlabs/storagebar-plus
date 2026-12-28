## StorageBar+ v1.2 — Reclaim

**The app can now free space, not just measure it.** A new Reclaim window turns the biggest safe wins into a single review-and-confirm flow.

### Highlights

- **Reclaim window** (footer button **Reclaim…**): grouped list of reclaimable items with size, why it is safe, and what the next use costs you.
- **Docker** (only when the daemon is already running — never wakes a stopped OrbStack/Docker Desktop): dangling images, build cache, unused images, stopped containers, `runner-*` CI cache volumes and orphan 64-hex volumes.
- **Package caches:** npm (`_cacache`, `_npx`, `_logs`), uv, pip, Homebrew, Go build, Bun, Playwright/Puppeteer/Electron downloads, pnpm store (`pnpm store prune`).
- **System & temp:** `$TMPDIR` tool caches (`node-compile-cache`, `opencode`, `openbot-confined-cache`) — only files older than 24 h.
- **Trash and node_modules:** Empty Trash through `FileManager` (no Finder automation prompt), and one row per `node_modules` folder (sizes reused from the last scan — no extra 30 s wait).
- **Two tiers:** safe items are pre-ticked; anything riskier sits in a **Needs care** box you have to tick yourself, with a warning in the confirmation dialog.
- **Verification, not vibes:** “freed” is measured per item (before − after / tool total); `df` is shown separately as “Disk free now … (syncing…)” because OrbStack trims asynchronously — +30 s and +90 s readings are patched into the ledger.
- **Ledger:** `~/Library/Application Support/StorageBar+/reclaim-log.json` keeps the last 200 runs with the exact command, status, bytes and df readings.
- **No sudo, fixed allowlist.** Root-only work (Time Machine local snapshots, Preboot, system logs) is deliberately left to a manual command.

### CLI

| Flag | Purpose |
| --- | --- |
| `--reclaim-list [--scan]` | `id\|tier\|bytes\|state` per item |
| `--reclaim-dry-run [id ...]` | Measure only, print the command |
| `--reclaim-run <id> --yes` | Run one item and write it to the ledger |
| `--snapshot-reclaim out.png [dark]` | Render the Reclaim window off-screen |

### Install

1. Download **`StorageBarPlus-v1.2-arm64.dmg`** (recommended) or **`.zip`** below.
2. Drag **StorageBar+** into `~/Applications` and launch it.
3. First launch is ad-hoc signed: right-click → **Open**, or `xattr -dr com.apple.quarantine ~/Applications/StorageBar+.app`.
4. Optional: grant **Full Disk Access** so Trash can be measured.

### Assets

* `StorageBarPlus-v1.2-arm64.dmg`
* `StorageBarPlus-v1.2-arm64.zip`
* `SHA256SUMS.txt` — verify with `shasum -a 256 -c SHA256SUMS.txt`
