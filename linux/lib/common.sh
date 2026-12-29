# Shared helper library for ScriptLabs Linux scripts.
# Source from scripts under bin/:
#   source "$SCRIPT_DIR/../lib/common.sh"
# shellcheck shell=bash

sl_info()  { printf '[info] %s\n' "$*"; }
sl_warn()  { printf '[warn] %s\n' "$*" >&2; }
sl_error() { printf '[error] %s\n' "$*" >&2; }
sl_dry()   { printf '[dry-run] %s\n' "$*"; }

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
            sl_error "Missing required tool '$cmd'. Install: $hint"
        else
            sl_error "Missing required tool '$cmd'."
        fi
        return 1
    fi
    return 0
}

# Expand a leading ~ or ~/ without invoking eval or globbing.
sl_expand_tilde() {
    local val="$1"
    case "$val" in
        "~") printf '%s' "$HOME" ;;
        [~]/*) printf '%s/%s' "$HOME" "${val#??}" ;;
        *) printf '%s' "$val" ;;
    esac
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
