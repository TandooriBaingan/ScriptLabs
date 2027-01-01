#!/usr/bin/env bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$TESTS_DIR/lib.sh"

SCRIPT="$TESTS_DIR/../bin/restic-backup.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

FAKE_HOME="$TMP_DIR/home"
CFG_DIR="$FAKE_HOME/.config/scriptlabs"
STATE_DIR="$FAKE_HOME/.local/state/scriptlabs"
STUBS="$TMP_DIR/stubs"
PW="$TMP_DIR/restic.pw"
RCONF="$TMP_DIR/rclone.conf"
CALL_LOG="$TMP_DIR/restic.log"
mkdir -p "$CFG_DIR" "$STATE_DIR" "$STUBS" "$FAKE_HOME/Docs"
echo "dummy" > "$PW" && chmod 600 "$PW"
printf 'RCLONE_ENCRYPT_V0:dummy\n' > "$RCONF" && chmod 600 "$RCONF"

cat > "$STUBS/restic" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALL_LOG"
if [[ "${1:-}" == "backup" ]]; then exit "${SIM_BACKUP_RC:-0}"; fi
exit 0
STUB_EOF
cat > "$STUBS/rclone" <<'STUB_EOF'
#!/usr/bin/env bash
exit 0
STUB_EOF
chmod +x "$STUBS/restic" "$STUBS/rclone"

write_cfg() {
    cat > "$CFG_DIR/restic-backup.conf" <<CFG_EOF
RESTIC_REPOSITORY="rclone:myremote:repo"
RESTIC_PASSWORD_FILE="$PW"
RCLONE_CONFIG="$RCONF"
TAG="nightly"
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6
CHECK_EVERY_DAYS=${1:-7}
CFG_EOF
    chmod "${2:-600}" "$CFG_DIR/restic-backup.conf"
}

run_script() {
    HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" XDG_STATE_HOME="$FAKE_HOME/.local/state" \
        PATH="$STUBS:$PATH" CALL_LOG="$CALL_LOG" SIM_BACKUP_RC="${SIM_BACKUP_RC:-0}" \
        "$SCRIPT" "$@"
}

assert_ok "help exits 0" "$SCRIPT" --help
assert_fail "bad flag exits non-zero" "$SCRIPT" --bad-flag

write_cfg 7 644
assert_fail "rejects insecure config (0644)" run_script -n

write_cfg 7 600
chmod 644 "$PW"
# shellcheck disable=SC2088
printf '~/Docs\n' > "$CFG_DIR/include.txt"
assert_fail "rejects insecure RESTIC_PASSWORD_FILE (0644)" run_script -n
chmod 600 "$PW"

chmod 644 "$RCONF"
assert_fail "rejects insecure rclone.conf (0644)" run_script -n
chmod 600 "$RCONF"

: > "$CALL_LOG"
# shellcheck disable=SC2088
printf '  ~/Docs  \r\n# comment\r\n\r\n' > "$CFG_DIR/include.txt"
# shellcheck disable=SC2088
printf '~/Docs/skip\r\n*.tmp\r\n' > "$CFG_DIR/exclude.txt"
assert_ok "dry-run succeeds" run_script -n
assert_ok "dry-run skips restic unlock" bash -c "! grep -q '^unlock$' '$CALL_LOG'"
assert_ok "dry-run passes --dry-run and expands ~/" grep -q -- "backup --dry-run .* --exclude $FAKE_HOME/Docs/skip --exclude \*.tmp $FAKE_HOME/Docs" "$CALL_LOG"
assert_ok "forget uses --group-by host,tags" grep -q -- 'forget --dry-run --prune --tag nightly --group-by host,tags' "$CALL_LOG"
assert_ok "dry-run skips restic check" bash -c "! grep -q '^check ' '$CALL_LOG'"

# Missing include path -> backs up existing, skips forget, exits 3
: > "$CALL_LOG"
# shellcheck disable=SC2088
printf '~/Docs\n~/MissingDir\n' > "$CFG_DIR/include.txt"
rc=0
run_script >/dev/null 2>&1 || rc=$?
assert_ok "missing path exits 3" test "$rc" -eq 3
assert_ok "missing path still runs backup" grep -q '^backup ' "$CALL_LOG"
assert_ok "missing path skips forget --prune" bash -c "! grep -q '^forget ' '$CALL_LOG'"

# restic backup exit 3 -> skips forget, exits 3
: > "$CALL_LOG"
# shellcheck disable=SC2088
printf '~/Docs\n' > "$CFG_DIR/include.txt"
rc=0
SIM_BACKUP_RC=3 run_script >/dev/null 2>&1 || rc=$?
assert_ok "restic exit 3 propagated" test "$rc" -eq 3
assert_ok "restic exit 3 skips forget --prune" bash -c "! grep -q '^forget ' '$CALL_LOG'"

# CHECK_EVERY_DAYS=0 skips check cleanly
: > "$CALL_LOG"
write_cfg 0 600
assert_ok "run succeeds with CHECK_EVERY_DAYS=0" run_script
assert_ok "runs restic unlock on real run" grep -q '^unlock$' "$CALL_LOG"
assert_ok "CHECK_EVERY_DAYS=0 skips check" bash -c "! grep -q '^check ' '$CALL_LOG'"

# CHECK_EVERY_DAYS=7 runs check when no stamp exists
: > "$CALL_LOG"
rm -f "$STATE_DIR/last-check"
write_cfg 7 600
assert_ok "run succeeds with CHECK_EVERY_DAYS=7" run_script
assert_ok "runs weekly restic check" grep -q '^check --read-data-subset=2%$' "$CALL_LOG"
assert_ok "writes last-check stamp" test -e "$STATE_DIR/last-check"

print_results
