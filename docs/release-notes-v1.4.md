## StorageBar+ v1.4 — Fastwalk

**4x faster scans.** The directory sizer no longer spawns `du` — it walks with `getattrlistbulk(2)`, in parallel, on the same volume.

### Highlights

- **New `fastwalk.swift`**: `getattrlistbulk(2)` with 128 KB attribute buffers, 2–4 worker threads per volume, `ATTR_FILE_ALLOCSIZE` for on-disk bytes.
- **Same numbers as `du -skx`**: hardlinks are counted once per batch (`ATTR_CMN_FILEID` dedupe), mount points are not crossed (`ATTR_DIR_MOUNTSTATUS` — the `~/OrbStack` NFS mount is skipped like `du -x` does), and `--fastwalk --compare` prints the diff.
- **Full scan: 49 s → 11.5 s** on a Mac mini M4 (`--report` wall time 46 s → 11.4 s, output identical before/after). `scanNodeModules` 7.3 s · `scanFolders` 6.2 s · `scanApps` 1.5 s.
- **Safe fallbacks**: TCC-guarded home folders (Desktop, Documents, Downloads, Music, Pictures, Movies) still go through the timed `du` path so a pending privacy prompt cannot stall a worker; `STORAGEBAR_DU=1` forces the old walk for A/B checks.
- **CLI**: `--fastwalk <paths…> [--compare]`.

### Install

1. Download **`StorageBarPlus-v1.4-arm64.dmg`** (recommended) or **`.zip`** below.
2. Drag **StorageBar+** into `~/Applications` and launch it.
3. First launch is ad-hoc signed: right-click → **Open**, or `xattr -dr com.apple.quarantine ~/Applications/StorageBar+.app`.
4. Optional: grant **Full Disk Access** so Trash, `~/Library/Group Containers` and Docker's disk file can be measured.

### Assets

* `StorageBarPlus-v1.4-arm64.dmg`
* `StorageBarPlus-v1.4-arm64.zip`
* `SHA256SUMS.txt` — verify with `shasum -a 256 -c SHA256SUMS.txt`
