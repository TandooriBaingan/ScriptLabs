# `nightly-backup.sh`

Unattended nightly encrypted cloud backup using a Cryptomator vault + `rclone` + `restic`, designed to run from a `systemd` user timer (`Persistent=true`).

## Setup & Configuration

1. **Local config (untracked):**
   ```sh
   mkdir -p ~/.config/scriptlabs
   cp linux/config/nightly-backup.conf.example ~/.config/scriptlabs/nightly-backup.conf
   chmod 600 ~/.config/scriptlabs/nightly-backup.conf
   ```
   Edit `~/.config/scriptlabs/nightly-backup.conf` to choose `BACKUP_PATHS`, `EXCLUDES`, retention (`KEEP_DAILY`/`KEEP_WEEKLY`/`KEEP_MONTHLY`), vault paths, and optional `NETWORK_WAIT_SECS`. The config file must be owned by your user and not writable by group or others.

2. **Credentials (never stored in git):**
   - `~/.config/rclone/rclone.conf` and `~/.config/restic/password` must live outside every repo, owned by your user, with `chmod 600`. The script refuses to run if either is missing, wrong owner, or overly permissive.

3. **Systemd user timer (example):**
   Create `~/.config/systemd/user/nightly-backup.service` and `nightly-backup.timer` pointing `ExecStart=%h/.local/bin/nightly-backup.sh`, then run:
   ```sh
   systemctl --user daemon-reload
   systemctl --user enable --now nightly-backup.timer
   ```

## Usage

```sh
./linux/bin/nightly-backup.sh --dry-run
./linux/bin/nightly-backup.sh
./linux/bin/nightly-backup.sh status
```

## Recovery Checklist

- Complete one-time `rclone config` sign-in for your remote.
- Initialize your Cryptomator vault and Restic repository.
- Store a copy of your Cryptomator recovery key and Restic password file on an offline recovery drive.
- Run one supervised dry run and real run, then verify with `nightly-backup.sh status`.
