#!/usr/bin/env bash
# rclone-mirror [-n|--dry-run] [-h|--help]
# Mirror a folder (e.g. a Cryptomator vault's encrypted files) with rclone sync.
# Config: ~/.config/scriptlabs/rclone-mirror.conf   Exit: 75 busy
set -euo pipefail
umask 077

die()     { echo "rclone-mirror: $*" >&2; exit 1; }
need()    { command -v "$1" >/dev/null || die "'$1' not found, install package: $2"; }
private() { [[ -f $1 && -O $1 && $(stat -Lc %a "$1") == [46]00 ]] || die "$1 must exist, be yours and be chmod 600 or 400"; }

case "$#:${1-}" in
    0:)               dry=() ;;
    1:-n|1:--dry-run) dry=(--dry-run) ;;
    1:-h|1:--help)    sed -n '2,4s/^# //p' "$0"; exit 0 ;;
    *)                echo "rclone-mirror: bad arguments, see --help" >&2; exit 2 ;;
esac
(( EUID )) || die "do not run as root"
need rclone rclone
need flock util-linux

dir=${XDG_CONFIG_HOME:-$HOME/.config}/scriptlabs
state=${XDG_STATE_HOME:-$HOME/.local/state}/scriptlabs
conf=$dir/rclone-mirror.conf
private "$conf"
SRC_DIR="" RCLONE_DEST="" RCLONE_DELETED_DIR="" REFUSE_IF_MOUNTED=""
FILTER_FILE=$dir/rclone-filter.txt
MAX_DELETE=50
set -a          # export RCLONE_* to rclone
# shellcheck disable=SC1090
source <(tr -d '\r' < "$conf")
set +a
export RCLONE_ASK_PASSWORD=false

[[ $MAX_DELETE =~ ^[0-9]+$ ]] || die "MAX_DELETE must be a whole number"
[[ -n $SRC_DIR && -n $RCLONE_DEST && -n $RCLONE_DELETED_DIR ]] ||
    die "set SRC_DIR, RCLONE_DEST and RCLONE_DELETED_DIR in $conf"
[[ -d $SRC_DIR && -n $(ls -A "$SRC_DIR") ]] || die "source is missing or empty, refusing to sync: $SRC_DIR"
if [[ -n $REFUSE_IF_MOUNTED ]]; then
    need mountpoint util-linux
    ! mountpoint -q "$REFUSE_IF_MOUNTED" || die "vault is unlocked (mounted at $REFUSE_IF_MOUNTED), lock it first"
fi
[[ ${RCLONE_PASSWORD_COMMAND-} != *secret-tool* ]] ||
    need secret-tool "libsecret (Arch) or libsecret-tools (Mint, Zorin)"
rclone_conf=${RCLONE_CONFIG:-$HOME/.config/rclone/rclone.conf}
private "$rclone_conf"
grep -q '^RCLONE_ENCRYPT_V' "$rclone_conf" || echo "rclone-mirror: warning: rclone.conf is not encrypted" >&2

lockdir=/run/user/$UID          # fixed path: survives an editor replacing the config
[[ -d $lockdir ]] || { lockdir=$state; mkdir -p "$state"; }
exec 9>"$lockdir/scriptlabs-rclone-mirror.lock"
flock -n 9 || { echo "rclone-mirror: already running" >&2; exit 75; }

timeout 120 rclone listremotes >/dev/null ||
    die "cannot read rclone.conf: keyring locked, entry missing or wrong password"

args=("${dry[@]}" --max-delete "$MAX_DELETE" --log-level INFO
      --backup-dir "${RCLONE_DELETED_DIR%/}/$(date +%F_%H%M%S)")
[[ ! -f $FILTER_FILE ]] || args+=(--filter-from "$FILTER_FILE")
rclone sync "$SRC_DIR" "$RCLONE_DEST" "${args[@]}"
