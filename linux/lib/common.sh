# Shared helper library for ScriptLabs Linux scripts.
# Source from scripts under bin/:
#   source "$SCRIPT_DIR/../lib/common.sh"
# shellcheck shell=bash

SL_DRY_RUN="${SL_DRY_RUN:-0}"

sl_info()  { printf '[info] %s\n' "$*"; }
sl_warn()  { printf '[warn] %s\n' "$*" >&2; }
sl_error() { printf '[error] %s\n' "$*" >&2; }
sl_dry()   { printf '[dry-run] %s\n' "$*"; }

# Run a command or preview it with shell-safe quoting when SL_DRY_RUN=1.
sl_run() {
    if [[ "${SL_DRY_RUN:-0}" -eq 1 ]]; then
        local quoted=""
        printf -v quoted ' %q' "$@"
        sl_dry "Would run:${quoted}"
        return 0
    fi
    "$@"
}

# Refuse execution as root where user-owned targets are expected.
sl_refuse_root() {
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        sl_error "Refusing to run as root. Run as your normal user instead."
        return 1
    fi
    return 0
}

# Check that a command exists in PATH; optionally print an install hint.
sl_require_cmd() {
    local cmd="$1"
    local hint="${2:-}"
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

# Resolve an existing path via readlink -e without stripping literal trailing newlines.
# Usage: sl_resolve_path VAR_NAME "$path"
sl_resolve_path() {
    local __var="$1"
    local __path="$2"
    local __raw

    if [[ ! "$__var" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        sl_error "Invalid variable name for sl_resolve_path"
        return 1
    fi
    if ! __raw="$(readlink -e -- "$__path" && printf x)"; then
        return 1
    fi
    __raw="${__raw%x}"
    __raw="${__raw%$'\n'}"
    printf -v "$__var" '%s' "$__raw"
}

# Return 0 if $1 is equal to or strictly inside canonical directory $2.
sl_is_within_root() {
    local path="$1"
    local root="$2"
    if [[ "$root" == "/" ]]; then
        [[ "$path" == /* ]]
        return
    fi
    [[ "$path" == "$root" || "$path" == "$root/"* ]]
}

# Return 0 if canonical path $1 is a protected system root or protected subtree.
# Note: /tmp/*, /mnt/*, and /media/* remain allowed when explicitly confirmed outside $HOME.
sl_is_forbidden_system_path() {
    local p="$1"
    case "$p" in
        /|/bin|/boot|/dev|/efi|/etc|/home|/lib|/lib32|/lib64|/libx32|/lost+found|/media|/mnt|/nix|/opt|/proc|/root|/run|/sbin|/snap|/srv|/sys|/tmp|/usr|/var)
            return 0
            ;;
        /bin/*|/boot/*|/dev/*|/efi/*|/etc/*|/lib/*|/lib32/*|/lib64/*|/libx32/*|/lost+found/*|/nix/*|/opt/*|/proc/*|/root/*|/run/*|/sbin/*|/snap/*|/srv/*|/sys/*|/usr/*|/var/*)
            return 0
            ;;
    esac
    return 1
}

# Re-verify leaf symlink status and canonical containment right before chmod.
# Usage: sl_safe_chmod MODE CANONICAL_ROOT TARGET_PATH
sl_safe_chmod() {
    local mode="$1"
    local root="$2"
    local target="$3"
    local real_target q_target

    if [[ -L "$target" ]]; then
        printf -v q_target '%q' "$target"
        sl_error "Refusing chmod: target became a symlink during run: $q_target"
        return 1
    fi
    if ! sl_resolve_path real_target "$target" || ! sl_is_within_root "$real_target" "$root"; then
        printf -v q_target '%q' "$target"
        sl_error "Refusing chmod outside target root (possible path swap): $q_target"
        return 1
    fi
    chmod "$mode" -- "$target"
}

# Prompt for a secret without echoing characters to the terminal.
# Usage: sl_prompt_secret VAR_NAME "Prompt: "
sl_prompt_secret() {
    local __var_name="$1"
    local __prompt="$2"
    local __val=""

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
