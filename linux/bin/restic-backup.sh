#!/usr/bin/env bash
# restic-backup [-n|--dry-run] [-h|--help]
# Back up the paths in include.txt, apply retention, check the repository weekly.
# Config: ~/.config/scriptlabs/restic-backup.conf   Exit: 3 incomplete, 75 busy
set -euo pipefail
umask 077

die()     { echo "restic-backup: $*" >&2; exit 1; }
need()    { command -v "$1" >/dev/null || die "'$1' not found, install package: $2"; }
private() { [[ -f $1 && -O $1 && $(stat -Lc %a "$1") == [46]00 ]] || die "$1 must exist, be yours and be chmod 600 or 400"; }
# Drop comments, blank lines, stray spaces and CR; expand a leading ~/
clean()   { sed -e 's/^[[:space:]]*//; s/[[:space:]]*$//' -e '/^#/d; /^$/d' -e "s|^~/|$HOME/|" "$1"; }

case "$#:${1-}" in
    0:)               dry=() ;;
    1:-n|1:--dry-run) dry=(--dry-run) ;;
    1:-h|1:--help)    sed -n '2,4s/^# //p' "$0"; exit 0 ;;
    *)                echo "restic-backup: bad arguments, see --help" >&2; exit 2 ;;
esac
(( EUID )) || die "do not run as root"
need restic restic
need flock util-linux

dir=${XDG_CONFIG_HOME:-$HOME/.config}/scriptlabs
state=${XDG_STATE_HOME:-$HOME/.local/state}/scriptlabs
conf=$dir/restic-backup.conf
private "$conf"
INCLUDE_FILE=$dir/include.txt EXCLUDE_FILE=$dir/exclude.txt
TAG=nightly KEEP_DAILY=7 KEEP_WEEKLY=4 KEEP_MONTHLY=6 CHECK_EVERY_DAYS=7
set -a          # export RESTIC_* and RCLONE_* to the tools
# shellcheck disable=SC1090
source <(tr -d '\r' < "$conf")
set +a
export RCLONE_ASK_PASSWORD=false

for v in KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY CHECK_EVERY_DAYS; do
    [[ ${!v} =~ ^[0-9]+$ ]] || die "$v must be a whole number"
done
[[ -n ${RESTIC_REPOSITORY-} ]] || die "set RESTIC_REPOSITORY in $conf"
[[ -n ${RESTIC_PASSWORD_COMMAND-}${RESTIC_PASSWORD_FILE-} ]] || die "set RESTIC_PASSWORD_COMMAND or RESTIC_PASSWORD_FILE"
[[ -z ${RESTIC_PASSWORD_FILE-} ]] || private "$RESTIC_PASSWORD_FILE"
[[ ${RESTIC_PASSWORD_COMMAND-}${RCLONE_PASSWORD_COMMAND-} != *secret-tool* ]] ||
    need secret-tool "libsecret (Arch) or libsecret-tools (Mint, Zorin)"
if [[ $RESTIC_REPOSITORY == rclone:* ]]; then
    need rclone rclone
    private "${RCLONE_CONFIG:-$HOME/.config/rclone/rclone.conf}"
fi

[[ -r $INCLUDE_FILE ]] || die "cannot read $INCLUDE_FILE"
mapfile -t wanted < <(clean "$INCLUDE_FILE")
paths=() missing=0
for p in "${wanted[@]}"; do
    if [[ -e $p ]]; then paths+=("$p"); else echo "restic-backup: not found: $p" >&2; missing=1; fi
done
(( ${#paths[@]} )) || die "nothing to back up, check $INCLUDE_FILE"

lockdir=/run/user/$UID          # fixed path: survives an editor replacing the config
[[ -d $lockdir ]] || { lockdir=$state; mkdir -p "$state"; }
exec 9>"$lockdir/scriptlabs-restic-backup.lock"
flock -n 9 || { echo "restic-backup: already running" >&2; exit 75; }

timeout 120 restic --no-lock cat config >/dev/null ||
    die "cannot open the repository: keyring locked or entry missing, wrong password, no network, or not initialised"
(( ${#dry[@]} )) || restic unlock       # removes stale locks only

args=("${dry[@]}" --tag "$TAG" --exclude-caches --exclude-if-present .nobackup --one-file-system)
if [[ -f $EXCLUDE_FILE ]]; then
    mapfile -t excludes < <(clean "$EXCLUDE_FILE")
    for p in "${excludes[@]}"; do args+=(--exclude "$p"); done
fi
restic backup "${args[@]}" "${paths[@]}"    # exit 3 stops the script here: no prune
(( ! missing )) || exit 3

restic forget "${dry[@]}" --prune --tag "$TAG" --group-by host,tags \
    --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY"

(( ! ${#dry[@]} )) || exit 0
mkdir -p "$state"
if (( CHECK_EVERY_DAYS )) && [[ -z $(find "$state/last-check" -mtime "-$CHECK_EVERY_DAYS" 2>/dev/null) ]]; then
    restic check --read-data-subset=2%
    touch "$state/last-check"
fi
