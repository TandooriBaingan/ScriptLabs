# `restic-backup.sh`

Small, standalone encrypted snapshot backup wrapper around `restic` (`backup`, `forget --prune`, and optional weekly `check`).

## Why this exists

- Plain `include.txt` and `exclude.txt` lists with `~/` expansion, comments, spaces, and CRLF trimming (no Bash arrays required).
- Strict `0400`/`0600` checks on config, `RESTIC_PASSWORD_FILE` (if used), and `rclone.conf` (for `rclone:` repos).
- Disables `rclone` interactive prompts (`RCLONE_ASK_PASSWORD=false`) and fails fast with `timeout 120 restic --no-lock cat config`.
- Automatically runs `restic unlock` (stale locks only) on non-dry runs.
- **Safe partial failures (exit `3`):** backs up existing paths, skips `forget --prune`, and exits `3` if any listed path is missing or unreadable.
- Uses `--tag "$TAG" --group-by host,tags` so editing `include.txt` does not strand old snapshots.
- Uses `--exclude-caches`, `--exclude-if-present .nobackup`, and `--one-file-system`.
- Weekly `restic check --read-data-subset=2%` (`CHECK_EVERY_DAYS=0` disables it).
- Fixed lock path (`/run/user/$UID/scriptlabs-restic-backup.lock`, falls back to `$XDG_STATE_HOME/scriptlabs`); exits `75` when already running.

## Setup

```sh
mkdir -p ~/.config/scriptlabs
cp linux/config/restic-backup.conf.example ~/.config/scriptlabs/restic-backup.conf
cp linux/config/include.txt.example ~/.config/scriptlabs/include.txt
cp linux/config/exclude.txt.example ~/.config/scriptlabs/exclude.txt
chmod 600 ~/.config/scriptlabs/restic-backup.conf
```

Initialize a new repository once:

```sh
(set -a; . ~/.config/scriptlabs/restic-backup.conf; restic init)
```

> **Note:** `restic version` must be `0.13+` for `backup --dry-run`. On btrfs, `--one-file-system` skips nested subvolumes; list each one in `include.txt`.

## Usage & Restore

```sh
restic-backup.sh -n    # dry run (skips unlock, prune writes, and check)
restic-backup.sh       # run backup + retention + due check
restic-backup.sh -h    # help

# Browse & restore
(set -a; . ~/.config/scriptlabs/restic-backup.conf; restic snapshots)
(set -a; . ~/.config/scriptlabs/restic-backup.conf; restic restore latest --tag nightly --target ~/restore-test)
```

If you already have untagged snapshots in a dedicated repo, tag them once so retention manages them:

```sh
(set -a; . ~/.config/scriptlabs/restic-backup.conf; restic tag --add nightly)
```
