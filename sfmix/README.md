# SFMIX customizations to vyos-build

The `sfmix` branch is upstream `vyos/vyos-build` plus the short patch stack below.
Goal: keep the stack as small as possible, and move anything we can into VyOS config or upstream.

Show the full delta at any time: `git log -p origin/rolling..sfmix`

## Current patch stack

Last reviewed 2026-12-26 against upstream `rolling` at `3ba8b0ca`. Every patch only adds new files, so none
of them should conflict in a rebase.

| Commit | What it does | Could we drop it? |
|---|---|---|
| add sfmix_gw build flavor | Adds `vim`, `tshark`, `flashrom` | No. Upstream removed `tshark` (T8400) and has `vim` only in development and stream builds. |
| show our banner at login | Overrides vyos-1x's `default_motd.j2` | Yes, if every host sets `system login banner post-login`. |
| enable the hardware watchdog by default | 10 s runtime, 10 min reboot, as a systemd drop-in | Yes, once every host sets `system watchdog` with `reboot-timeout 600`. |
| default the host name to gw.site | Build hook that edits the default config | Yes, if provisioning always sets a host name. |
| add release tooling and customization log | This directory | No |

### Changed in the 2026-12-26 rebase

- **Banner and host name:** the old patches had no effect on images. One wrote a file that nothing reads, the
  other edited container tooling. Both now work, so unconfigured hosts will look different after an upgrade.
- **Watchdog:** same settings, moved out of upstream's `system.conf` into a drop-in.
- **`irqtop`:** dropped. It worked around a `vyos-user-utils` dependency that upstream has since removed.

## Releases

| Version | Commit | Upstream base | Kernel | FRR | Confidence in commit |
|---|---|---|---|---|---|
| 1.4-sfmix | `bc6991e6` + uncommitted changes | `bc6991e6` | 6.1.27 | | Base confirmed; no exact commit exists |
| 1.4-sfmix2 | `46a0d36b` | `369c66ea` | | | Confirmed; may never have shipped |
| 1.5-sfmix-1 | `7a78249d` | `332e9ab0` | 6.6.12 | | Confirmed by version.json |
| 1.5-sfmix-2 | `e490a329` | `67f8d13f` | 6.6.41 | 9.1.1 | Confirmed by version.json |
| 1.5-sfmix-3 | `d1f6acb8` | `b8f99c75` | 6.6.79 | 10.2.1 | Confirmed by version.json |
| 1.5-sfmix-4 | `dac7bbee` | `315c1dfc` | 6.6.108 | 10.2.4 | Confirmed by version.json |
| 1.5-sfmix-5 | `1c79c006` | `3ba8b0ca` | 6.18.70 | 10.7.1 | Confirmed by provenance.txt |

Old branch tips with no confirmed release are kept as `sfmix-archive/<date>` tags.

## Rebasing onto upstream

Upstream's default branch is `rolling`. The old `current` branch stopped on 2025-10-10.

1. Tag the old tip first if it was ever built. Never rebase an untagged tip.
2. `git fetch origin && git rebase --onto origin/rolling <old upstream base> sfmix`
3. `git range-diff <old base>..<old tag> origin/rolling..sfmix` and check that only intended changes show.
4. Review each patch above, update this file, and drop what upstream has absorbed.

## Releasing

1. Commit everything, then `git tag -a <version>`. Never reuse a version name.
2. `sfmix/release.sh <version>` builds, archives to `~/vyos-releases/<version>`, and uploads to
   `backup01.scl04:/srv/images/vyos/<version>`. Use `--dev` for a test build that isn't uploaded.
3. `sfmix/release.sh --rebuild <version>` to prove that the release can be rebuilt.
4. Push the tag. A rebuild needs the commit it points to.

### How builds are frozen

A git tag only pins the recipe. The package mirrors, the builder image, the vyos-1x helper code and a
monthly GeoIP database all change underneath it, and the VyOS mirror keeps no old versions.

`input-proxy.py` runs inside the builder container and records every file the build downloads. The release
stores those files in `inputs.tar`, along with the vyos-1x helpers. The builder image is saved once per
version under `builders/`. A rebuild replays the recording with container networking disabled, so it fails
if any input is missing. Files are stored unmodified, so apt still checks upstream's signatures.

Limits:

- Rebuilt ISOs have the same packages but are not byte-identical: each build gets a new UUID and timestamps.
- Only files the build used are kept. Adding a package to an old release needs a new build.
- backup01's image store is a single copy and is not backed up.

### Images built before this existed

`backup01.scl04:/srv/images/vyos/legacy-debs-2025` has the `.deb`s left over from 2025 builds, including
all 806 packages in 1.5-sfmix-4. No builder image or package indexes survive from then, so rebuilding
from them would take manual work.
