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
| `nightly-backup.sh` | Encrypted cloud backup pipeline (Cryptomator vault + `rclone` + `restic` with `--prune`) with `flock` locking, wake/resume network wait, `--dry-run`, and `status` | [nightly-backup.md](linux/docs/nightly-backup.md) |
| `secure-sync.sh` | Interactive encrypt-and-mirror tool (`qpdf` AES-256 for PDFs + `7z` header-encrypted archives for other files), stdin passwords, mtime currency, orphan reporting | [secure-sync.md](linux/docs/secure-sync.md) |
| `standard-folders.sh` | Safely point XDG user folders (`Pictures`, `Videos`, `Music`) and optional symlinks at custom library paths with SHA-256 verified `--merge` | [standard-folders.md](linux/docs/standard-folders.md) |

### Preview — `secure-sync.sh`

Full-color terminal TUI with a `cyan → blue → violet` gradient banner, ANSI pills, auto-threshold `↷` skip reporting, live outcome-colored progress bar, and stacked summary card. See [linux/docs/secure-sync.md](linux/docs/secure-sync.md) for full usage and verification examples.

![secure-sync.sh TUI Preview](linux/docs/assets/secure-sync-tui.png)

## Quick Start (Linux)

Run any tool directly from `linux/bin/`, or symlink only the commands you want into `~/.local/bin/`:

```sh
ln -s "$PWD/linux/bin/nightly-backup.sh" ~/.local/bin/nightly-backup.sh
ln -s "$PWD/linux/bin/secure-sync.sh" ~/.local/bin/secure-sync.sh
ln -s "$PWD/linux/bin/standard-folders.sh" ~/.local/bin/standard-folders.sh
```

Each script resolves `linux/lib/common.sh` through `readlink -f`, so symlinks on `PATH` work cleanly.

## Tests

```sh
./linux/tests/run-all.sh
```

## License

[MIT](LICENSE)
