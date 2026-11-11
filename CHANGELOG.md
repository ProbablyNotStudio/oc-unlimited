# Changelog

All notable changes to `oc-unlimited`. Versions follow semver and are tagged `vX.Y.Z`; check out any release with `git checkout vX.Y.Z` (fetch tags first with `git fetch --tags`).

## [v1.1.1] - 2026-11-11

### Changed

- README front page restructured for a first-time reader: "At a glance" summary, a table of contents, "Quick start", "How it works", and "Layout" up front; the command list became three scannable tables ("Run it", "Check it", "Tune it"); added "Turn it off / back on" and "Dashboard" sections. Corrected stale claims (wgcf registration is serial with backoff, activation uses WireGuard, dashboard password is set via `webui-password` and `config.json` only stores the hash).

## [v1.1.0] - 2026-11-11

### Added

- `oc-off.cmd` / `oc-on.cmd` (via `tools\oc-egress.ps1`): one-click switch between the oc-unlimited egress and the plain public IP. `off` closes the panel, removes the wgcf tunnel, stops the gateway and disconnects WARP (self-elevates for tunnel removal); `on` relaunches the panel, which starts the gateway and its internal WARP pool. The logon task is left untouched, so normal boot behaviour is unchanged. `-Mode status` and `-DryRun` are available.

## [v1.0.1] - 2026-11-11

Two fixes from the 01:28-01:40 panel log analysis (`docs/analysis-freeusage-dpx-20261111.md`).

### Fixed

- DPX accounts are no longer re-probed up to `maxProbes` (12) times per inventory sweep. `Get-WgcfDpxAccountSet` returns accounts whose latest identity-aware attempt is DPX inside the dead-prefix window, and `Invoke-WgcfParallelCheck` excludes them from candidates. A wgcf profile owns a fixed `/64`, so a key stuck on a blacklisted block can never come back clean; it is kept, not burned, and no longer burns probe time.
- The free-usage ledger is persisted right after the observation loop, before the block-burned branch returns. A self-healed observation was previously only held in memory when that branch returned early, so every ~10 s scan re-added it and re-logged `self-healed ... no resume needed`.

### Tests

- Isolated AST harness (temp world) for the DPX exclusion set.
- Pester: DPX exclusion (latest DPX, cleared by a later 200, plain 429 ignored) and the ledger-save placement. 244 passing.

## [v1.0.0] - 2026-11-11

First tagged release. Establishes the commit-and-tag policy: every change is its own commit, and every release is an annotated semver tag plus this changelog so prior releases stay pullable.

### Added

- Isolated-testing policy: routing/tunnel/rotation changes are validated against a simulated OS surface, never by flipping the live network.
- `CHANGELOG.md` and semver release tagging.

### Changed

- Lite engine refreshed; free-usage resume and force-rotate ported from the main engine.
- OpenCode version badge in the panel.

### Fixed

- wgcf audit fixes across rotation and account classification.
- setup keeps `oc-quota` backups out of the plugin scan root.

### Notes

- The `192.168.8.1` direct-route experiment is not part of this release; it was reverted (WireGuard's Windows kill-switch blocks LAN during a full tunnel). Do not reintroduce it.
