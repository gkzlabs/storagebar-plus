# Security Policy

## Scope

StorageBar+ is a local-only macOS menu bar app. It makes **no network calls**, has **no analytics or telemetry**, and stores only local files under `~/Library/Application Support/StorageBar+/`.

## How the app touches your disk

- **Measurement is read-only.** Sizes come from `du -skx`, `df`, `sysctl`, `diskutil`, Spotlight (`mdfind`), `git --no-optional-locks` and — only when the daemon is already running — `docker system df`.
- **Reclaim runs a fixed allowlist of commands** defined in `reclaim.swift`. There is no free-form shell, no user-supplied path interpolation beyond validated names, and **no `sudo`**. Root-only operations (Time Machine local snapshots, Preboot, system logs) are not automated at all.
- **Volume deletion is guarded**: only names matching `^runner-.*-cache-.*$` or `^[0-9a-f]{64}$`, with no container referencing them (re-checked live at click time) and not on the protected list (`*_pgdata`, `*_redisdata`, `reranker_models`, named volumes).
- **Every Reclaim run asks for confirmation** first and logs the exact command to `reclaim-log.json` (last 200 runs).
- **No Finder automation**: Empty Trash uses `FileManager` directly, so the app never asks for Automation permission.

## Builds and signing

Builds are **ad-hoc signed**, not notarized. macOS will ask you to confirm on first launch. If you prefer, build from source with `./build.sh` (Swift compiler from Command Line Tools, no third-party dependencies).

## Reporting a vulnerability

Open a private security advisory on GitHub (`Security → Report a vulnerability`) rather than a public issue. Please include steps to reproduce and the app version from **Settings → About**.
