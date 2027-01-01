# ScriptLabs

Small, self-contained CLI utilities and automation scripts for **Linux** and **Windows**—written with safety defaults (`--dry-run`, atomic writes, strict permission checks, zero hardcoded personal paths) and automated tests.

> Bigger multi-file applications with releases live in their own repositories.

## Layout

```text
ScriptLabs/
├── linux/
│   ├── bin/        # User CLI commands (*.sh)
│   ├── lib/        # Shared sourced helpers (common.sh)
│   ├── config/     # Generic *.conf.example templates
│   ├── docs/       # Usage & configuration guides
│   └── tests/      # Automated temp-folder test suites
└── windows/
    ├── scripts/    # Standalone .ps1 / .bat utilities
    └── registry/   # Reversible .reg tweaks
```

## Linux Tools

| Command | Summary | Guide |
|---|---|---|
| `rclone-mirror.sh` | One-way `rclone sync` mirror with empty-source guard, optional `REFUSE_IF_MOUNTED`, timestamped `--backup-dir`, `--max-delete`, `0600` checks, and `flock` | [rclone-mirror.md](linux/docs/rclone-mirror.md) |
| `restic-backup.sh` | Standalone `restic` backup + `forget --prune` + optional weekly `check`, plain `include.txt`/`exclude.txt`, safe exit `3` handling, `0600` checks, and `flock` | [restic-backup.md](linux/docs/restic-backup.md) |
| `secure-sync.sh` | Interactive encrypt-and-mirror tool (`qpdf` AES-256 for PDFs + `7z` header-encrypted archives for other files), stdin passwords, mtime currency, orphan reporting | [secure-sync.md](linux/docs/secure-sync.md) |
| `standard-folders.sh` | Safely point XDG user folders (`Pictures`, `Videos`, `Music`) and optional symlinks at custom library paths with SHA-256 verified `--merge` | [standard-folders.md](linux/docs/standard-folders.md) |

<details>
<summary>Preview — <code>secure-sync.sh</code> TUI</summary>

![secure-sync.sh TUI Preview](linux/docs/assets/secure-sync-tui.png)

</details>

## Quick Start (Linux)

Run any tool directly from `linux/bin/`, or symlink only the commands you want into `~/.local/bin/`:

```sh
ln -s "$PWD/linux/bin/rclone-mirror.sh" ~/.local/bin/rclone-mirror.sh
ln -s "$PWD/linux/bin/restic-backup.sh" ~/.local/bin/restic-backup.sh
ln -s "$PWD/linux/bin/secure-sync.sh" ~/.local/bin/secure-sync.sh
ln -s "$PWD/linux/bin/standard-folders.sh" ~/.local/bin/standard-folders.sh
```

Symlinks on `PATH` work cleanly (`secure-sync.sh` and `standard-folders.sh` resolve `linux/lib/common.sh` via `readlink -f`; `rclone-mirror.sh` and `restic-backup.sh` are self-contained).

## Tests

```sh
./linux/tests/run-all.sh
```

## License

[MIT](LICENSE)
