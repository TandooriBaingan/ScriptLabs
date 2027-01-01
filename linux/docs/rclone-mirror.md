# `rclone-mirror.sh`

Small, standalone one-way mirror wrapper around `rclone sync` with strict safety defaults.

## Why this exists

- Refuses to sync if `SRC_DIR` is missing or empty (prevents wiping the remote mirror).
- Optional `REFUSE_IF_MOUNTED` guard (refuses to mirror while a guarded mountpoint is mounted, e.g. an unlocked Cryptomator vault).
- Requires `RCLONE_DELETED_DIR` for timestamped `--backup-dir` (`YYYY-MM-DD_HHMMSS`) plus `--max-delete` cap.
- Enforces `0400`/`0600` ownership & mode on config and `rclone.conf`, disables interactive prompts (`RCLONE_ASK_PASSWORD=false`), and fails fast with `timeout 120 rclone listremotes`.
- Fixed lock path (`/run/user/$UID/scriptlabs-rclone-mirror.lock`, falls back to `$XDG_STATE_HOME/scriptlabs`); exits `75` when already running.

## Setup

```sh
mkdir -p ~/.config/scriptlabs
cp linux/config/rclone-mirror.conf.example ~/.config/scriptlabs/rclone-mirror.conf
cp linux/config/rclone-filter.txt.example ~/.config/scriptlabs/rclone-filter.txt  # optional
chmod 600 ~/.config/scriptlabs/rclone-mirror.conf ~/.config/scriptlabs/rclone-filter.txt
```

Edit `~/.config/scriptlabs/rclone-mirror.conf` and verify your `rclone.conf` is mode `0600` (encrypting it via `rclone config` is recommended).

## Usage

```sh
rclone-mirror.sh -n    # dry run (no remote changes)
rclone-mirror.sh       # run mirror sync
rclone-mirror.sh -h    # help
```

> **Note on verification:** `rclone sync` already checks hashes on transfer for remotes that support it. For periodic manual audits, run `rclone check "$SRC_DIR" "$RCLONE_DEST" --one-way`.

## Scheduling

Run from cron or a `systemd --user` timer. Treat exit `75` as "busy / already running" (`SuccessExitStatus=75` in systemd).
