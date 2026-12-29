# `secure-sync.sh`

Interactive Linux encrypt-and-mirror utility that creates an encrypted copy of a source folder without modifying or deleting source files.

## What it does

- Mirrors `<SourceDir>` into a sibling `<SourceDir>-Encrypted` directory without modifying `<SourceDir>`.
- Prompts silently for an open password (blank = restrictions-only) and owner/restriction password.
- Walks each folder containing processable files and prompts for mode:
  - `[1]` Individual `.7z` per file (`-t7z -mx0 -mhe=on`, AES-256 + header encryption)
  - `[2]` Single combined `_<Folder>-Combined.7z` archive
  - `[3]` `qpdf` only (skip non-PDF encryptable files)
  - `[4]` Skip folder
  - `[A]` Lock a mode for all remaining folders
- **PDFs** are processed via `qpdf` (AES-256, `--print=none --modify=none --extract=n --annotate=n`).
- **Copy-as-is extensions:** `.zip`, `.7z`, `.rar`, `.iso`, `.docx`, `.xlsx`.
- **Silently skipped extensions:** `.bat`, `.cmd`, `.ps1`, `.sh`.
- Writes `sync_errors.log` and `sync_orphans.log` inside `<SourceDir>-Encrypted` when errors or orphaned mirror files exist.

## Password handling

- Passwords are read silently and never echoed or written to temp files or logs.
- `qpdf` receives arguments over `stdin` (`qpdf @-`), keeping passwords out of `ps` (`argv`).
- `7z` / `7zz` receives passwords over `stdin` (`-p`), keeping passwords out of `ps` (`argv`).

## Usage

```sh
# Recommended (via symlink on PATH)
ln -s /path/to/ScriptLabs/linux/bin/secure-sync.sh ~/.local/bin/secure-sync.sh
cd /path/to/folder && secure-sync.sh --dry-run
cd /path/to/folder && secure-sync.sh

# Explicit folder & non-interactive mode
./linux/bin/secure-sync.sh --dry-run /path/to/folder
./linux/bin/secure-sync.sh --mode 1 /path/to/folder
```

`secure-sync.sh` also includes built-in helper fallbacks so it can run standalone if copied without `linux/lib/common.sh`.
