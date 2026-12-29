#!/usr/bin/env bash
# Standard Folders (Linux port of Symlink-ProfileFolders.ps1 purpose).
# Points standard XDG user directories (Pictures, Videos, Music, etc.) and
# optional short home links at the owner's Media Library / numbered folders.
#
# Safety defaults:
# - Dry-run by default: requires explicit --apply to make any change.
# - Never replaces an existing symlink pointing elsewhere.
# - Refuses non-empty local folders unless --apply --merge is specified.
# - On --merge, copies first and verifies file lists + sha256 checksums before
#   removing the old folder; never deletes anything it could not verify.
set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
    SCRIPT_PATH="$(readlink -f "$SCRIPT_PATH")"
fi
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

SCRIPTLABS_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

APPLY=0
MERGE=0
CONFIG_FILE=""

declare -a ENTRY_KINDS=()
declare -a ENTRY_XDG_KEYS=()
declare -a ENTRY_LOCALS=()
declare -a ENTRY_TARGETS=()

usage() {
    cat <<'EOF'
Usage: standard-folders.sh [OPTIONS]

Safely point standard user folders at your configured Media Library targets.
Runs in dry-run preview mode by default unless --apply is passed.

Options:
      --apply          Actually perform updates and create symlinks
      --merge          Merge non-empty local folders into target (requires --apply),
                       verifying file lists and SHA-256 checksums before deleting old copy
  -n, --dry-run        Preview actions only (default)
  -c, --config FILE    Path to local config (default: ~/.config/scriptlabs/standard-folders.conf)
  -h, --help           Show this help message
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

load_config() {
    local cfg="$1"
    if [[ -z "$cfg" ]]; then
        if [[ -n "${STANDARD_FOLDERS_CONFIG:-}" ]]; then
            cfg="$STANDARD_FOLDERS_CONFIG"
        elif [[ -f "$HOME/.config/scriptlabs/standard-folders.conf" ]]; then
            cfg="$HOME/.config/scriptlabs/standard-folders.conf"
        elif [[ -f "$SCRIPTLABS_ROOT/config/standard-folders.conf" ]]; then
            cfg="$SCRIPTLABS_ROOT/config/standard-folders.conf"
        else
            sl_error "No standard-folders config found."
            sl_error "Copy linux/config/standard-folders.conf.example to ~/.config/scriptlabs/standard-folders.conf and edit it."
            exit 1
        fi
    fi

    if [[ ! -f "$cfg" ]]; then
        sl_error "Config file not found: $cfg"
        exit 1
    fi

    local line lhs rhs kind xdg_key local_sub
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != *=* ]]; then
            sl_error "Malformed config line in $cfg: $line"
            exit 1
        fi
        lhs="${line%%=*}"
        rhs="$(expand_tilde "${line#*=}")"

        if [[ "$lhs" == XDG:*:* ]]; then
            kind="XDG"
            local rest="${lhs#XDG:}"
            xdg_key="${rest%%:*}"
            local_sub="${rest#*:}"
            case "$xdg_key" in
                PICTURES|VIDEOS|MUSIC|DOCUMENTS|DOWNLOAD|DESKTOP|TEMPLATES|PUBLICSHARE) ;;
                *)
                    sl_error "Unsupported XDG key '$xdg_key' in $cfg"
                    exit 1
                    ;;
            esac
        elif [[ "$lhs" == LINK:* ]]; then
            kind="LINK"
            xdg_key=""
            local_sub="${lhs#LINK:}"
        else
            sl_error "Invalid mapping key '$lhs' in $cfg (expected XDG:<KEY>:<DIR> or LINK:<DIR>)"
            exit 1
        fi

        local_sub="$(normalize_path_str "$local_sub")"
        rhs="$(normalize_path_str "$rhs")"

        if [[ -z "$local_sub" || "$local_sub" == /* || "$local_sub" =~ (^|/)\.\.?(/|$) \
           || -z "$rhs" || "$rhs" != /* || "$rhs" == "/" || "$rhs" =~ (^|/)\.\.(/|$) ]]; then
            sl_error "Invalid mapping '$line' in $cfg"
            exit 1
        fi

        ENTRY_KINDS+=("$kind")
        ENTRY_XDG_KEYS+=("$xdg_key")
        ENTRY_LOCALS+=("$HOME/$local_sub")
        ENTRY_TARGETS+=("$rhs")
    done < "$cfg"

    if [[ ${#ENTRY_KINDS[@]} -eq 0 ]]; then
        sl_warn "No folder mappings found in $cfg"
        exit 0
    fi
}

XDG_BACKUP_DONE=0

normalize_path_str() {
    local p="$1"
    while [[ "$p" == *//* ]]; do
        p="${p//\/\///}"
    done
    while [[ "$p" == */ && "$p" != "/" ]]; do
        p="${p%/}"
    done
    printf '%s' "$p"
}

