#!/usr/bin/env bash
# Secure Sync (Linux port of SyncAndEncryptUltimate.ps1).
# Creates a sibling <SourceDir>-Encrypted mirror using qpdf (AES-256 +
# restrictions) for PDFs, 7-Zip (AES-256 + header encryption) for other files,
# copy-as-is for already-compressed/office types, and skips script extensions.
# Never deletes source files; orphan detection only reports.
set -euo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    printf '[error] Bash 4.0+ is required (found %s).\n' "$BASH_VERSION" >&2
    exit 1
fi

SCRIPT_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
    SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH")"
fi
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

if [[ -f "$SCRIPT_DIR/../lib/common.sh" ]]; then
    # shellcheck source=../lib/common.sh
    source "$SCRIPT_DIR/../lib/common.sh"
fi

# Ensure defaults and standalone helpers exist even if common.sh is absent or partial
SL_DRY_RUN="${SL_DRY_RUN:-0}"
declare -F sl_info  >/dev/null 2>&1 || sl_info()  { printf '[info] %s\n' "$*"; }
declare -F sl_warn  >/dev/null 2>&1 || sl_warn()  { printf '[warn] %s\n' "$*" >&2; }
declare -F sl_error >/dev/null 2>&1 || sl_error() { printf '[error] %s\n' "$*" >&2; }
declare -F sl_dry   >/dev/null 2>&1 || sl_dry()   { printf '[dry-run] %s\n' "$*"; }

if ! declare -F sl_require_cmd >/dev/null 2>&1; then
    sl_require_cmd() {
        local cmd="$1" hint="${2:-}"
        if ! command -v "$cmd" >/dev/null 2>&1; then
            if [[ -n "$hint" ]]; then
                sl_error "Missing required tool '$cmd'. Install with: $hint"
            else
                sl_error "Missing required tool '$cmd'."
            fi
            return 1
        fi
        return 0
    }
fi

