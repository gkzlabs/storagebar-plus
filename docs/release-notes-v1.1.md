## StorageBar+ v1.1

First standalone release of **StorageBar+**, a multi-drive, performance-tuned fork of [abdulfatiraziz/storagebar](https://github.com/abdulfatiraziz/storagebar) (MIT) for Apple Silicon Macs.

### Highlights
- **Multi-drive support:** Monitor internal and external local writable volumes from the `ALL DRIVES` card grid, switch the active drive (`watchedMount`), and automatically fall back to `/` when a drive is ejected or unmounted.
- **Faster 2-lane scanner:** Full scan wall time reduced from **138–158 s → 49 s** (measured on Mac mini M4 24 GB with `--bench`) via 2-lane background scanning, deduplicated `du -I node_modules`, APFS case-insensitive skips, cached `df`/roots, and leaner `git` checks (`--no-optional-locks`, `for-each-ref`).
- **4 Menu Bar modes:** `Stacked` (2-line raster `NSImage`), `Inline`, `Bars`, and `Single`, with per-drive visibility, ordering, 3-char aliases, and low-space tinting.
- **5-tab Settings window:** `General`, `Menu Bar`, `Cleaning`, `Alerts`, and `About` (with one-click Copy Diagnostics).
- **Separate app identity:** Uses bundle ID `info.gkz.storagebarplus`, custom `StorageBar+` icon pack, and `~/Library/Application Support/StorageBar+/history.json` (migrates legacy history on first launch).

### Install
**Requirements:** macOS 15+ · Apple Silicon (`arm64`) only.

1. Download **`StorageBarPlus-v1.1-arm64.dmg`** (recommended) or **`StorageBarPlus-v1.1-arm64.zip`** below.
2. Drag **StorageBar+** into `~/Applications` (or `/Applications`) and launch it.
3. **First launch (ad-hoc signed):** Right-click **StorageBar+** → **Open**. If Gatekeeper still blocks it, run:

   ```bash
   xattr -dr com.apple.quarantine ~/Applications/StorageBar+.app
   ```

4. *(Optional)* Grant **Full Disk Access** in System Settings → Privacy & Security → Full Disk Access to measure Trash accurately.

### Assets

* `StorageBarPlus-v1.1-arm64.dmg`
* `StorageBarPlus-v1.1-arm64.zip`
* `SHA256SUMS.txt` — verify with `shasum -a 256 -c SHA256SUMS.txt`
