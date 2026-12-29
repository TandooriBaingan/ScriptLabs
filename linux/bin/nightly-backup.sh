#!/usr/bin/env bash
# Nightly encrypted backup pipeline (Cryptomator vault + rclone + restic).
# Reads folder list and remote settings from an untracked local config file,
# verifies credential permissions (no group/world access), prevents overlapping
# runs via flock, waits briefly for network connectivity on wake/resume,
# supports --dry-run and a status subcommand, and logs/notifies on failure.
set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
    SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH")"
fi
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

SCRIPTLABS_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Defaults (overridden by config file)
RCLONE_CONF="$HOME/.config/rclone/rclone.conf"
RESTIC_PASSWORD_FILE="$HOME/.config/restic/password"
CRYPTOMATOR_VAULT_DIR=""
RCLONE_CRYPTOMATOR_DEST=""
RCLONE_DELETED_DIR=""
MAX_DELETE="50"
RESTIC_REPO=""
BACKUP_PATHS=""
EXCLUDES=""
KEEP_DAILY="7"
KEEP_WEEKLY="4"
KEEP_MONTHLY="6"
LOG_FILE="$HOME/.local/state/scriptlabs/nightly-backup.log"
STATUS_FILE="$HOME/.local/state/scriptlabs/nightly-backup.status"
NOTIFY_ON_FAILURE="1"
NETWORK_WAIT_SECS="90"
NETWORK_CHECK_URL="https://www.googleapis.com"

CONFIG_FILE=""
ACTION="run"

usage() {
    cat <<'EOF'
Usage: nightly-backup.sh [OPTIONS] [run|status]

Run or inspect the nightly encrypted cloud backup pipeline.

Commands:
  run                Run the backup pipeline (default)
  status             Show last backup result, timestamp, recent log, and timer status

Options:
  -n, --dry-run      Preview what rclone/restic would upload without writing logs or changing remote
  -c, --config FILE  Path to local config file (default: ~/.config/scriptlabs/nightly-backup.conf)
      --status       Alias for 'status'
  -h, --help         Show this help message
EOF
}

