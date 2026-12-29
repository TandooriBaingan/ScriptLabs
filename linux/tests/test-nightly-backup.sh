#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/bin/nightly-backup.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

pass=0
fail=0

assert_ok() {
    local label="$1"
    shift
    if "$@"; then
        printf 'PASS: %s\n' "$label"
        pass=$((pass + 1))
    else
        printf 'FAIL: %s\n' "$label" >&2
        fail=$((fail + 1))
    fi
}

assert_fail() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        printf 'FAIL: %s (expected non-zero exit)\n' "$label" >&2
        fail=$((fail + 1))
    else
        printf 'PASS: %s\n' "$label"
        pass=$((pass + 1))
    fi
}

assert_not_grep_str() {
    local label="$1"
    local pattern="$2"
    local text="$3"
    if grep -q "$pattern" <<<"$text"; then
        printf 'FAIL: %s (unexpected match for %s)\n' "$label" "$pattern" >&2
        fail=$((fail + 1))
    else
        printf 'PASS: %s\n' "$label"
        pass=$((pass + 1))
    fi
}

assert_not_grep_file() {
    local label="$1"
    local pattern="$2"
    local file="$3"
    if grep -q "$pattern" "$file"; then
        printf 'FAIL: %s (unexpected match for %s)\n' "$label" "$pattern" >&2
        fail=$((fail + 1))
    else
        printf 'PASS: %s\n' "$label"
        pass=$((pass + 1))
    fi
}

FAKE_HOME="$TMP_DIR/home"
STUB_BIN="$TMP_DIR/stub-bin"
STATE_DIR="$FAKE_HOME/.local/state/scriptlabs"
VAULT_DIR="$FAKE_HOME/VaultCipher"
SRC_DATA="$FAKE_HOME/PersonalData"
STUB_CALLS="$TMP_DIR/stub-calls.log"
CWD_GLOB_DIR="$TMP_DIR/cwd-glob"

mkdir -p "$FAKE_HOME/.config/rclone" "$FAKE_HOME/.config/restic" "$FAKE_HOME/.config/scriptlabs" \
    "$STUB_BIN" "$VAULT_DIR" "$SRC_DATA" "$CWD_GLOB_DIR"
printf 'ciphertext-chunk\n' > "$VAULT_DIR/masterkey.cryptomator"
printf 'important data\n' > "$SRC_DATA/doc.txt"
printf 'trap glob\n' > "$CWD_GLOB_DIR/should_not_expand.tmp"

# Create stub commands and link required system binaries
for cmd in bash dirname readlink stat date mkdir tee tail cat rm cp flock id mktemp mv sleep chmod ln; do
    ln -sf "$(command -v "$cmd")" "$STUB_BIN/$cmd"
done

cat > "$STUB_BIN/rclone" <<EOF
#!/usr/bin/env bash
printf 'rclone %s\n' "\$*" >> "$STUB_CALLS"
if [[ "\${STUB_RCLONE_FAIL:-0}" == "1" ]]; then
    echo "stub rclone upload error" >&2
    exit 1
fi
echo "stub rclone ok: \$*"
EOF
cat > "$STUB_BIN/restic" <<EOF
#!/usr/bin/env bash
printf 'restic %s\n' "\$*" >> "$STUB_CALLS"
echo "stub restic ok: \$*"
EOF
cat > "$STUB_BIN/notify-send" <<EOF
#!/usr/bin/env bash
printf 'notify-send %s\n' "\$*" >> "$STUB_CALLS"
if [[ "\${STUB_NOTIFY_FAIL:-0}" == "1" ]]; then
    exit 1
fi
EOF
cat > "$STUB_BIN/curl" <<EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$STUB_CALLS"
if [[ "\${STUB_CURL_FAIL:-0}" == "1" ]]; then
    exit 7
fi
EOF
chmod +x "$STUB_BIN/rclone" "$STUB_BIN/restic" "$STUB_BIN/notify-send" "$STUB_BIN/curl"

CFG="$FAKE_HOME/.config/scriptlabs/nightly-backup.conf"
RCLONE_CRED="$FAKE_HOME/.config/rclone/rclone.conf"
RESTIC_PW="$FAKE_HOME/.config/restic/password"

