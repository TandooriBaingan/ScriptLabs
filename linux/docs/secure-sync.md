# `secure-sync.sh`

Interactive Linux encrypt-and-mirror utility that creates an encrypted copy of a source folder without modifying or deleting source files.

![secure-sync.sh TUI Preview](assets/secure-sync-tui.png)

## Requirements

- **Bash 4.0+** (`EPOCHREALTIME` total duration requires Bash 5+)
- **`qpdf`** (auto-detects named `--user-password` vs legacy positional `--encrypt` syntax)
- **Upstream `7-Zip` (`7zz` or `7z`)** — legacy `p7zip` is detected and rejected because it lacks piped `-p` support

## What it does

- Mirrors `<SourceDir>` into a sibling `<SourceDir>-Encrypted` directory without modifying or deleting `<SourceDir>`.
- Prompts silently for an open password (blank = **Restrictions-Only** → `-Restricted.pdf`) and owner/restriction password (**Full Encryption** → `-Encrypted.pdf`).
- Discovers folders containing at least one processable file and prompts for a mode per folder:
  - `[1]` **Individual `.7z`** per non-PDF encryptable file (`-t7z -mx0 -mhe=on -spd`, AES-256 + header encryption)
  - `[2]` **Combined `.7z`** (`_<FolderName>-Combined.7z`, checks both newest member mtime and parent directory mtime to catch backdated additions and deletions)
  - `[3]` **`qpdf` only** (processes PDFs and copy-as-is files; skips non-PDF encryptables)
  - `[4]` **Skip folder**
  - `[A]` **Apply to ALL** remaining folders
- **PDFs** are processed via `qpdf` (AES-256, `--print=none --modify=none --extract=n --annotate=n`).
- **Copy-as-is extensions:** `.zip`, `.7z`, `.rar`, `.iso`, `.docx`, `.xlsx`.
- **Excluded script extensions:** `.bat`, `.cmd`, `.ps1`, `.sh`.
- **Orphan reporting (non-destructive):** never deletes mirror or source files; writes `sync_orphans.log` (and `sync_errors.log` on failures) inside `<SourceDir>-Encrypted` and clears stale logs on clean runs.

## TUI Highlights

- **Gradient banner & rounded cards:** 6-stop `cyan → blue → violet` header (24-bit truecolor when `COLORTERM` supports it, 256-color fallback otherwise, compact 1-line header when terminal width `< 64`), rounded 58-col folder cards with colored category dots (`● PDF`, `● Copy`, `● Encrypt`, `● Scripts`), and a colored 2-column mode menu.
- **Pills & dimmed extensions:** ANSI background-tint badges (`RESTRICTIONS`, `FULL ENC`, `DRY-RUN`, `QPDF`, `COPY`, `7Z`, `7Z-C`, `SYNC`, `MODE`, `IGNR`, `SKIP`, `FAIL`, `ORPH`) with bright filenames and dimmed `.ext`.
- **Auto-threshold `↷` skipped output:** `SYNC` (gray, up to date), `MODE` (purple, skipped by Mode 3), and `IGNR` (amber, excluded scripts) print per-file when `≤ 10` per folder and collapse to grouped counts (including `PDF · CP · 7Z` breakdown for `SYNC`) when `> 10`.
- **Live outcome progress bar & summary card:** dynamic per-folder stacked bar (`New` green, `Skipped` gray, `Errors` red, remaining `░`; disabled on non-TTY, `NO_COLOR=1`, and `--dry-run`) and a final `SYNC COMPLETE` card with a full-width 54-char stacked bar (minimum 1 cell per non-zero outcome), centered dot legend, total duration, red border on errors, and top-5 inline orphan preview.

## Password handling & safety

- Passwords are read silently and never echoed or written to temp files or logs.
- `qpdf` receives arguments over `stdin` (`qpdf @-`), keeping passwords out of `ps` (`argv`).
- `7z` / `7zz` receives passwords over `stdin` (`-p`), keeping passwords out of `ps` (`argv`).
- Outputs are written to `*.tmp` staging files and atomically moved into place; `EXIT`/`INT`/`TERM` traps clean up leftover `.tmp` files and list files.

## CLI Options

| Option | Description |
|---|---|
| `-n`, `--dry-run` | Preview every action without creating or modifying files |
| `-m`, `--mode MODE` | Non-interactive mode for all folders (`1`, `2`, `3`, or `4`) |
| `-h`, `--help` | Show help text and exit |
| `--` | Stop option parsing (use before dash-prefixed folder names) |
| `[SOURCE_DIR]` | Directory to mirror (default: current working directory) |

Environment: set `NO_COLOR=1` to disable ANSI colors and live progress output.

## Usage

```sh
# Recommended (via symlink on PATH)
ln -s /path/to/ScriptLabs/linux/bin/secure-sync.sh ~/.local/bin/secure-sync.sh
cd /path/to/folder && secure-sync.sh --dry-run
cd /path/to/folder && secure-sync.sh

# Explicit folder & non-interactive mode
./linux/bin/secure-sync.sh --dry-run /path/to/folder
./linux/bin/secure-sync.sh --mode 1 /path/to/folder
./linux/bin/secure-sync.sh --mode 2 /path/to/folder

# Dash-prefixed folder name
./linux/bin/secure-sync.sh -m 1 -- -my-vault

# Plain output (no colors / progress bar)
NO_COLOR=1 ./linux/bin/secure-sync.sh -m 1 /path/to/folder
```

## Verifying Encrypted Outputs

```sh
# Check PDF encryption & open password
qpdf --is-encrypted report-Restricted.pdf
qpdf --check report-Restricted.pdf
qpdf --password='OpenPass#2026' --check report-Encrypted.pdf

# Test 7-Zip archive integrity & literal wildcard listing (-spd)
7z t -p'OwnerPass#2026' 'my notes [draft].txt.7z'
7z l -spd -p'OwnerPass#2026' 'Glob (a*b?).txt.7z'
```

## Standalone Usage

`secure-sync.sh` includes built-in helper fallbacks so it can run standalone if copied without `linux/lib/common.sh`.
