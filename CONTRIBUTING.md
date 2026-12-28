# Contributing

Thanks for helping improve StorageBar+.

## Requirements

- macOS 15+ on Apple Silicon
- Xcode Command Line Tools (`xcode-select --install`) — no Xcode project, no third-party packages

## Build and run

```bash
./build.sh          # compiles to ~/Applications/StorageBar+.app and relaunches it
```

Compile a scratch binary before touching the installed app (catches errors early):

```bash
swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 main.swift scanner.swift reclaim.swift \
  -o /tmp/sb-test -framework AppKit
```

## Before opening a PR

1. **Build clean** — no new compiler warnings.
2. **Performance** — run `/tmp/sb-test --bench` if the change touches scanning; the full scan target is ~49 s on a Mac mini M4.
3. **Design changes** — render snapshots and check both themes:
   ```bash
   BIN=~/Applications/StorageBar+.app/Contents/MacOS/StorageBar
   $BIN --snapshot /tmp/s1.png && $BIN --snapshot /tmp/s2.png dark
   $BIN --snapshot-settings /tmp/set.png cleaning
   $BIN --snapshot-reclaim /tmp/r.png && $BIN --snapshot-reclaim /tmp/rd.png dark
   ```
   Delete any test preferences afterwards: `defaults delete info.gkz.storagebarplus <key>`.
4. **Reclaim changes**
   - New items must be a fixed command template in `reclaim.swift` (no free-form shell, no `sudo`).
   - Unmeasurable sources return `-1` (shows “needs Full Disk Access”), never `0`.
   - `--reclaim-list` and `--reclaim-dry-run` must stay side-effect free.
   - Keep the Docker guard: no socket → no process spawn. Test it with `DOCKER_HOST=/nope ./bin --reclaim-list` (must finish in seconds, exit 0, no `dk.*` rows).
   - Never run `docker volume prune`, `docker system prune` bare, or delete named volumes.
5. **Docs** — update `README.md`, `CHANGELOG.md` and `docs/release-notes-<version>.md` when user-visible behaviour changes.

## Commit style

Conventional Commits: `feat:`, `fix:`, `docs:`, `chore:`. One topic per branch (`feat/reclaim`, `feat/coverage`), PR title in the same style.

## Release

Push a tag `vX.Y` — `.github/workflows/release.yml` builds, runs `scripts/package.sh` and creates the GitHub Release with the notes from `docs/release-notes-vX.Y.md`.