write_base_cfg() {
    cat > "$CFG" <<EOF
RCLONE_CONF=$RCLONE_CRED
RESTIC_PASSWORD_FILE=$RESTIC_PW
CRYPTOMATOR_VAULT_DIR="~/VaultCipher" # quoted + tilde + comment
RCLONE_CRYPTOMATOR_DEST=stubremote:CM-Vault
RCLONE_DELETED_DIR=stubremote:_deleted
MAX_DELETE=50 # inline comment
RESTIC_REPO='rclone:stubremote:restic-repo'
BACKUP_PATHS=$SRC_DATA
EXCLUDES=*.tmp
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6
LOG_FILE=$STATE_DIR/nightly-backup.log
STATUS_FILE=$STATE_DIR/nightly-backup.status
NOTIFY_ON_FAILURE=1
NETWORK_WAIT_SECS=2
NETWORK_CHECK_URL=https://www.googleapis.com
EOF
    chmod 600 "$CFG"
}

write_base_cfg
printf 'fake-restic-pass\n' > "$RESTIC_PW"
chmod 600 "$RESTIC_PW"

# 1. Refuses to run if rclone.conf is missing, and logs/notifies failure
missing_out="$(HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" 2>&1 || true)"
assert_ok "missing rclone.conf prints clear error" grep -q 'Missing rclone credentials' <<<"$missing_out"
assert_ok "missing rclone.conf records FAILED status via ERR trap" grep -q '^STATUS=FAILED$' "$STATE_DIR/nightly-backup.status"
rm -f "$STATE_DIR/nightly-backup.log" "$STATE_DIR/nightly-backup.status"
assert_fail "missing rclone.conf exits non-zero" env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT"
rm -f "$STATE_DIR/nightly-backup.log" "$STATE_DIR/nightly-backup.status"

# 2. Refuses world-readable (644) and setgid (2600) rclone.conf, and records FAILED status
printf '[stubremote]\ntype = drive\n' > "$RCLONE_CRED"
chmod 644 "$RCLONE_CRED"
: > "$STUB_CALLS"
perm_out="$(HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" 2>&1 || true)"
assert_ok "world-readable rclone.conf prints insecure permissions error" grep -q 'insecure permissions' <<<"$perm_out"
assert_ok "world-readable rclone.conf records FAILED status" grep -q '^STATUS=FAILED$' "$STATE_DIR/nightly-backup.status"
assert_ok "world-readable rclone.conf triggers notify-send" grep -q '^notify-send .*Nightly Backup Failed' "$STUB_CALLS"

chmod 2600 "$RCLONE_CRED"
assert_fail "setgid (2600) rclone.conf exits non-zero" env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT"
rm -f "$STATE_DIR/nightly-backup.log" "$STATE_DIR/nightly-backup.status"

# 2b. Allows symlinked rclone.conf when target has 0600 permissions
chmod 600 "$RCLONE_CRED"
mv "$RCLONE_CRED" "$TMP_DIR/real-rclone.conf"
ln -s "$TMP_DIR/real-rclone.conf" "$RCLONE_CRED"
assert_ok "symlinked rclone.conf with 600 target passes dry-run" \
    env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" --dry-run >/dev/null

# 2c. Config file permission & numeric validation checks
chmod 664 "$CFG"
assert_fail "group-writable config file is refused" env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" --dry-run
chmod 600 "$CFG"

sed 's/^MAX_DELETE=.*/MAX_DELETE=notanumber/' "$CFG" > "$CFG.bad"
chmod 600 "$CFG.bad"
assert_fail "non-numeric MAX_DELETE is refused" env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" -c "$CFG.bad" --dry-run
rm -f "$CFG.bad"