expand_tilde() {
    local val="$1"
    case "$val" in
        "~") printf '%s' "$HOME" ;;
        [~]/*) printf '%s/%s' "$HOME" "${val#??}" ;;
        *) printf '%s' "$val" ;;
    esac
}

expand_colon_list() {
    local raw="$1"
    local -n _out=$2
    _out=()
    [[ -z "$raw" ]] && return 0
    local -a parts=()
    local item
    # Split strictly on ':' without filename globbing
    IFS=':' read -r -a parts <<< "$raw"
    for item in "${parts[@]}"; do
        [[ -n "$item" ]] && _out+=("$(expand_tilde "$item")")
    done
}

parse_config_value() {
    local raw="$1"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"

    if [[ "$raw" == \"* ]]; then
        local rest="${raw#\"}"
        [[ "$rest" == *\"* ]] || return 1
        local val="${rest%%\"*}"
        local after="${rest#*\"}"
        after="${after#"${after%%[![:space:]]*}"}"
        [[ -z "$after" || "$after" == \#* ]] || return 1
        printf '%s' "$val"
    elif [[ "$raw" == \'* ]]; then
        local rest="${raw#\'}"
        [[ "$rest" == *\'* ]] || return 1
        local val="${rest%%\'*}"
        local after="${rest#*\'}"
        after="${after#"${after%%[![:space:]]*}"}"
        [[ -z "$after" || "$after" == \#* ]] || return 1
        printf '%s' "$val"
    else
        if [[ "$raw" == \#* ]]; then
            raw=""
        else
            # Strip inline comments preceded by whitespace
            raw="${raw%%[[:space:]]#*}"
            raw="${raw%"${raw##*[![:space:]]}"}"
        fi
        printf '%s' "$raw"
    fi
}

require_nonneg_int() {
    local name="$1"
    local val="$2"
    if [[ ! "$val" =~ ^[0-9]+$ ]]; then
        sl_error "Invalid value for $name: '$val' (must be a non-negative integer)"
        return 1
    fi
}

check_config_permissions() {
    local path="$1"
    local owner mode
    owner="$(stat -L -c '%u' "$path")"
    mode="$(stat -L -c '%a' "$path")"
    if [[ "$owner" != "$(id -u)" ]]; then
        sl_error "Refusing to load config ($path): not owned by $(id -un)."
        return 1
    fi
    if (( (8#$mode & 022) != 0 )); then
        sl_error "Refusing to load config ($path): writable by group/others ($mode). Fix with: chmod 600 \"$path\""
        return 1
    fi
}

load_config() {
    local cfg="$1"
    if [[ -z "$cfg" ]]; then
        if [[ -n "${NIGHTLY_BACKUP_CONFIG:-}" ]]; then
            cfg="$NIGHTLY_BACKUP_CONFIG"
        elif [[ -f "$HOME/.config/scriptlabs/nightly-backup.conf" ]]; then
            cfg="$HOME/.config/scriptlabs/nightly-backup.conf"
        elif [[ -f "$SCRIPTLABS_ROOT/config/nightly-backup.conf" ]]; then
            cfg="$SCRIPTLABS_ROOT/config/nightly-backup.conf"
        else
            sl_error "No nightly-backup config found."
            sl_error "Copy linux/config/nightly-backup.conf.example to ~/.config/scriptlabs/nightly-backup.conf and edit it."
            return 1
        fi
    fi

    if [[ ! -f "$cfg" ]]; then
        sl_error "Config file not found: $cfg"
        return 1
    fi

    check_config_permissions "$cfg"

    local line key raw_val val
    while IFS= read -r line || [[ -n "$line" ]]; do
        # Strip leading/trailing whitespace and ignore comments/blank lines
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != *=* ]]; then
            sl_error "Malformed config line in $cfg: $line"
            return 1
        fi
        key="${line%%=*}"
        raw_val="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"

        if ! val="$(parse_config_value "$raw_val")"; then
            sl_error "Malformed config value for '$key' in $cfg"
            return 1
        fi

        case "$key" in
            RCLONE_CONF)             RCLONE_CONF="$(expand_tilde "$val")" ;;
            RESTIC_PASSWORD_FILE)    RESTIC_PASSWORD_FILE="$(expand_tilde "$val")" ;;
            CRYPTOMATOR_VAULT_DIR)   CRYPTOMATOR_VAULT_DIR="$(expand_tilde "$val")" ;;
            RCLONE_CRYPTOMATOR_DEST) RCLONE_CRYPTOMATOR_DEST="$val" ;;
            RCLONE_DELETED_DIR)      RCLONE_DELETED_DIR="$val" ;;
            MAX_DELETE)              MAX_DELETE="$val" ;;
            RESTIC_REPO)             RESTIC_REPO="$val" ;;
            BACKUP_PATHS)            BACKUP_PATHS="$val" ;;
            EXCLUDES)                EXCLUDES="$val" ;;
            KEEP_DAILY)              KEEP_DAILY="$val" ;;
            KEEP_WEEKLY)             KEEP_WEEKLY="$val" ;;
            KEEP_MONTHLY)            KEEP_MONTHLY="$val" ;;
            LOG_FILE)                LOG_FILE="$(expand_tilde "$val")" ;;
            STATUS_FILE)             STATUS_FILE="$(expand_tilde "$val")" ;;
            NOTIFY_ON_FAILURE)       NOTIFY_ON_FAILURE="$val" ;;
            NETWORK_WAIT_SECS)       NETWORK_WAIT_SECS="$val" ;;
            NETWORK_CHECK_URL)       NETWORK_CHECK_URL="$val" ;;
            *)
                sl_error "Unknown config key '$key' in $cfg"
                return 1
                ;;
        esac
    done < "$cfg"

    require_nonneg_int "MAX_DELETE" "$MAX_DELETE"
    require_nonneg_int "KEEP_DAILY" "$KEEP_DAILY"
    require_nonneg_int "KEEP_WEEKLY" "$KEEP_WEEKLY"
    require_nonneg_int "KEEP_MONTHLY" "$KEEP_MONTHLY"
    require_nonneg_int "NETWORK_WAIT_SECS" "$NETWORK_WAIT_SECS"
    if [[ "$NOTIFY_ON_FAILURE" != "0" && "$NOTIFY_ON_FAILURE" != "1" ]]; then
        sl_error "Invalid value for NOTIFY_ON_FAILURE: '$NOTIFY_ON_FAILURE' (must be 0 or 1)"
        return 1
    fi
    if [[ -n "$NETWORK_CHECK_URL" && "$NETWORK_CHECK_URL" != https://* && "$NETWORK_CHECK_URL" != http://* ]]; then
        sl_error "Invalid value for NETWORK_CHECK_URL: '$NETWORK_CHECK_URL' (must start with http:// or https://)"
        return 1
    fi
}

check_secret_file() {
    local path="$1"
    local label="$2"
    if [[ ! -f "$path" ]]; then
        sl_error "Missing $label file: $path"
        return 1
    fi
    local owner mode
    # -L follows symlinks so stow/chezmoi-managed secrets check target permissions
    owner="$(stat -L -c '%u' "$path")"
    mode="$(stat -L -c '%a' "$path")"
    if [[ "$owner" != "$(id -u)" ]]; then
        sl_error "Refusing to run: $label ($path) is not owned by $(id -un)."
        return 1
    fi
    # Refuse if any group/other, execute, or special (setuid/setgid/sticky) bits are set
    if (( (8#$mode & 07177) != 0 )); then
        sl_error "Refusing to run: $label ($path) has insecure permissions ($mode). Fix with: chmod 600 \"$path\""
        return 1
    fi
    return 0
}

log_line() {
    mkdir -p "$(dirname -- "$LOG_FILE")"
    printf '%s\n' "$*" | tee -a "$LOG_FILE"
}

check_network_once() {
    if command -v curl >/dev/null 2>&1; then
        # Exits 0 on any valid TLS/HTTP response; fails on DNS, routing, timeout, or captive-portal TLS errors
        curl -s --head --connect-timeout 5 --max-time 8 --output /dev/null "$NETWORK_CHECK_URL"
    else
        local host="${NETWORK_CHECK_URL#*://}"
        host="${host%%/*}"
        host="${host%%:*}"
        getent ahosts "$host" >/dev/null 2>&1
    fi
}

wait_for_network() {
    (( NETWORK_WAIT_SECS > 0 )) || return 0
    [[ -n "$NETWORK_CHECK_URL" ]] || return 0

    if check_network_once; then
        return 0
    fi

    local start=$SECONDS
    local deadline=$(( start + NETWORK_WAIT_SECS ))
    local msg="Network unavailable; waiting up to ${NETWORK_WAIT_SECS}s for ${NETWORK_CHECK_URL}..."
    if [[ "${SL_DRY_RUN:-0}" -eq 1 ]]; then
        sl_warn "$msg"
    else
        log_line "[$(date '+%Y-%m-%d %H:%M:%S')] $msg"
    fi

    while (( SECONDS < deadline )); do
        local remaining=$(( deadline - SECONDS ))
        sleep $(( remaining < 5 ? remaining : 5 ))
        if check_network_once; then
            local waited=$(( SECONDS - start ))
            if [[ "${SL_DRY_RUN:-0}" -eq 1 ]]; then
                sl_dry "Network online after ${waited}s."
            else
                log_line "[$(date '+%Y-%m-%d %H:%M:%S')] Network online after ${waited}s."
            fi
            return 0
        fi
    done

    sl_error "Network still unreachable after ${NETWORK_WAIT_SECS}s (${NETWORK_CHECK_URL})."
    return 1
}

write_status() {
    local state="$1"
    local detail="$2"
    local status_dir tmp_file
    status_dir="$(dirname -- "$STATUS_FILE")"
    mkdir -p "$status_dir"
    tmp_file="$(mktemp "${status_dir}/.nightly-backup.status.XXXXXX")"
    {
        printf 'STATUS=%s\n' "$state"
        printf 'TIMESTAMP=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        printf 'DETAIL=%s\n' "$detail"
    } > "$tmp_file"
    mv -f "$tmp_file" "$STATUS_FILE"
}

notify_failure() {
    local msg="$1"
    [[ "$NOTIFY_ON_FAILURE" == "1" ]] || return 0
    if ! command -v notify-send >/dev/null 2>&1; then
        return 0
    fi

    local uid bus
    uid="$(id -u)"
    bus="/run/user/${uid}/bus"
    if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -S "$bus" ]]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=$bus"
    fi

    if ! notify-send -u critical "Nightly Backup Failed" "$msg" >/dev/null 2>&1; then
        printf '[%s] WARN: notify-send failed (no active desktop notification daemon)\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

show_status() {
    if [[ -f "$STATUS_FILE" ]]; then
        printf '=== Last Nightly Backup Status ===\n'
        cat "$STATUS_FILE"
    else
        printf '=== Last Nightly Backup Status ===\n'
        printf 'STATUS=UNKNOWN (no run recorded yet at %s)\n' "$STATUS_FILE"
    fi

    if [[ -f "$LOG_FILE" ]]; then
        printf '\n=== Recent Log (%s) ===\n' "$LOG_FILE"
        tail -n 15 "$LOG_FILE"
    fi

    if command -v systemctl >/dev/null 2>&1; then
        printf '\n=== Systemd User Timer ===\n'
        systemctl --user status nightly-backup.timer --no-pager 2>&1 || true
    fi
}

run_backup() {
    sl_refuse_root
    sl_require_cmd flock "sudo apt install util-linux"

    # Prevent manual vs. timer/catch-up runs from overlapping
    local lock_dir="${XDG_RUNTIME_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/scriptlabs}"
    local lock_file="${lock_dir}/nightly-backup.lock"
    mkdir -p "$lock_dir"
    exec 9>"$lock_file"
    if ! flock -n 9; then
        sl_warn "Another nightly-backup instance is already running (lock: $lock_file); skipping."
        return 0
    fi

    local step_desc="preflight checks"
    on_failure() {
        local rc=$?
        trap - ERR
        local msg="Failed during: $step_desc (exit $rc)"
        if [[ "${SL_DRY_RUN:-0}" -eq 0 ]]; then
            mkdir -p "$(dirname -- "$LOG_FILE")" || true
            printf '[%s] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$LOG_FILE" || true
            write_status "FAILED" "$msg" || true
            notify_failure "$msg" || true
        fi
        exit "$rc"
    }
    trap on_failure ERR

    step_desc="loading configuration"
    load_config "$CONFIG_FILE"

    step_desc="preflight: rclone check"
    sl_require_cmd rclone "sudo apt install rclone"
    check_secret_file "$RCLONE_CONF" "rclone credentials"

    if [[ -n "$RESTIC_REPO" ]]; then
        step_desc="preflight: restic check"
        sl_require_cmd restic "sudo apt install restic"
        check_secret_file "$RESTIC_PASSWORD_FILE" "restic password"
        export RESTIC_PASSWORD_FILE
    fi

    export RCLONE_CONFIG="$RCLONE_CONF"

    local -a paths=()
    local -a excludes=()
    expand_colon_list "$BACKUP_PATHS" paths
    expand_colon_list "$EXCLUDES" excludes

    step_desc="preflight: config validation"
    if [[ -z "$CRYPTOMATOR_VAULT_DIR" && ( -z "$RESTIC_REPO" || ${#paths[@]} -eq 0 ) ]]; then
        sl_error "Nothing configured to back up (set CRYPTOMATOR_VAULT_DIR or RESTIC_REPO + BACKUP_PATHS)."
        false
    fi
    if [[ -n "$CRYPTOMATOR_VAULT_DIR" && -z "$RCLONE_CRYPTOMATOR_DEST" ]]; then
        sl_error "CRYPTOMATOR_VAULT_DIR is set, but RCLONE_CRYPTOMATOR_DEST is empty."
        false
    fi

    if [[ "${SL_DRY_RUN:-0}" -eq 1 ]]; then
        sl_dry "Dry-run enabled; no remote changes, logs, or status updates will be written."
        step_desc="waiting for network connectivity"
        wait_for_network

        if [[ -n "$CRYPTOMATOR_VAULT_DIR" ]]; then
            step_desc="rclone dry-run"
            if [[ ! -d "$CRYPTOMATOR_VAULT_DIR" ]]; then
                sl_warn "Cryptomator vault dir not found: $CRYPTOMATOR_VAULT_DIR"
            else
                local -a rclone_args=("sync" "$CRYPTOMATOR_VAULT_DIR" "$RCLONE_CRYPTOMATOR_DEST" "--dry-run" "--max-delete" "$MAX_DELETE" "--log-level" "INFO")
                [[ -n "$RCLONE_DELETED_DIR" ]] && rclone_args+=("--backup-dir" "${RCLONE_DELETED_DIR}/$(date +%F)")
                sl_dry "Running: rclone ${rclone_args[*]}"
                rclone "${rclone_args[@]}"
            fi
        fi

        if [[ -n "$RESTIC_REPO" && ${#paths[@]} -gt 0 ]]; then
            step_desc="restic dry-run"
            local -a restic_args=("-r" "$RESTIC_REPO" "backup" "--dry-run" "-vv")
            local ex
            for ex in "${excludes[@]}"; do
                restic_args+=("--exclude" "$ex")
            done
            restic_args+=("${paths[@]}")
            sl_dry "Running: restic ${restic_args[*]}"
            restic "${restic_args[@]}"
        fi
        trap - ERR
        return 0
    fi

    mkdir -p "$(dirname -- "$LOG_FILE")"

    log_line "[$(date '+%Y-%m-%d %H:%M:%S')] Starting Nightly Backup Pipeline..."

    step_desc="waiting for network connectivity"
    wait_for_network

    if [[ -n "$CRYPTOMATOR_VAULT_DIR" ]]; then
        step_desc="rclone Cryptomator sync"
        if [[ ! -d "$CRYPTOMATOR_VAULT_DIR" ]]; then
            sl_error "Cryptomator vault directory missing: $CRYPTOMATOR_VAULT_DIR"
            false
        fi
        log_line "==> Syncing Cryptomator Vault to $RCLONE_CRYPTOMATOR_DEST..."
        local -a rclone_args=("sync" "$CRYPTOMATOR_VAULT_DIR" "$RCLONE_CRYPTOMATOR_DEST" "--max-delete" "$MAX_DELETE" "--log-level" "INFO")
        [[ -n "$RCLONE_DELETED_DIR" ]] && rclone_args+=("--backup-dir" "${RCLONE_DELETED_DIR}/$(date +%F)")
        rclone "${rclone_args[@]}" 2>&1 | tee -a "$LOG_FILE"
    fi

    if [[ -n "$RESTIC_REPO" && ${#paths[@]} -gt 0 ]]; then
        step_desc="restic backup"
        log_line "==> Creating restic encrypted snapshot..."
        local -a restic_args=("-r" "$RESTIC_REPO" "backup" "--verbose")
        local ex
        for ex in "${excludes[@]}"; do
            restic_args+=("--exclude" "$ex")
        done
        restic_args+=("${paths[@]}")
        restic "${restic_args[@]}" 2>&1 | tee -a "$LOG_FILE"

        step_desc="restic forget retention"
        log_line "==> Applying retention policy with prune (daily=$KEEP_DAILY weekly=$KEEP_WEEKLY monthly=$KEEP_MONTHLY)..."
        restic -r "$RESTIC_REPO" forget --prune \
            --keep-daily "$KEEP_DAILY" \
            --keep-weekly "$KEEP_WEEKLY" \
            --keep-monthly "$KEEP_MONTHLY" 2>&1 | tee -a "$LOG_FILE"
    fi

    log_line "[$(date '+%Y-%m-%d %H:%M:%S')] Nightly backup finished successfully."

    trap - ERR
    write_status "SUCCESS" "Backup completed cleanly"
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--dry-run)
                SL_DRY_RUN=1
                shift
                ;;
            -c|--config)
                [[ $# -lt 2 ]] && { sl_error "--config requires a file path"; exit 2; }
                CONFIG_FILE="$2"
                shift 2
                ;;
            --status|status)
                ACTION="status"
                shift
                ;;
            run)
                ACTION="run"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                sl_error "Unknown option: $1"
                usage >&2
                exit 2
                ;;
            *)
                sl_error "Unexpected argument: $1"
                usage >&2
                exit 2
                ;;
        esac
    done

    if [[ "$ACTION" == "status" ]]; then
        load_config "$CONFIG_FILE"
        show_status
    else
        run_backup
    fi
}

main "$@"
