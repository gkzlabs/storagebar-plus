## What this changes

<!-- One or two sentences. Link the issue if there is one. -->

## Checklist

- [ ] `./build.sh` compiles with no new warnings
- [ ] Snapshots checked in light and dark (`--snapshot`, `--snapshot-settings`, `--snapshot-reclaim` when relevant); any test preferences removed with `defaults delete`
- [ ] If scanning changed: `--bench` numbers before/after (full scan target ~49 s)
- [ ] If Reclaim changed: `--reclaim-list` / `--reclaim-dry-run` are side-effect free; `DOCKER_HOST=/nope` finishes fast with no `dk.*` rows; no `sudo`, no free-form shell, named volumes untouched
- [ ] If Docker was touched in testing: `docker ps` still shows every container it showed before
- [ ] Docs updated (`README.md`, `CHANGELOG.md`, `docs/release-notes-<version>.md`)