if ! declare -F sl_prompt_secret >/dev/null 2>&1; then
    sl_prompt_secret() {
        local __var_name="$1" __prompt="$2" __val=""
        if [[ ! "$__var_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
            sl_error "Invalid variable name for sl_prompt_secret"
            return 1
        fi
        if [[ -t 0 ]]; then
            printf '%s' "$__prompt" >&2
            IFS= read -r -s __val || true
            printf '\n' >&2
        else
            IFS= read -r __val || true
        fi
        printf -v "$__var_name" '%s' "$__val"
    }
fi

# ── Colors (disabled when NO_COLOR is set or output is non-TTY) ───────────────
C_RESET="" C_CYAN="" C_BLUE="" C_GREEN="" C_YELLOW="" C_RED="" C_MAGENTA="" C_GRAY="" C_WHITE=""
C_PURPLE="" C_PINK="" C_DIM_EXT=""
P_BLUE="" P_PURPLE="" P_GREEN="" P_CYAN="" P_GRAY="" P_AMBER="" P_RED=""
GRAD_COLS=("" "" "" "" "" "")
TUI_INNER=58
TUI_TRUECOLOR=0
if [[ -t 1 && -t 2 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_CYAN=$'\033[1;36m'
    C_BLUE=$'\033[1;34m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_RED=$'\033[1;31m'
    C_MAGENTA=$'\033[1;35m'
    C_GRAY=$'\033[0;90m'
    C_WHITE=$'\033[0;37m'
    if [[ "${COLORTERM:-}" == *truecolor* || "${COLORTERM:-}" == *24bit* ]]; then
        TUI_TRUECOLOR=1
        C_PURPLE=$'\033[1;38;2;167;139;250m'
        C_PINK=$'\033[1;38;2;244;114;182m'
        C_DIM_EXT=$'\033[38;2;110;118;129m'
        P_BLUE=$'\033[1;38;2;96;165;250;48;2;23;37;84m'
        P_PURPLE=$'\033[1;38;2;192;132;252;48;2;46;16;101m'
        P_GREEN=$'\033[1;38;2;74;222;128;48;2;20;83;45m'
        P_CYAN=$'\033[1;38;2;34;211;238;48;2;22;78;99m'
        P_GRAY=$'\033[1;38;2;156;163;175;48;2;33;38;45m'
        P_AMBER=$'\033[1;38;2;251;191;36;48;2;69;26;3m'
        P_RED=$'\033[1;38;2;248;113;113;48;2;69;10;10m'
        GRAD_COLS=(
            $'\033[1;38;2;34;211;238m'
            $'\033[1;38;2;56;189;248m'
            $'\033[1;38;2;96;165;250m'
            $'\033[1;38;2;129;140;248m'
            $'\033[1;38;2;167;139;250m'
            $'\033[1;38;2;192;132;252m'
        )
    else
        C_PURPLE=$'\033[1;38;5;141m'
        C_PINK=$'\033[1;38;5;212m'
        C_DIM_EXT="$C_GRAY"
        P_BLUE="$C_BLUE"
        P_PURPLE="$C_PURPLE"
        P_GREEN="$C_GREEN"
        P_CYAN="$C_CYAN"
        P_GRAY="$C_GRAY"
        P_AMBER="$C_YELLOW"
        P_RED="$C_RED"
        GRAD_COLS=(
            $'\033[1;38;5;51m'
            $'\033[1;38;5;39m'
            $'\033[1;38;5;33m'
            $'\033[1;38;5;63m'
            $'\033[1;38;5;99m'
            $'\033[1;38;5;135m'
        )
    fi
fi

# ── Constants & Global State ──────────────────────────────────────────────────
readonly COPY_EXTS=("zip" "7z" "rar" "iso" "docx" "xlsx")
readonly SKIP_EXTS=("bat" "cmd" "ps1" "sh")
readonly MENU_FILE_PREVIEW_LIMIT=25
readonly SKIP_DETAIL_LIMIT=10

SEVENZ_BIN=""
QPDF_NAMED_ENC=0
SOURCE_DIR=""
MIRROR_DIR=""
LOG_ERR=""
LOG_ORP=""
USER_PASS=""
OWNER_PASS=""
EXT_LOWER=""

ACTIVE_TMP_DST=""
ACTIVE_TMP_LIST=""
PROGRESS_ACTIVE=0
declare -a ORPHANS=()

ui_progress_clear() {
    if (( PROGRESS_ACTIVE )); then
        printf '\r\033[K'
        PROGRESS_ACTIVE=0
    fi
}

cleanup_tmps() {
    ui_progress_clear
    [[ -n "$ACTIVE_TMP_DST" ]]  && rm -f -- "$ACTIVE_TMP_DST"
    [[ -n "$ACTIVE_TMP_LIST" ]] && rm -f -- "$ACTIVE_TMP_LIST"
    ACTIVE_TMP_DST=""
    ACTIVE_TMP_LIST=""
    return 0
}
trap cleanup_tmps EXIT
trap 'cleanup_tmps; exit 130' INT
trap 'cleanup_tmps; exit 143' TERM

# ── TUI Helpers ───────────────────────────────────────────────────────────────
ui_sep() {
    printf '  %s%s%s\n' "$C_GRAY" "────────────────────────────────────────────────────────────" "$C_RESET"
}

ui_box_rule() {
    local left="$1" right="$2" col="${3:-$C_GRAY}" line="" i
    for (( i = 0; i < TUI_INNER; i++ )); do line+="─"; done
    printf '  %s%s%s%s%s\n' "$col" "$left" "$line" "$right" "$C_RESET"
}

# Print a 44-char banner line inside the card with a 6-stop cyan→blue gradient.
ui_banner_line() {
    local text="$1" len=${#1} i=0 step=8 chunk pad
    printf '  %s│%s  ' "${GRAD_COLS[0]:-$C_CYAN}" "$C_RESET"
    local seg=0
    while (( i < len )); do
        chunk="${text:i:step}"
        printf '%s%s%s' "${GRAD_COLS[seg]}" "$chunk" "$C_RESET"
        i=$((i + step))
        (( seg < 5 )) && seg=$((seg + 1))
    done
    pad=$((TUI_INNER - 2 - len))
    (( pad > 0 )) && printf '%*s' "$pad" ""
    printf '%s│%s\n' "${GRAD_COLS[5]:-$C_PURPLE}" "$C_RESET"
}

ui_banner() {
    local cols="${COLUMNS:-}"
    if [[ -z "$cols" ]] && command -v tput >/dev/null 2>&1; then
        cols="$(tput cols 2>/dev/null || printf '80')"
    fi
    cols="${cols:-80}"
    if (( cols < 64 )); then
        printf '\n  %sSECURE SYNC%s  %s|  Encrypt & Mirror%s\n\n' \
            "${GRAD_COLS[0]:-$C_CYAN}" "$C_RESET" "$C_GRAY" "$C_RESET"
        return 0
    fi
    local sub="encrypt & mirror  ·  qpdf AES-256  ·  7z -mhe=on"
    local pad=$((TUI_INNER - 2 - ${#sub}))
    printf '\n'
    ui_box_rule "╭" "╮" "${GRAD_COLS[2]:-$C_CYAN}"
    ui_banner_line "█▀▀ █▀▀ █▀▀ █ █ █▀█ █▀▀     █▀▀ █ █ █▄ █ █▀▀"
    ui_banner_line "▀▀█ █▀▀ █   █ █ █▀▄ █▀▀  ·  ▀▀█  █  █ ▀█ █  "
    ui_banner_line "▀▀▀ ▀▀▀ ▀▀▀ ▀▀▀ ▀ ▀ ▀▀▀     ▀▀▀  ▀  ▀  ▀ ▀▀▀"
    printf '  %s│%s  %s%s%s' "${GRAD_COLS[1]:-$C_CYAN}" "$C_RESET" "$C_GRAY" "$sub" "$C_RESET"
    (( pad > 0 )) && printf '%*s' "$pad" ""
    printf '%s│%s\n' "${GRAD_COLS[5]:-$C_PURPLE}" "$C_RESET"
    ui_box_rule "╰" "╯" "${GRAD_COLS[4]:-$C_PURPLE}"
    printf '\n'
}

# Render a pill badge (truecolor bg-tint, or plain [LABEL] fallback).
ui_pill() {
    local label="$1" style="$2"
    if (( TUI_TRUECOLOR )); then
        printf '%s %s %s' "$style" "$label" "$C_RESET"
    else
        printf '%s[%s]%s' "$style" "$label" "$C_RESET"
    fi
}

# Render basename with bright stem and dimmed .ext (handles dotfiles).
ui_filename() {
    local base="${1##*/}"
    local trimmed="${base#.}"
    if [[ "$trimmed" == ?*.?* ]]; then
        local ext="${trimmed##*.}"
        local stem="${base%."$ext"}"
        printf '%s%s%s.%s%s' "$C_WHITE" "$stem" "$C_DIM_EXT" "$ext" "$C_RESET"
    else
        printf '%s%s%s' "$C_WHITE" "$base" "$C_RESET"
    fi
}

ui_tag() {
    local tag="$1" msg="$2" tag_col="${3:-$C_GRAY}" msg_col="${4:-$C_WHITE}"
    ui_progress_clear
    printf '    %s%s%s %s%s%s\n' "$tag_col" "$tag" "$C_RESET" "$msg_col" "$msg" "$C_RESET"
}

# Render a proportional stacked bar with min 1 cell per non-zero outcome.
ui_stacked_bar() {
    local width="$1" n_new="$2" n_skip="$3" n_err="$4" n_orp="$5" denom="$6"
    local -a counts=("$n_new" "$n_skip" "$n_err" "$n_orp")
    local -a cols=("$C_GREEN" "$C_GRAY" "$C_RED" "$C_YELLOW")
    local -a cells=(0 0 0 0)
    local sum=0 k i max_idx max_val rem

    if (( denom > 0 )); then
        local done=$((n_new + n_skip + n_err + n_orp))
        local target=$((done * width / denom))
        (( target > width )) && target=$width
        for k in 0 1 2 3; do
            if (( counts[k] > 0 )); then
                cells[k]=$((counts[k] * width / denom))
                (( cells[k] < 1 )) && cells[k]=1
                sum=$((sum + cells[k]))
            fi
        done
        # If rounding/min-1 pushed sum over target (or width), trim from largest > 1.
        local limit=$width
        (( target > 0 && target < limit )) && limit=$target
        while (( sum > limit )); do
            max_idx=-1; max_val=1
            for k in 0 1 2 3; do
                if (( cells[k] > max_val )); then
                    max_val=${cells[k]}
                    max_idx=$k
                fi
            done
            (( max_idx < 0 )) && break
            cells[max_idx]=$((cells[max_idx] - 1))
            sum=$((sum - 1))
        done
        # Distribute integer-division remainder onto the largest non-zero segment.
        if (( sum < target )); then
            max_idx=-1; max_val=0
            for k in 0 1 2 3; do
                if (( cells[k] > max_val )); then
                    max_val=${cells[k]}
                    max_idx=$k
                fi
            done
            if (( max_idx >= 0 )); then
                cells[max_idx]=$((cells[max_idx] + target - sum))
                sum=$target
            fi
        fi
    fi

    for k in 0 1 2 3; do
        if (( cells[k] > 0 )); then
            printf '%s' "${cols[k]}"
            for (( i = 0; i < cells[k]; i++ )); do printf '█'; done
        fi
    done
    rem=$((width - sum))
    if (( rem > 0 )); then
        printf '%s' "$C_GRAY"
        for (( i = 0; i < rem; i++ )); do printf '░'; done
    fi
    printf '%s' "$C_RESET"
}

ui_progress() {
    local n_new="$1" n_skip="$2" n_err="$3" total="$4" name="${5:-}"
    [[ -t 1 && -z "${NO_COLOR:-}" && "$SL_DRY_RUN" -eq 0 ]] || return 0
    (( total > 0 )) || return 0
    local done=$((n_new + n_skip + n_err))
    local pct=$((done * 100 / total))
    local bar
    bar="$(ui_stacked_bar 20 "$n_new" "$n_skip" "$n_err" 0 "$total")"
    (( ${#name} > 24 )) && name="…${name: -23}"
    printf '\r\033[K    %s[%s%s]%s %3d%% %s(%d/%d)%s %s%s%s' \
        "$C_GRAY" "$bar" "$C_GRAY" "$C_RESET" "$pct" "$C_GRAY" "$done" "$total" "$C_RESET" "$C_GRAY" "$name" "$C_RESET"
    PROGRESS_ACTIVE=1
}

mode_label() {
    case "$1" in
        1) printf 'Individual .7z' ;;
        2) printf 'Combined .7z' ;;
        3) printf 'QPDF only' ;;
        4) printf 'Skip' ;;
        *) printf 'Unknown (%s)' "$1" ;;
    esac
}

usage() {
    cat <<'EOF'
Usage: secure-sync.sh [OPTIONS] [SOURCE_DIR]

Encrypt and mirror SOURCE_DIR (default: current directory) into a sibling
<SOURCE_DIR>-Encrypted directory.

Options:
  -n, --dry-run        Preview every action without creating or modifying files
  -m, --mode MODE      Non-interactive mode for all folders (1, 2, 3, or 4)
                         1 = Individual .7z per file
                         2 = Single combined .7z per folder
                         3 = QPDF only (skip other non-copy files)
                         4 = Skip folder
  -h, --help           Show this help message
EOF
}

# Pure-Bash lowercase extension extraction (sets global EXT_LOWER; handles dotfiles)
get_ext_lower() {
    local base="${1##*/}"
    local trimmed="${base#.}"
    if [[ "$trimmed" == ?*.?* ]]; then
        local ext="${trimmed##*.}"
        EXT_LOWER="${ext,,}"
    else
        EXT_LOWER=""
    fi
}

in_list() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        [[ "$needle" == "$item" ]] && return 0
    done
    return 1
}

# ── Dependency & Capability Check ─────────────────────────────────────────────
check_tools() {
    local missing=0 qpdf_path qpdf_ver sz_path sz_banner sz_ver

    if sl_require_cmd qpdf "install 'qpdf' via your package manager (apt/pacman)"; then
        qpdf_path="$(command -v qpdf)"
        qpdf_ver="$(qpdf --version 2>/dev/null | head -n 1 || true)"
        local qpdf_enc_help
        qpdf_enc_help="$(qpdf --help=encryption 2>&1 || true)"
        if grep -q -- '--user-password' <<<"$qpdf_enc_help"; then
            QPDF_NAMED_ENC=1
        else
            QPDF_NAMED_ENC=0
        fi
        ui_tag '✓' "qpdf -> $qpdf_path (${qpdf_ver:-unknown})" "$C_GREEN" "$C_GRAY"
    else
        missing=1
    fi

    if command -v 7zz >/dev/null 2>&1; then
        SEVENZ_BIN="7zz"
    elif command -v 7z >/dev/null 2>&1; then
        SEVENZ_BIN="7z"
    else
        sl_error "Missing required tool '7zz' or '7z'. Install upstream 7-Zip via your package manager (apt: 7zip, pacman: 7zip)."
        missing=1
    fi

    if [[ -n "$SEVENZ_BIN" ]]; then
        sz_path="$(command -v "$SEVENZ_BIN")"
        sz_banner="$("$SEVENZ_BIN" i 2>&1 | head -n 5 || true)"
        if grep -qi 'p7zip' <<<"$sz_banner"; then
            sl_error "Legacy 'p7zip' detected at $sz_path (incompatible with piped '-p' passwords)."
            sl_error "Install upstream 7-Zip instead via your package manager (apt: 7zip, pacman: 7zip)."
            missing=1
        else
            sz_ver="$(grep -m1 -E '7-Zip' <<<"$sz_banner" || true)"
            ui_tag '✓' "$SEVENZ_BIN -> $sz_path (${sz_ver:-upstream 7-Zip})" "$C_GREEN" "$C_GRAY"
        fi
    fi

    (( missing == 0 ))
}

# ── Encryption & Copy Wrappers ────────────────────────────────────────────────
# Pass all arguments via stdin (@-) so passwords never appear in ps/argv or disk.
run_qpdf_encrypt() {
    local src="$1"
    local dst="$2"
    local try_pw="${3:-__NONE__}"
    local -a args=()
    local rc=0

    if [[ "$try_pw" != "__NONE__" ]]; then
        args+=("--password=$try_pw")
    fi

    if (( QPDF_NAMED_ENC )); then
        args+=(
            "--encrypt"
            "--user-password=$USER_PASS"
            "--owner-password=$OWNER_PASS"
            "--bits=256"
        )
    else
        args+=(
            "--encrypt"
            "$USER_PASS"
            "$OWNER_PASS"
            "256"
        )
    fi

    args+=(
        "--print=none"
        "--modify=none"
        "--extract=n"
        "--annotate=n"
        "--"
        "$src"
        "$dst"
    )

    printf '%s\n' "${args[@]}" | qpdf @- >/dev/null 2>&1 || rc=$?
    # qpdf exits 0 on clean success, 3 on success with minor input warnings
    [[ "$rc" -eq 0 || "$rc" -eq 3 ]]
}

commit_tmp() {
    local tmp_dst="$1"
    local dst="$2"
    if [[ -f "$tmp_dst" ]] && mv -f -- "$tmp_dst" "$dst"; then
        ACTIVE_TMP_DST=""
        return 0
    fi
    rm -f -- "$tmp_dst"
    ACTIVE_TMP_DST=""
    return 1
}

invoke_qpdf() {
    local src="$1"
    local dst="$2"
    local tmp_dst="${dst}.tmp"
    ACTIVE_TMP_DST="$tmp_dst"
    rm -f -- "$tmp_dst"

    local ok=1
    if run_qpdf_encrypt "$src" "$tmp_dst" "$OWNER_PASS"; then
        ok=0
    elif [[ -n "$USER_PASS" && "$USER_PASS" != "$OWNER_PASS" ]] && run_qpdf_encrypt "$src" "$tmp_dst" "$USER_PASS"; then
        ok=0
    elif run_qpdf_encrypt "$src" "$tmp_dst" "__NONE__"; then
        ok=0
    fi

    if (( ok == 0 )); then
        commit_tmp "$tmp_dst" "$dst"
        return $?
    fi
    rm -f -- "$tmp_dst"
    ACTIVE_TMP_DST=""
    return 1
}

invoke_7z_single() {
    local src="$1"
    local dst="$2"
    local tmp_dst="${dst}.tmp"
    ACTIVE_TMP_DST="$tmp_dst"
    rm -f -- "$tmp_dst"

    if printf '%s\n' "$OWNER_PASS" | "$SEVENZ_BIN" a -t7z -mx0 -mhe=on -spd -p "$tmp_dst" "$src" >/dev/null 2>&1; then
        commit_tmp "$tmp_dst" "$dst"
        return $?
    fi
    rm -f -- "$tmp_dst"
    ACTIVE_TMP_DST=""
    return 1
}

invoke_7z_combined() {
    local dst="$1"
    shift
    local -a files=("$@")
    local tmp_dst="${dst}.tmp"
    local list_file
    list_file="$(mktemp)"
    ACTIVE_TMP_DST="$tmp_dst"
    ACTIVE_TMP_LIST="$list_file"
    rm -f -- "$tmp_dst"

    printf '%s\n' "${files[@]}" > "$list_file"
    if printf '%s\n' "$OWNER_PASS" | "$SEVENZ_BIN" a -t7z -mx0 -mhe=on -spd -scsUTF-8 -p "$tmp_dst" "@$list_file" >/dev/null 2>&1; then
        rm -f -- "$list_file"
        ACTIVE_TMP_LIST=""
        commit_tmp "$tmp_dst" "$dst"
        return $?
    fi
    rm -f -- "$list_file" "$tmp_dst"
    ACTIVE_TMP_LIST=""
    ACTIVE_TMP_DST=""
    return 1
}

safe_copy() {
    local src="$1"
    local dst="$2"
    local tmp_dst="${dst}.tmp"
    ACTIVE_TMP_DST="$tmp_dst"
    rm -f -- "$tmp_dst"

    if cp --preserve=timestamps -- "$src" "$tmp_dst" 2>/dev/null || cp -- "$src" "$tmp_dst" 2>/dev/null; then
        commit_tmp "$tmp_dst" "$dst"
        return $?
    fi
    rm -f -- "$tmp_dst"
    ACTIVE_TMP_DST=""
    return 1
}

is_output_current() {
    local src="$1"
    local dst="$2"
    [[ -f "$dst" && ! "$src" -nt "$dst" ]]
}

# Checks both newest member mtime and parent directory mtime (catches added older files & deletions)
is_combined_current() {
    local src_dir="$1"
    local newest_src="$2"
    local dst="$3"
    [[ -f "$dst" && ! "$newest_src" -nt "$dst" && ! "$src_dir" -nt "$dst" ]]
}

# ── Interactive Input & Folder Menu ───────────────────────────────────────────
read_choice() {
    local prompt="$1"
    local valid_regex="$2"
    local ch="" _junk=""

    if [[ -t 0 ]]; then
        printf '%s%s%s' "$C_YELLOW" "$prompt" "$C_RESET" >&2
        while true; do
            IFS= read -r -s -n 1 ch || { printf '\n' >&2; return 1; }
            # Handle Ctrl-D explicitly because `read -n 1` disables canonical EOF
            if [[ "$ch" == $'\x04' ]]; then
                printf '\n' >&2
                return 1
            fi
            # Drain ANSI escape sequences (arrow keys, Home/End, F-keys) so e.g. Up Arrow never matches 'A'
            if [[ "$ch" == $'\e' ]]; then
                while IFS= read -r -s -n 1 -t 0.05 _junk; do :; done
                continue
            fi
            ch="${ch^^}"
            if [[ "$ch" =~ ^($valid_regex)$ ]]; then
                printf ' %s%s%s\n' "$C_CYAN" "$ch" "$C_RESET" >&2
                printf '%s' "$ch"
                return 0
            fi
        done
    else
        while true; do
            IFS= read -r ch || return 1
            ch="${ch^^}"
            if [[ "$ch" =~ ^($valid_regex)$ ]]; then
                printf '%s' "$ch"
                return 0
            fi
            sl_warn "Invalid choice '$ch'. Expected one of: $valid_regex"
        done
    fi
}

ui_card_row() {
    local plain="$1" rendered="$2" bcol="${3:-$C_GRAY}"
    local pad=$((TUI_INNER - 2 - ${#plain}))
    (( pad < 0 )) && pad=0
    printf '  %s│%s  %s%*s%s│%s\n' "$bcol" "$C_RESET" "$rendered" "$pad" "" "$bcol" "$C_RESET"
}

prompt_folder_mode() {
    local label="$1"
    local idx="$2"
    local total="$3"
    local pdf_count="$4"
    local copy_count="$5"
    local skip_count="$6"
    shift 6
    local -a zfiles=("$@")
    local zip_count=${#zfiles[@]}

    local header_txt="─── Folder ${idx} / ${total} "
    local fill_len=$((TUI_INNER - ${#header_txt}))
    local fill="" i
    for (( i = 0; i < fill_len; i++ )); do fill+="─"; done

    local disp_label="$label"
    (( ${#disp_label} > TUI_INNER - 4 )) && disp_label="…${disp_label: -(TUI_INNER - 5)}"

    {
        printf '\n  %s╭%s%s%s%s╮%s\n' \
            "${GRAD_COLS[0]:-$C_CYAN}" "$header_txt" "$C_GRAY" "$fill" "${GRAD_COLS[5]:-$C_BLUE}" "$C_RESET"
        ui_card_row "$disp_label" "${C_WHITE}${disp_label}${C_RESET}" "${GRAD_COLS[1]:-$C_CYAN}"
        ui_card_row "" "" "${GRAD_COLS[1]:-$C_CYAN}"

        local dot_plain="" dot_rend=""
        if (( pdf_count > 0 )); then
            dot_plain+="● PDF: ${pdf_count}   "
            dot_rend+="${C_BLUE}●${C_RESET} ${C_WHITE}PDF: ${pdf_count}${C_RESET}   "
        fi
        if (( copy_count > 0 )); then
            dot_plain+="● Copy: ${copy_count}   "
            dot_rend+="${C_PURPLE}●${C_RESET} ${C_WHITE}Copy: ${copy_count}${C_RESET}   "
        fi
        if (( zip_count > 0 )); then
            dot_plain+="● Encrypt: ${zip_count}   "
            dot_rend+="${C_GREEN}●${C_RESET} ${C_WHITE}Encrypt: ${zip_count}${C_RESET}   "
        fi
        if (( skip_count > 0 )); then
            dot_plain+="● Scripts: ${skip_count}   "
            dot_rend+="${C_YELLOW}●${C_RESET} ${C_GRAY}Scripts: ${skip_count}${C_RESET}   "
        fi
        dot_plain="${dot_plain%   }"
        dot_rend="${dot_rend%   }"
        [[ -n "$dot_plain" ]] && ui_card_row "$dot_plain" "$dot_rend" "${GRAD_COLS[2]:-$C_CYAN}"

        if (( zip_count > 0 )); then
            ui_card_row "" "" "${GRAD_COLS[2]:-$C_CYAN}"
            local shown=0 zf name max_name=$((TUI_INNER - 6))
            for zf in "${zfiles[@]}"; do
                if (( shown >= MENU_FILE_PREVIEW_LIMIT )); then
                    local more_txt="  … and $((zip_count - shown)) more"
                    ui_card_row "$more_txt" "${C_GRAY}${more_txt}${C_RESET}" "${GRAD_COLS[3]:-$C_BLUE}"
                    break
                fi
                name="${zf##*/}"
                (( ${#name} > max_name )) && name="…${name: -(max_name - 1)}"
                ui_card_row "▸ ${name}" "${GRAD_COLS[2]:-$C_CYAN}▸${C_RESET} $(ui_filename "$name")" "${GRAD_COLS[3]:-$C_BLUE}"
                shown=$((shown + 1))
            done
        fi

        ui_box_rule "╰" "╯" "${GRAD_COLS[4]:-$C_BLUE}"
        printf '\n'
        printf '    %s[1]%s Individual .7z        %s[2]%s Combined .7z\n' \
            "$C_GREEN" "$C_RESET" "$C_CYAN" "$C_RESET"
        printf '    %s[3]%s QPDF only             %s[4]%s Skip folder\n' \
            "$C_BLUE" "$C_RESET" "$C_GRAY" "$C_RESET"
        printf '    %s[A]%s Apply to ALL remaining\n\n' "$C_PINK" "$C_RESET"
    } >&2

    read_choice "  Choice [1/2/3/4/A]: " "1|2|3|4|A"
}

# ── Orphan Detection ──────────────────────────────────────────────────────────
source_pdf_exists() {
    local dir="$1"
    local orig_stem="$2"
    [[ -d "$dir" ]] || return 1
    if [[ -f "$dir/$orig_stem.pdf" || -f "$dir/$orig_stem.PDF" ]]; then
        return 0
    fi
    local target="${orig_stem,,}.pdf"
    local f base
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        if [[ "${base,,}" == "$target" ]]; then
            return 0
        fi
    done < <(find "$dir" -maxdepth 1 -type f -print0 2>/dev/null)
    return 1
}

dir_has_encryptable_files() {
    local dir="$1"
    [[ -d "$dir" ]] || return 1
    local f
    while IFS= read -r -d '' f; do
        get_ext_lower "$f"
        if [[ "$EXT_LOWER" == "pdf" ]] || in_list "$EXT_LOWER" "${SKIP_EXTS[@]}" || in_list "$EXT_LOWER" "${COPY_EXTS[@]}"; then
            continue
        fi
        return 0
    done < <(find "$dir" -maxdepth 1 -type f -print0 2>/dev/null)
    return 1
}

scan_orphans() {
    ORPHANS=()
    [[ -d "$MIRROR_DIR" ]] || return 0

    local mfile mext rel rel_dir mbase stem src_dir is_orphan orig_stem
    while IFS= read -r -d '' mfile; do
        [[ "$mfile" == "$LOG_ERR" || "$mfile" == "$LOG_ORP" ]] && continue
        get_ext_lower "$mfile"
        mext="$EXT_LOWER"
        [[ "$mext" == "log" ]] && continue

        rel="${mfile#"$MIRROR_DIR"/}"
        mbase="${mfile##*/}"
        if [[ "$rel" == */* ]]; then
            rel_dir="${rel%/*}"
            src_dir="$SOURCE_DIR/$rel_dir"
        else
            src_dir="$SOURCE_DIR"
        fi
        stem="${mbase%.*}"

        is_orphan=0
        if [[ "$mext" == "pdf" && "$stem" == *-Restricted ]]; then
            orig_stem="${stem%-Restricted}"
            source_pdf_exists "$src_dir" "$orig_stem" || is_orphan=1
        elif [[ "$mext" == "pdf" && "$stem" == *-Encrypted ]]; then
            orig_stem="${stem%-Encrypted}"
            source_pdf_exists "$src_dir" "$orig_stem" || is_orphan=1
        elif [[ "$mext" == "7z" ]]; then
            if [[ "$stem" == *-Combined ]]; then
                dir_has_encryptable_files "$src_dir" || is_orphan=1
            elif [[ ! -f "$src_dir/$stem" && ! -f "$src_dir/$mbase" ]]; then
                is_orphan=1
            fi
        else
            [[ -f "$src_dir/$mbase" ]] || is_orphan=1
        fi

        if (( is_orphan )); then
            ORPHANS+=("$mfile")
        fi
    done < <(find "$MIRROR_DIR" -type f -print0 | LC_ALL=C sort -z)
}

write_orphan_log() {
    rm -f -- "$LOG_ORP"
    if (( ${#ORPHANS[@]} > 0 )); then
        {
            printf -- '--- Orphan Scan: %s ---\n' "$(date)"
            printf '%s\n' "${ORPHANS[@]}"
        } > "$LOG_ORP"
    fi
}

# ── Main Phases ───────────────────────────────────────────────────────────────
# Sets globals SOURCE_DIR, SL_DRY_RUN, and caller's local preset_mode.
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--dry-run)
                SL_DRY_RUN=1
                shift
                ;;
            -m|--mode)
                [[ $# -lt 2 ]] && { sl_error "--mode requires an argument (1-4)"; exit 2; }
                preset_mode="$2"
                if [[ ! "$preset_mode" =~ ^[1234]$ ]]; then
                    sl_error "Invalid mode '$preset_mode' (must be 1, 2, 3, or 4)"
                    exit 2
                fi
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --)
                shift
                break
                ;;
            -*)
                sl_error "Unknown option: $1"
                usage >&2
                exit 2
                ;;
            *)
                if [[ -n "$SOURCE_DIR" ]]; then
                    sl_error "Unexpected extra argument: $1"
                    exit 2
                fi
                SOURCE_DIR="$1"
                shift
                ;;
        esac
    done

    # Consume positional SOURCE_DIR if provided after '--'
    if [[ $# -gt 0 ]]; then
        if [[ -n "$SOURCE_DIR" || $# -gt 1 ]]; then
            sl_error "Unexpected extra argument: $1"
            exit 2
        fi
        SOURCE_DIR="$1"
    fi

    [[ -z "$SOURCE_DIR" ]] && SOURCE_DIR="$PWD"
    if [[ ! -d "$SOURCE_DIR" ]]; then
        sl_error "Source directory does not exist: $SOURCE_DIR"
        exit 1
    fi
    SOURCE_DIR="$(CDPATH='' cd -- "$SOURCE_DIR" && pwd)"
    if [[ "$SOURCE_DIR" == "/" ]]; then
        sl_error "Refusing to run Secure Sync on '/'"
        exit 1
    fi
}

prompt_passwords() {
    printf '\n'
    ui_sep
    printf '  %sSource  :%s %s\n' "$C_GRAY" "$C_RESET" "$SOURCE_DIR"
    printf '  %sMirror  :%s %s%s%s\n' "$C_GRAY" "$C_RESET" "$C_CYAN" "$MIRROR_DIR" "$C_RESET"
    ui_sep
    printf '\n'

    sl_prompt_secret USER_PASS "  Open password       (blank = restrictions-only): "
    local badges=""
    if [[ -z "$USER_PASS" ]]; then
        sl_prompt_secret OWNER_PASS "  Restriction password (required)               : "
        if [[ -z "$OWNER_PASS" ]]; then
            sl_error "Restriction password cannot be empty."
            exit 1
        fi
        badges="$(ui_pill "RESTRICTIONS" "$P_GREEN")"
    else
        sl_prompt_secret OWNER_PASS "  Owner password       (blank = same as open)   : "
        [[ -z "$OWNER_PASS" ]] && OWNER_PASS="$USER_PASS"
        badges="$(ui_pill "FULL ENC" "$P_GREEN")"
    fi
    if [[ "$SL_DRY_RUN" -eq 1 ]]; then
        badges+="  $(ui_pill "DRY-RUN" "$P_AMBER")"
    fi
    printf '  %sMode    :%s %s\n' "$C_GRAY" "$C_RESET" "$badges"

    if (( QPDF_NAMED_ENC == 0 )) && [[ "$USER_PASS" == -* || "$OWNER_PASS" == -* ]]; then
        sl_warn "Your qpdf version uses positional --encrypt syntax; passwords starting with '-' may fail."
    fi

    ui_sep
    printf '\n'
}

# Single-pass discovery of directories with at least one processable file (NUL-delimited).
discover_active_dirs() {
    declare -A seen_dirs=()
    local f
    while IFS= read -r -d '' f; do
        get_ext_lower "$f"
        if ! in_list "$EXT_LOWER" "${SKIP_EXTS[@]}"; then
            seen_dirs["${f%/*}"]=1
        fi
    done < <(find "$SOURCE_DIR" -type f -print0)

    if (( ${#seen_dirs[@]} > 0 )); then
        printf '%s\0' "${!seen_dirs[@]}" | LC_ALL=C sort -z
    fi
}

prepare_mirror_tree() {
    if [[ "$SL_DRY_RUN" -eq 1 ]]; then
        sl_dry "Would create mirror directory tree under $MIRROR_DIR"
        return 0
    fi
    mkdir -p "$MIRROR_DIR"
    rm -f -- "$LOG_ERR"
    local dir rel
    while IFS= read -r -d '' dir; do
        rel="${dir#"$SOURCE_DIR"}"
        rel="${rel#/}"
        if [[ -n "$rel" ]]; then
            mkdir -p "$MIRROR_DIR/$rel"
        fi
    done < <(find "$SOURCE_DIR" -type d -print0)
}

# Option C auto-threshold skip reporter: per-file <= SKIP_DETAIL_LIMIT, grouped > limit.
ui_emit_skips() {
    local pill_lbl="$1" pill_style="$2" group_msg="$3"
    shift 3
    (( $# > 0 )) || return 0
    local pill
    pill="$(ui_pill "$pill_lbl" "$pill_style")"
    if (( $# <= SKIP_DETAIL_LIMIT )); then
        local item
        for item in "$@"; do
            ui_tag '↷' "$pill $(ui_filename "$item")" "$C_GRAY" "$C_GRAY"
        done
    else
        ui_tag '↷' "$pill $# $group_msg" "$C_GRAY" "$C_GRAY"
    fi
}

# Updates main's local counters (c_new, c_skip, c_err), err_list, and caller's f_new/f_skip/f_err/f_total/sync_skips.
run_item() {
    local kind="$1" tag="$2" tag_col="$3" err_prefix="$4" fn="$5" src="$6" dst="$7"
    local base="${src##*/}"
    if is_output_current "$src" "$dst"; then
        c_skip=$((c_skip + 1))
        f_skip=$((f_skip + 1))
        sync_skips+=("$base")
        case "$kind" in
            QPDF) sync_pdf=$((sync_pdf + 1)) ;;
            COPY) sync_cp=$((sync_cp + 1)) ;;
            7Z)   sync_7z=$((sync_7z + 1)) ;;
        esac
        ui_progress "$f_new" "$f_skip" "$f_err" "$f_total" "$base"
        return 0
    fi
    if [[ "$SL_DRY_RUN" -eq 1 ]]; then
        ui_progress_clear
        sl_dry "$kind $src -> $dst"
        c_new=$((c_new + 1))
        f_new=$((f_new + 1))
        return 0
    fi
    ui_progress "$f_new" "$f_skip" "$f_err" "$f_total" "$base"
    if "$fn" "$src" "$dst"; then
        ui_tag '✓' "$(ui_pill "$tag" "$tag_col") $(ui_filename "$base")" "$C_GREEN" "$C_WHITE"
        c_new=$((c_new + 1))
        f_new=$((f_new + 1))
    else
        ui_tag '✗' "$(ui_pill "FAIL" "$P_RED") $(ui_filename "$base") ${C_RED}(${kind} failed)${C_RESET}" "$C_RED" "$C_RED"
        err_list+=("$err_prefix: $src")
        c_err=$((c_err + 1))
        f_err=$((f_err + 1))
    fi
    ui_progress "$f_new" "$f_skip" "$f_err" "$f_total" "$base"
}

# Updates main's local global_mode, counters (c_new, c_skip, c_err), and err_list.
process_folder() {
    local src_dir="$1" idx="$2" total="$3"
    local rel_dir label tgt_dir mode choice f
    rel_dir="${src_dir#"$SOURCE_DIR"}"
    rel_dir="${rel_dir#/}"
    label="[Root]"
    tgt_dir="$MIRROR_DIR"
    if [[ -n "$rel_dir" ]]; then
        label="$rel_dir"
        tgt_dir="$MIRROR_DIR/$rel_dir"
    fi

    local -a pdf_files=() copy_files=() zip_files=() skip_files=()
    while IFS= read -r -d '' f; do
        get_ext_lower "$f"
        if in_list "$EXT_LOWER" "${SKIP_EXTS[@]}"; then
            skip_files+=("$f")
        elif [[ "$EXT_LOWER" == "pdf" ]]; then
            pdf_files+=("$f")
        elif in_list "$EXT_LOWER" "${COPY_EXTS[@]}"; then
            copy_files+=("$f")
        else
            zip_files+=("$f")
        fi
    done < <(find "$src_dir" -maxdepth 1 -type f -print0 | LC_ALL=C sort -z)

    if [[ -n "$global_mode" ]]; then
        mode="$global_mode"
        printf '\n  %s[%d/%d] %s  (global: %s)%s\n' \
            "$C_GRAY" "$idx" "$total" "$label" "$(mode_label "$global_mode")" "$C_RESET"
    else
        if (( ${#zip_files[@]} > 0 )); then
            choice="$(prompt_folder_mode "$label" "$idx" "$total" "${#pdf_files[@]}" "${#copy_files[@]}" "${#skip_files[@]}" "${zip_files[@]}")" \
                || { sl_warn "Aborted by user (EOF)."; exit 130; }
        else
            choice="$(prompt_folder_mode "$label" "$idx" "$total" "${#pdf_files[@]}" "${#copy_files[@]}" "${#skip_files[@]}")" \
                || { sl_warn "Aborted by user (EOF)."; exit 130; }
        fi

        if [[ "$choice" == "A" ]]; then
            printf '\n  %sApply which mode to ALL remaining folders?%s\n' "$C_MAGENTA" "$C_RESET" >&2
            printf '    [1] Individual .7z   [2] Combined .7z   [3] QPDF only   [4] Skip all\n\n' >&2
            global_mode="$(read_choice "  Apply to ALL [1/2/3/4]: " "1|2|3|4")" \
                || { sl_warn "Aborted by user (EOF)."; exit 130; }
            mode="$global_mode"
        else
            mode="$choice"
        fi
    fi

    if [[ "$mode" == "4" ]]; then
        if [[ "$SL_DRY_RUN" -eq 1 ]]; then
            sl_dry "SKIP folder: $label"
        else
            ui_tag '↷' "$(ui_pill "SKIP" "$P_GRAY") ${C_GRAY}${label}${C_RESET}" "$C_GRAY" "$C_GRAY"
        fi
        return 0
    fi

    local f_new=0 f_skip=0 f_err=0 f_total=$(( ${#pdf_files[@]} + ${#copy_files[@]} ))
    local -a sync_skips=()
    local sync_pdf=0 sync_cp=0 sync_7z=0
    if [[ "$mode" == "1" ]]; then
        f_total=$((f_total + ${#zip_files[@]}))
    elif [[ "$mode" == "2" ]] && (( ${#zip_files[@]} > 0 )); then
        f_total=$((f_total + 1))
    fi

    local dst base stem
    # 1. PDFs -> always qpdf
    if (( ${#pdf_files[@]} > 0 )); then
        for f in "${pdf_files[@]}"; do
            base="${f##*/}"
            stem="${base%.*}"
            if [[ -z "$USER_PASS" ]]; then
                dst="$tgt_dir/${stem}-Restricted.pdf"
            else
                dst="$tgt_dir/${stem}-Encrypted.pdf"
            fi
            run_item "QPDF" "QPDF" "$P_BLUE" "QPDF FAIL" invoke_qpdf "$f" "$dst"
        done
    fi

    # 2. Copy-as-is files
    if (( ${#copy_files[@]} > 0 )); then
        for f in "${copy_files[@]}"; do
            base="${f##*/}"
            run_item "COPY" "COPY" "$P_PURPLE" "COPY FAIL" safe_copy "$f" "$tgt_dir/$base"
        done
    fi

    # 3. Non-PDF encryption
    if [[ "$mode" == "3" ]] || (( ${#zip_files[@]} == 0 )); then
        :
    elif [[ "$mode" == "2" ]]; then
        local folder_leaf arch_name newest_src
        folder_leaf="${src_dir##*/}"
        # Matches PS1 naming parity (_<FolderName>-Combined.7z even for [Root])
        arch_name="_${folder_leaf}-Combined.7z"
        dst="$tgt_dir/$arch_name"

        newest_src="${zip_files[0]}"
        for f in "${zip_files[@]}"; do
            [[ "$f" -nt "$newest_src" ]] && newest_src="$f"
        done

        if is_combined_current "$src_dir" "$newest_src" "$dst"; then
            sync_skips+=("$arch_name")
            sync_7z=$((sync_7z + 1))
            c_skip=$((c_skip + 1))
            f_skip=$((f_skip + 1))
        elif [[ "$SL_DRY_RUN" -eq 1 ]]; then
            ui_progress_clear
            sl_dry "7Z COMBINED (${#zip_files[@]} file(s)) -> $dst"
            c_new=$((c_new + 1))
            f_new=$((f_new + 1))
        else
            ui_progress "$f_new" "$f_skip" "$f_err" "$f_total" "$arch_name"
            if invoke_7z_combined "$dst" "${zip_files[@]}"; then
                ui_tag '✓' "$(ui_pill "7Z-C" "$P_CYAN") $(ui_filename "$arch_name") ${C_GRAY}(${#zip_files[@]} file(s))${C_RESET}" "$C_GREEN" "$C_WHITE"
                c_new=$((c_new + 1))
                f_new=$((f_new + 1))
            else
                ui_tag '✗' "$(ui_pill "FAIL" "$P_RED") ${C_RED}Combined 7z failed: ${label}${C_RESET}" "$C_RED" "$C_RED"
                err_list+=("7Z COMBINED FAIL: $src_dir")
                c_err=$((c_err + 1))
                f_err=$((f_err + 1))
            fi
        fi
        ui_progress "$f_new" "$f_skip" "$f_err" "$f_total" "$arch_name"
    elif [[ "$mode" == "1" ]]; then
        for f in "${zip_files[@]}"; do
            base="${f##*/}"
            run_item "7Z" " 7Z " "$P_GREEN" "7Z FAIL" invoke_7z_single "$f" "$tgt_dir/${base}.7z"
        done
    fi
    ui_progress_clear

    if [[ "$SL_DRY_RUN" -eq 0 ]]; then
        if (( ${#sync_skips[@]} > 0 )); then
            local sync_parts=""
            (( sync_pdf > 0 )) && sync_parts+="${sync_pdf} PDF · "
            (( sync_cp  > 0 )) && sync_parts+="${sync_cp} CP · "
            (( sync_7z  > 0 )) && sync_parts+="${sync_7z} 7Z · "
            sync_parts="${sync_parts% · }"
            ui_emit_skips "SYNC" "$P_GRAY" "synced (${sync_parts})" "${sync_skips[@]}"
        fi
        if [[ "$mode" == "3" ]] && (( ${#zip_files[@]} > 0 )); then
            ui_emit_skips "MODE" "$P_PURPLE" "skipped (Mode 3: QPDF only)" "${zip_files[@]}"
        fi
        if (( ${#skip_files[@]} > 0 )); then
            ui_emit_skips "IGNR" "$P_AMBER" "excluded script(s)" "${skip_files[@]}"
        fi
    fi
}

# Reads main's local counters (c_new, c_skip, c_err) and err_list.
report_summary() {
    # Orphan scan (additive mirror: never deletes mirror or source files)
    scan_orphans

    if [[ "$SL_DRY_RUN" -eq 1 ]]; then
        sl_dry "Orphan scan preview: ${#ORPHANS[@]} orphan(s) currently in mirror"
        sl_dry "Summary: $c_new planned, $c_skip already current, $c_err errors, ${#ORPHANS[@]} orphans"
        return 0
    fi

    if (( ${#err_list[@]} > 0 )); then
        {
            printf -- '--- Error Log: %s ---\n' "$(date)"
            printf '%s\n' "${err_list[@]}"
        } > "$LOG_ERR"
    fi

    write_orphan_log

    local sum_col="$C_GREEN" err_col="$C_GRAY" orp_col="$C_GRAY"
    (( c_err > 0 ))          && { sum_col="$C_RED"; err_col="$C_RED"; }
    (( ${#ORPHANS[@]} > 0 )) && orp_col="$C_YELLOW"

    local dur=""
    if [[ -n "$run_start" && -n "${EPOCHREALTIME:-}" ]]; then
        local s1="${run_start%%.*}" f1="${run_start#*.}"
        local s2="${EPOCHREALTIME%%.*}" f2="${EPOCHREALTIME#*.}"
        local d_ms=$(( (s2 - s1) * 1000 + (10#${f2:0:3} - 10#${f1:0:3}) ))
        (( d_ms < 0 )) && d_ms=0
        if (( d_ms >= 60000 )); then
            dur="$((d_ms / 60000))m $(( (d_ms % 60000) / 1000 ))s"
        else
            dur="$((d_ms / 1000)).$(( (d_ms % 1000) / 100 ))s"
        fi
    fi

    local bar_w=$((TUI_INNER - 4))
    local bar_total=$((c_new + c_skip + c_err + ${#ORPHANS[@]}))
    local head_title="SYNC COMPLETE"
    local head_gap=$((TUI_INNER - 4 - ${#head_title} - ${#dur}))
    (( head_gap < 1 )) && head_gap=1

    local legend_plain="● New ${c_new}   ● Skipped ${c_skip}   ● Errors ${c_err}   ● Orphans ${#ORPHANS[@]}"
    local legend_rend="${C_GREEN}●${C_RESET} ${C_WHITE}New ${c_new}${C_RESET}   ${C_GRAY}● Skipped ${c_skip}${C_RESET}   ${err_col}● Errors ${c_err}${C_RESET}   ${orp_col}● Orphans ${#ORPHANS[@]}${C_RESET}"
    local legend_left=$(( (TUI_INNER - 2 - ${#legend_plain}) / 2 ))
    (( legend_left < 0 )) && legend_left=0
    local legend_right=$((TUI_INNER - 2 - ${#legend_plain} - legend_left))
    (( legend_right < 0 )) && legend_right=0

    ui_progress_clear
    printf '\n'
    ui_box_rule "╭" "╮" "$sum_col"
    printf '  %s│%s  %s%s%s%*s%s%s%s  %s│%s\n' \
        "$sum_col" "$C_RESET" "$sum_col" "$head_title" "$C_RESET" \
        "$head_gap" "" "$C_GRAY" "$dur" "$C_RESET" "$sum_col" "$C_RESET"
    ui_card_row "" "" "$sum_col"
    printf '  %s│%s  %s  %s│%s\n' \
        "$sum_col" "$C_RESET" \
        "$(ui_stacked_bar "$bar_w" "$c_new" "$c_skip" "$c_err" "${#ORPHANS[@]}" "$bar_total")" \
        "$sum_col" "$C_RESET"
    ui_card_row "" "" "$sum_col"
    printf '  %s│%s  %*s%s%*s%s│%s\n' \
        "$sum_col" "$C_RESET" "$legend_left" "" "$legend_rend" "$legend_right" "" "$sum_col" "$C_RESET"
    ui_box_rule "╰" "╯" "$sum_col"

    if (( ${#ORPHANS[@]} > 0 )); then
        local o_shown=0 o_file o_rel
        for o_file in "${ORPHANS[@]}"; do
            if (( o_shown >= 5 )); then
                printf '    %s… and %d more orphan(s)%s\n' "$C_GRAY" "$(( ${#ORPHANS[@]} - o_shown ))" "$C_RESET"
                break
            fi
            o_rel="${o_file#"$MIRROR_DIR"/}"
            printf '    %s•%s %s%s%s\n' "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$o_rel" "$C_RESET"
            o_shown=$((o_shown + 1))
        done
    fi

    (( c_err > 0 ))          && ui_tag '✗' "$(ui_pill "FAIL" "$P_RED") Error log  : $LOG_ERR" "$C_RED" "$C_RED"
    (( ${#ORPHANS[@]} > 0 )) && ui_tag '!' "$(ui_pill "ORPH" "$P_AMBER") Orphan log : $LOG_ORP" "$C_YELLOW" "$C_YELLOW"

    (( c_err == 0 ))
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    local preset_mode="" run_start="${EPOCHREALTIME:-}"
    parse_args "$@"

    ui_banner

    check_tools || exit 1

    local parent_dir leaf_name
    parent_dir="$(dirname -- "$SOURCE_DIR")"
    parent_dir="${parent_dir%/}"
    leaf_name="${SOURCE_DIR##*/}"
    MIRROR_DIR="${parent_dir}/${leaf_name}-Encrypted"
    LOG_ERR="$MIRROR_DIR/sync_errors.log"
    LOG_ORP="$MIRROR_DIR/sync_orphans.log"

    prompt_passwords

    local -a active_dirs=()
    local d
    while IFS= read -r -d '' d; do
        active_dirs+=("$d")
    done < <(discover_active_dirs)

    if (( ${#active_dirs[@]} == 0 )); then
        sl_warn "No processable files found."
        if [[ -d "$MIRROR_DIR" ]]; then
            scan_orphans
            if [[ "$SL_DRY_RUN" -eq 1 ]]; then
                sl_dry "Orphan scan preview: ${#ORPHANS[@]} orphan(s) currently in mirror"
            else
                rm -f -- "$LOG_ERR"
                write_orphan_log
                (( ${#ORPHANS[@]} > 0 )) && ui_tag '!' "Orphan log : $LOG_ORP (${#ORPHANS[@]} orphan(s))" "$C_YELLOW" "$C_YELLOW"
            fi
        fi
        exit 0
    fi

    sl_info "Found ${#active_dirs[@]} folder(s) with processable files."
    prepare_mirror_tree

    local global_mode="$preset_mode"
    local c_new=0 c_skip=0 c_err=0
    local -a err_list=()
    local total=${#active_dirs[@]} idx=0 src_dir

    for src_dir in "${active_dirs[@]}"; do
        idx=$((idx + 1))
        process_folder "$src_dir" "$idx" "$total"
    done

    report_summary
}

main "$@"