assert_disjoint_paths() {
    local src="$1"
    local dst="$2"
    local src_real dst_real home_real

    src_real="$(realpath -m -- "$src")" || { sl_error "Failed to resolve '$src'"; return 1; }
    dst_real="$(realpath -m -- "$dst")" || { sl_error "Failed to resolve '$dst'"; return 1; }
    home_real="$(realpath -m -- "$HOME")" || { sl_error "Failed to resolve \$HOME"; return 1; }

    if [[ "$src_real" == "/" || "$src_real" == "$home_real" ]]; then
        sl_error "Refusing unsafe local path: '$src_real'"
        return 1
    fi
    if [[ "$dst_real" == "/" || "$dst_real" == "$home_real" ]]; then
        sl_error "Refusing unsafe target path: '$dst_real'"
        return 1
    fi
    if [[ "$src_real" == "$dst_real" || "$dst_real" == "$src_real"/* || "$src_real" == "$dst_real"/* ]]; then
        sl_error "Refusing overlapping paths: '$src_real' and '$dst_real' must be disjoint"
        return 1
    fi
    return 0
}

hash_file() {
    local path="$1"
    local out hash
    [[ "$path" == -* ]] && path="./$path"
    out="$(sha256sum "$path")" || return 1
    hash="${out%% *}"
    hash="${hash#\\}"
    [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
    printf '%s' "$hash"
}

backup_user_dirs_once() {
    (( XDG_BACKUP_DONE )) && return 0

    local cfg_home="${XDG_CONFIG_HOME:-$HOME/.config}"
    local user_dirs_file="$cfg_home/user-dirs.dirs"

    if [[ -L "$user_dirs_file" ]]; then
        sl_warn "'$user_dirs_file' is a symlink; xdg-user-dirs-update replaces it atomically and will break the symlink."
    fi

    if [[ -e "$user_dirs_file" ]]; then
        local backup_file
        backup_file="${user_dirs_file}.bak.$(date +%Y%m%d-%H%M%S)"
        if ! cp -pL -- "$user_dirs_file" "$backup_file"; then
            sl_error "Failed to back up '$user_dirs_file' to '$backup_file'"
            return 1
        fi
        sl_info "Backed up XDG config to $backup_file"
    fi

    XDG_BACKUP_DONE=1
    return 0
}

update_xdg_dir() {
    local xdg_key="$1"
    local target_dir
    target_dir="$(normalize_path_str "$2")"
    [[ -z "$xdg_key" ]] && return 0

    if [[ "$target_dir" != /* || "$target_dir" == "/" ]]; then
        sl_error "Refusing to set XDG $xdg_key to invalid path '$target_dir' (must be absolute and non-root)"
        return 1
    fi

    local current_xdg=""
    if command -v xdg-user-dir >/dev/null 2>&1; then
        current_xdg="$(xdg-user-dir "$xdg_key" 2>/dev/null || true)"
    fi

    local cur_norm=""
    if [[ -n "$current_xdg" ]]; then
        cur_norm="$(normalize_path_str "$current_xdg")"
    fi

    if [[ -n "$cur_norm" && "$cur_norm" == "$target_dir" ]]; then
        sl_info "XDG $xdg_key already points to $target_dir"
        return 0
    fi

    if (( ! APPLY )); then
        sl_dry "Would run: xdg-user-dirs-update --set $xdg_key $target_dir"
        return 0
    fi

    if [[ ! -d "$target_dir" ]]; then
        sl_error "Refusing to update XDG $xdg_key: target directory '$target_dir' does not exist"
        return 1
    fi

    backup_user_dirs_once || return 1

    if ! xdg-user-dirs-update --set "$xdg_key" "$target_dir"; then
        sl_error "xdg-user-dirs-update --set $xdg_key '$target_dir' failed"
        return 1
    fi

    local home_norm
    home_norm="$(normalize_path_str "$HOME")"
    if [[ "$target_dir" != "$home_norm"/* ]]; then
        local user_dirs_conf="${XDG_CONFIG_HOME:-$HOME/.config}/user-dirs.conf"
        if [[ ! -f "$user_dirs_conf" ]] || ! grep -Eq '^[[:space:]]*enabled[[:space:]]*=[[:space:]]*[Ff]alse[[:space:]]*$' "$user_dirs_conf"; then
            sl_warn "XDG $xdg_key targets '$target_dir' outside \$HOME; unmounted drives at login will reset it unless 'enabled=False' is set in $user_dirs_conf."
        fi
    fi

    sl_info "Updated XDG $xdg_key -> $target_dir"
    return 0
}

preflight_merge_scan() {
    local src_dir dst_dir src_real
    src_dir="$(normalize_path_str "$1")"
    dst_dir="$(normalize_path_str "$2")"
    src_real="$(realpath -m -- "$src_dir")" || return 1

    local fd find_pid p rel dst conflicts=0
    exec {fd}< <(find "$src_dir" -mindepth 1 -print0)
    find_pid=$!

    while IFS= read -r -d '' p <&"$fd"; do
        rel="${p#"$src_dir"/}"
        if [[ "$rel" == "$p" || -z "$rel" ]]; then
            sl_error "Internal error: failed to compute relative path for '$p'"
            conflicts=$((conflicts + 1))
            continue
        fi
        dst="$dst_dir/$rel"

        if [[ -L "$p" ]]; then
            local src_lt dst_lt
            if ! src_lt="$(readlink -- "$p")"; then
                sl_error "Failed to read symlink target for '$p'"
                conflicts=$((conflicts + 1))
                continue
            fi
            if [[ "$src_lt" != /* ]]; then
                local rel_dir="" lexical_target resolved_target
                [[ "$rel" == */* ]] && rel_dir="${rel%/*}"
                if ! lexical_target="$(realpath -ms -- "$src_real/${rel_dir:+$rel_dir/}$src_lt")"; then
                    sl_error "Failed to resolve relative symlink '$p' -> '$src_lt'"
                    conflicts=$((conflicts + 1))
                    continue
                fi
                if [[ "$lexical_target" != "$src_real" && "$lexical_target" != "$src_real"/* ]]; then
                    sl_error "Merge conflict: relative symlink '$p' -> '$src_lt' escapes source folder and would break after move."
                    conflicts=$((conflicts + 1))
                    continue
                fi
                if ! resolved_target="$(realpath -m -- "$p")"; then
                    sl_error "Merge conflict: relative symlink '$p' -> '$src_lt' could not be resolved (possible symlink loop)."
                    conflicts=$((conflicts + 1))
                    continue
                fi
                if [[ "$resolved_target" != "$src_real" && "$resolved_target" != "$src_real"/* ]]; then
                    sl_error "Merge conflict: chained relative symlink '$p' -> '$src_lt' resolves outside source folder ('$resolved_target')."
                    conflicts=$((conflicts + 1))
                    continue
                fi
            fi
            if [[ -L "$dst" ]]; then
                if ! dst_lt="$(readlink -- "$dst")" || [[ "$dst_lt" != "$src_lt" ]]; then
                    sl_error "Merge conflict: symlink '$dst' points to a different target."
                    conflicts=$((conflicts + 1))
                fi
            elif [[ -e "$dst" ]]; then
                sl_error "Merge conflict: '$dst' already exists as a non-symlink."
                conflicts=$((conflicts + 1))
            fi
        elif [[ -d "$p" ]]; then
            if [[ -L "$dst" ]]; then
                sl_error "Merge conflict: destination directory path '$dst' is a symlink; refusing to follow."
                conflicts=$((conflicts + 1))
            elif [[ -e "$dst" && ! -d "$dst" ]]; then
                sl_error "Merge conflict: '$dst' already exists as a non-directory."
                conflicts=$((conflicts + 1))
            fi
        elif [[ -f "$p" ]]; then
            if [[ -L "$dst" ]]; then
                sl_error "Merge conflict: destination file path '$dst' is a symlink; refusing to follow."
                conflicts=$((conflicts + 1))
            elif [[ -e "$dst" ]]; then
                if [[ ! -f "$dst" ]]; then
                    sl_error "Merge conflict: '$dst' already exists and is not a regular file."
                    conflicts=$((conflicts + 1))
                elif [[ "$p" -ef "$dst" ]]; then
                    sl_error "Merge conflict: '$p' and '$dst' refer to the same inode."
                    conflicts=$((conflicts + 1))
                else
                    local s1 s2
                    if ! s1="$(hash_file "$p")" || ! s2="$(hash_file "$dst")" || [[ "$s1" != "$s2" ]]; then
                        sl_error "Merge conflict: '$dst' already exists with different content; refusing to overwrite."
                        conflicts=$((conflicts + 1))
                    fi
                fi
            fi
        else
            sl_error "Merge conflict: unsupported special file '$p' (FIFO, socket, or device)."
            conflicts=$((conflicts + 1))
        fi
    done

    exec {fd}<&-
    if ! wait "$find_pid"; then
        sl_error "Pre-merge scan failed while traversing '$src_dir'"
        return 1
    fi

    (( conflicts == 0 ))
}

copy_dir_entries() {
    local src_dir dst_dir
    src_dir="$(normalize_path_str "$1")"
    dst_dir="$(normalize_path_str "$2")"

    if command -v rsync >/dev/null 2>&1; then
        local fd find_pid rc=0
        exec {fd}< <(find "$src_dir" -mindepth 1 -maxdepth 1 -printf '%P\0')
        find_pid=$!
        rsync -r -lptD --ignore-existing --omit-dir-times --from0 --files-from=- -- "$src_dir/" "$dst_dir/" <&"$fd" || rc=$?
        exec {fd}<&-
        if ! wait "$find_pid"; then
            sl_error "Failed to enumerate top-level entries in '$src_dir'"
            return 1
        fi
        return "$rc"
    fi

    local noclobber_flag="-n"
    local cp_help
    cp_help="$(cp --help 2>&1 || true)"
    if grep -q -- '--update\[=' <<<"$cp_help"; then
        noclobber_flag="--update=none"
    fi

    local fd find_pid rc=0
    exec {fd}< <(find "$src_dir" -mindepth 1 -maxdepth 1 -print0)
    find_pid=$!
    xargs -0 -r cp -a "$noclobber_flag" -t "$dst_dir" -- <&"$fd" || rc=$?
    exec {fd}<&-
    if ! wait "$find_pid"; then
        sl_error "Failed to enumerate top-level entries in '$src_dir'"
        return 1
    fi
    return "$rc"
}

verify_merge_copy() {
    local src_dir dst_dir
    src_dir="$(normalize_path_str "$1")"
    dst_dir="$(normalize_path_str "$2")"

    local fd find_pid p rel dst errors=0
    exec {fd}< <(find "$src_dir" -mindepth 1 -print0)
    find_pid=$!

    while IFS= read -r -d '' p <&"$fd"; do
        rel="${p#"$src_dir"/}"
        if [[ "$rel" == "$p" || -z "$rel" ]]; then
            sl_error "Verification failed: prefix mismatch for '$p'"
            errors=$((errors + 1))
            continue
        fi
        dst="$dst_dir/$rel"

        if [[ -L "$p" ]]; then
            local src_lt dst_lt
            if [[ ! -L "$dst" ]]; then
                sl_error "Verification failed: missing symlink in target: '$dst'"
                errors=$((errors + 1))
                continue
            fi
            if ! src_lt="$(readlink -- "$p")" || ! dst_lt="$(readlink -- "$dst")"; then
                sl_error "Verification failed: could not read symlink '$rel'"
                errors=$((errors + 1))
                continue
            fi
            if [[ "$src_lt" != "$dst_lt" ]]; then
                sl_error "Verification failed: symlink target mismatch for '$rel'"
                errors=$((errors + 1))
            fi
        elif [[ -d "$p" ]]; then
            if [[ -L "$dst" || ! -d "$dst" ]]; then
                sl_error "Verification failed: missing real directory in target: '$dst'"
                errors=$((errors + 1))
            elif [[ "$p" -ef "$dst" ]]; then
                sl_error "Verification failed: directory '$p' and '$dst' share the same inode"
                errors=$((errors + 1))
            fi
        elif [[ -f "$p" ]]; then
            if [[ -L "$dst" || ! -f "$dst" ]]; then
                sl_error "Verification failed: missing real file in target: '$dst'"
                errors=$((errors + 1))
                continue
            fi
            if [[ "$p" -ef "$dst" ]]; then
                sl_error "Verification failed: '$p' and '$dst' share the same inode"
                errors=$((errors + 1))
                continue
            fi
            local src_sum dst_sum
            if ! src_sum="$(hash_file "$p")" || ! dst_sum="$(hash_file "$dst")"; then
                sl_error "Verification failed: checksum read error for '$rel'"
                errors=$((errors + 1))
                continue
            fi
            if [[ "$src_sum" != "$dst_sum" ]]; then
                sl_error "Verification failed: checksum mismatch for '$rel' ($src_sum != $dst_sum)"
                errors=$((errors + 1))
            fi
        else
            sl_error "Verification failed: unsupported special file '$p'"
            errors=$((errors + 1))
        fi
    done

    exec {fd}<&-
    if ! wait "$find_pid"; then
        sl_error "Verification failed: directory traversal error in '$src_dir'"
        return 1
    fi

    (( errors == 0 ))
}

_restore_staging_dir() {
    local staging_parent="$1"
    local staging_src="$2"
    local local_dir="$3"

    if [[ ! -e "$local_dir" && ! -L "$local_dir" ]]; then
        if mv -T -- "$staging_src" "$local_dir"; then
            rmdir -- "$staging_parent" 2>/dev/null || true
            sl_warn "Restored original folder '$local_dir' from staging."
            return 0
        fi
    fi
    sl_error "Could not auto-restore '$local_dir'; original data preserved intact at '$staging_src'."
    return 1
}

merge_nonempty_folder() {
    local local_dir target_dir
    local_dir="$(normalize_path_str "$1")"
    target_dir="$(normalize_path_str "$2")"

    assert_disjoint_paths "$local_dir" "$target_dir" || return 1

    if ! mkdir -p -- "$target_dir"; then
        sl_error "Failed to create target directory '$target_dir'"
        return 1
    fi

    # Atomically move local_dir to a same-filesystem 0700 staging dir to quiesce writes
    local parent_dir base_name staging_parent staging_src
    parent_dir="$(dirname -- "$local_dir")"
    base_name="$(basename -- "$local_dir")"
    if ! staging_parent="$(mktemp -d -- "$parent_dir/.${base_name}.merge-staging.XXXXXX")"; then
        sl_error "Failed to create staging directory in '$parent_dir'"
        return 1
    fi
    staging_src="$staging_parent/src"

    if ! mv -T -- "$local_dir" "$staging_src"; then
        rmdir -- "$staging_parent" 2>/dev/null || true
        sl_error "Failed to stage '$local_dir' for merge"
        return 1
    fi

    if ! preflight_merge_scan "$staging_src" "$target_dir"; then
        _restore_staging_dir "$staging_parent" "$staging_src" "$local_dir"
        return 1
    fi

    if ! copy_dir_entries "$staging_src" "$target_dir"; then
        sl_error "Copy into '$target_dir' failed; aborting merge."
        _restore_staging_dir "$staging_parent" "$staging_src" "$local_dir"
        return 1
    fi

    if ! verify_merge_copy "$staging_src" "$target_dir"; then
        sl_error "Aborting delete of '$staging_src' because verification failed."
        _restore_staging_dir "$staging_parent" "$staging_src" "$local_dir"
        return 1
    fi

    # Guard against a background process recreating local_dir during copy/verify
    if [[ -d "$local_dir" && ! -L "$local_dir" ]]; then
        if ! rmdir -- "$local_dir" 2>/dev/null; then
            sl_error "Another process recreated non-empty '$local_dir' during merge; keeping verified target '$target_dir' and staging backup '$staging_src'."
            return 1
        fi
    elif [[ -e "$local_dir" || -L "$local_dir" ]]; then
        sl_error "Unexpected entry appeared at '$local_dir' during merge; keeping staging backup '$staging_src'."
        return 1
    fi

    if ! ln -sT -- "$target_dir" "$local_dir"; then
        sl_error "Failed to create symlink '$local_dir' -> '$target_dir'; keeping staging backup '$staging_src'."
        return 1
    fi

    chmod -R u+rwx -- "$staging_parent" 2>/dev/null || true
    if ! rm -rf -- "$staging_parent"; then
        sl_error "Merged and linked '$local_dir' -> '$target_dir', but cleanup of '$staging_parent' failed; remove it manually."
        return 1
    fi

    sl_info "Merged, verified, and symlinked '$local_dir' -> '$target_dir'"
    return 0
}

process_entry() {
    local kind="$1"
    local xdg_key="$2"
    local local_path target_dir
    local_path="$(normalize_path_str "$3")"
    target_dir="$(normalize_path_str "$4")"

    sl_info "Processing $local_path -> $target_dir"

    if [[ -L "$local_path" ]]; then
        local cur_target want_target
        cur_target="$(realpath -m -- "$local_path" 2>/dev/null || readlink -- "$local_path")"
        want_target="$(realpath -m -- "$target_dir" 2>/dev/null || printf '%s' "$target_dir")"
        if [[ "$cur_target" == "$want_target" ]]; then
            sl_info "Already linked: $local_path -> $target_dir"
            if [[ "$kind" == "XDG" ]]; then
                update_xdg_dir "$xdg_key" "$target_dir" || return 1
            fi
            return 0
        fi
        sl_error "Existing symlink '$local_path' points to '$cur_target', not '$want_target'. Refusing to replace automatically."
        return 1
    fi

    assert_disjoint_paths "$local_path" "$target_dir" || return 1

    if [[ -e "$local_path" && ! -d "$local_path" ]]; then
        sl_error "Existing non-directory file at '$local_path'. Refusing to overwrite."
        return 1
    fi

    if [[ -d "$local_path" ]]; then
        local non_empty
        if ! non_empty="$(find "$local_path" -mindepth 1 -printf '1' -quit)"; then
            sl_error "Failed to inspect '$local_path'"
            return 1
        fi
        if [[ -n "$non_empty" ]]; then
            if (( ! MERGE )); then
                sl_error "Refusing non-empty folder '$local_path' (re-run with --apply --merge to copy, verify checksums, and merge)."
                return 1
            fi
            if (( ! APPLY )); then
                sl_dry "Would merge '$local_path' into '$target_dir', verify file list + SHA-256 checksums, remove '$local_path', and symlink $local_path -> $target_dir"
                if [[ "$kind" == "XDG" ]]; then
                    update_xdg_dir "$xdg_key" "$target_dir" || return 1
                fi
                return 0
            fi
            merge_nonempty_folder "$local_path" "$target_dir" || return 1
            if [[ "$kind" == "XDG" ]]; then
                update_xdg_dir "$xdg_key" "$target_dir" || return 1
            fi
            return 0
        else
            if (( ! APPLY )); then
                sl_dry "Would replace empty dir '$local_path' with symlink -> '$target_dir'"
                if [[ "$kind" == "XDG" ]]; then
                    update_xdg_dir "$xdg_key" "$target_dir" || return 1
                fi
                return 0
            fi
            mkdir -p -- "$target_dir" || { sl_error "Failed to create '$target_dir'"; return 1; }
            rmdir -- "$local_path" || { sl_error "Failed to remove empty dir '$local_path' (may no longer be empty)"; return 1; }
            ln -sT -- "$target_dir" "$local_path" || { sl_error "Failed to create symlink '$local_path' -> '$target_dir'"; return 1; }
            sl_info "Symlinked: $local_path -> $target_dir"
            if [[ "$kind" == "XDG" ]]; then
                update_xdg_dir "$xdg_key" "$target_dir" || return 1
            fi
            return 0
        fi
    fi

    if (( ! APPLY )); then
        sl_dry "Would ensure target '$target_dir' and symlink $local_path -> $target_dir"
        if [[ "$kind" == "XDG" ]]; then
            update_xdg_dir "$xdg_key" "$target_dir" || return 1
        fi
        return 0
    fi

    mkdir -p -- "$(dirname -- "$local_path")" "$target_dir" || { sl_error "Failed to create directories for '$local_path' -> '$target_dir'"; return 1; }
    ln -sT -- "$target_dir" "$local_path" || { sl_error "Failed to create symlink '$local_path' -> '$target_dir'"; return 1; }
    sl_info "Symlinked: $local_path -> $target_dir"
    if [[ "$kind" == "XDG" ]]; then
        update_xdg_dir "$xdg_key" "$target_dir" || return 1
    fi
    return 0
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --apply)
                APPLY=1
                shift
                ;;
            --merge)
                MERGE=1
                shift
                ;;
            -n|--dry-run)
                APPLY=0
                shift
                ;;
            -c|--config)
                [[ $# -lt 2 ]] && { sl_error "--config requires a file path"; exit 2; }
                CONFIG_FILE="$2"
                shift 2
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

    sl_refuse_root
    sl_require_cmd xdg-user-dirs-update "sudo apt install xdg-user-dirs"
    sl_require_cmd xdg-user-dir "sudo apt install xdg-user-dirs"
    sl_require_cmd sha256sum "coreutils"
    sl_require_cmd realpath "coreutils"

    if (( ! APPLY )); then
        sl_dry "Preview mode (pass --apply to make changes)."
    fi

    load_config "$CONFIG_FILE"

    local errors=0
    local i
    for (( i = 0; i < ${#ENTRY_KINDS[@]}; i++ )); do
        if ! process_entry "${ENTRY_KINDS[$i]}" "${ENTRY_XDG_KEYS[$i]}" "${ENTRY_LOCALS[$i]}" "${ENTRY_TARGETS[$i]}"; then
            errors=$((errors + 1))
        fi
    done

    if (( errors > 0 )); then
        sl_warn "Completed with $errors error(s) or skipped conflict(s)."
        return 1
    fi
    sl_info "All standard folder entries processed cleanly."
    return 0
}

main "$@"
