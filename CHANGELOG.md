# Changelog

All notable changes to `oc-unlimited`. Versions follow semver and are tagged `vX.Y.Z`; check out any release with `git checkout vX.Y.Z` (fetch tags first with `git fetch --tags`).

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
