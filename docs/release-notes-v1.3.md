## StorageBar+ v1.3 — Coverage

**Does the math add up?** A new **Settings › Coverage** tab reconciles everything the app measured against the APFS truth, and a scanner fix makes exFAT/FAT32 cards report their real free space.

### Highlights

- **Coverage tab (6th tab in Settings)**
  - Summary card: `EXPLAINED 94.4 GB of 135.4 GB on the Data volume` vs orange `UNEXPLAINED 41 GB · 30%` when more than 5% is unaccounted, with a blue/orange split bar and the container line (used / free / purgeable).
  - **Areas on the Data volume**: every measured slice with its size, source (`diskutil` / `du` / `report` / `docker df`) and access level — including places the popover never looked at: `/Library`, `/opt/homebrew`, `/private/var`, `/System/Volumes/Data/System`, `/Users/Shared` and `~/Library` folders outside Caches / Application Support / Containers.
  - **Sentinel**: a folder that cannot be listed (TCC) shows **Grant Access ↗** and is reported as `-1` — never `0 B`. An all-locked parent such as `~/Library/Group Containers` reports `-1` too.
  - **Explain unexplained**: one click runs a fresh read-only walk of the candidate roots and lists where the rest is hiding.
  - **No double counting**: Docker images / volumes / build cache (`docker system df`) are a breakdown of a `-1` *Container disk* row; swap is a child of the APFS `VM` volume — neither is added to the sum.
- **`DiskTruth`** from `diskutil apfs list -plist`: container used/free, per-volume bytes (Data, System, Preboot, Recovery, Update, VM), local snapshots, and `purgeable = freeImportant − freeAvail`.
- **Reconciliation rule**: `unexplained = max(0, Data volume − Σ areas)`; if the sum exceeds the Data volume the excess is reported as an APFS clone/hardlink note instead of being hidden.
- **CLI**: `--coverage`, `--explain`, `--snapshot-coverage out.png [dark]`.

### Fixed

- **SD cards / exFAT / FAT32 volumes showed `Zero KB` free and 100% used.** `volumeAvailableCapacityForImportantUsage` returns 0 on those filesystems (reproduced with 64 MB ExFAT and FAT32 disk images), now falls back to `volumeAvailableCapacity`. Removable volumes with no `volumeIsInternal` value count as external.
- Unreadable volumes (`total <= 0`) show `—` / “capacity unavailable” instead of `Zero KB` or `100%`.
- `projects` landed in the wrong bucket because the disk returns `~/projects` while the configured root is `~/Projects` — comparisons are case-insensitive now.

### Install

1. Download **`StorageBarPlus-v1.3-arm64.dmg`** (recommended) or **`.zip`** below.
2. Drag **StorageBar+** into `~/Applications` and launch it.
3. First launch is ad-hoc signed: right-click → **Open**, or `xattr -dr com.apple.quarantine ~/Applications/StorageBar+.app`.
4. Optional: grant **Full Disk Access** so Trash, `~/Library/Group Containers` and Docker's disk file can be measured (they show *Grant Access ↗* until then).

### Assets

* `StorageBarPlus-v1.3-arm64.dmg`
* `StorageBarPlus-v1.3-arm64.zip`
* `SHA256SUMS.txt` — verify with `shasum -a 256 -c SHA256SUMS.txt`