# 3. Dry run lists planned uploads, prevents globbing in EXCLUDES, expands quoted tilde, and writes no log or status file
dry_out="$(cd "$CWD_GLOB_DIR" && HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" --dry-run 2>&1)"
assert_ok "dry-run invokes rclone with --dry-run" grep -q 'rclone sync .* --dry-run' <<<"$dry_out"
assert_ok "dry-run invokes restic with --dry-run" grep -q 'restic -r .* backup --dry-run' <<<"$dry_out"
assert_ok "quoted tilde expands to FAKE_HOME" grep -q "$VAULT_DIR" <<<"$dry_out"
assert_ok "EXCLUDES wildcard is not glob-expanded in cwd" grep -q -- '--exclude \*.tmp' <<<"$dry_out"
assert_not_grep_str "EXCLUDES did not expand to should_not_expand.tmp" "should_not_expand.tmp" "$dry_out"
assert_ok "dry-run writes no log file" test ! -e "$STATE_DIR/nightly-backup.log"
assert_ok "dry-run writes no status file" test ! -e "$STATE_DIR/nightly-backup.status"

# 4. Normal run writes log, writes SUCCESS status, and status subcommand shows it
: > "$STUB_CALLS"
run_out="$(HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" 2>&1)"
assert_ok "normal run logs completion" grep -q 'Nightly backup finished successfully' <<<"$run_out"
assert_ok "log file written" test -s "$STATE_DIR/nightly-backup.log"
assert_ok "status file records SUCCESS" grep -q '^STATUS=SUCCESS$' "$STATE_DIR/nightly-backup.status"
assert_ok "rclone sync called without --dry-run" grep -q '^rclone sync ' "$STUB_CALLS"
assert_ok "restic forget --prune called with retention" grep -q '^restic -r .* forget --prune --keep-daily 7' "$STUB_CALLS"

status_out="$(HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" status 2>&1)"
assert_ok "status command shows SUCCESS" grep -q 'STATUS=SUCCESS' <<<"$status_out"
assert_ok "status command shows recent log" grep -q 'Nightly backup finished successfully' <<<"$status_out"

# 4b. Overlapping run is skipped cleanly via flock
mkdir -p "$TMP_DIR/rt"
: > "$STUB_CALLS"
(
    flock -x 9
    sleep 2
) 9>"$TMP_DIR/rt/nightly-backup.lock" &
locker_pid=$!
sleep 0.2
overlap_out="$(HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" 2>&1)"
wait "$locker_pid" || true
assert_ok "overlapping run prints flock skip warning" grep -q 'Another nightly-backup instance is already running' <<<"$overlap_out"
assert_not_grep_file "overlapping run did not invoke rclone" "^rclone " "$STUB_CALLS"

# 5. Failed upload reports error, sends desktop notification, logs failure, and records FAILED status
: > "$STUB_CALLS"
assert_fail "failed upload exits non-zero" \
    env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" STUB_RCLONE_FAIL=1 "$SCRIPT"
assert_ok "status file records FAILED" grep -q '^STATUS=FAILED$' "$STATE_DIR/nightly-backup.status"
assert_ok "log file records ERROR" grep -q 'ERROR: Failed during: rclone Cryptomator sync' "$STATE_DIR/nightly-backup.log"
assert_ok "notify-send called on failure" grep -q '^notify-send .*Nightly Backup Failed' "$STUB_CALLS"

# 5b. Failed notify-send logs a warning instead of silent drop
assert_fail "failed upload with broken notify-send exits non-zero" \
    env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" STUB_RCLONE_FAIL=1 STUB_NOTIFY_FAIL=1 "$SCRIPT"
assert_ok "notify-send failure logs warning to LOG_FILE" grep -q 'WARN: notify-send failed' "$STATE_DIR/nightly-backup.log"

# 6. Network unreachable timeout fails cleanly and records FAILED status
assert_fail "unreachable network times out and exits non-zero" \
    env HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" STUB_CURL_FAIL=1 "$SCRIPT"
assert_ok "network timeout recorded in log" grep -q 'ERROR: Failed during: waiting for network connectivity' "$STATE_DIR/nightly-backup.log"

fail_status="$(HOME="$FAKE_HOME" XDG_RUNTIME_DIR="$TMP_DIR/rt" PATH="$STUB_BIN" "$SCRIPT" status 2>&1)"
assert_ok "status command shows FAILED after error" grep -q 'STATUS=FAILED' <<<"$fail_status"

printf '\nResults: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
