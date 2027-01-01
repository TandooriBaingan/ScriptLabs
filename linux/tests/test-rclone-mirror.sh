#!/usr/bin/env bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$TESTS_DIR/lib.sh"

SCRIPT="$TESTS_DIR/../bin/rclone-mirror.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

FAKE_HOME="$TMP_DIR/home"
CFG_DIR="$FAKE_HOME/.config/scriptlabs"
STATE_DIR="$FAKE_HOME/.local/state/scriptlabs"
STUBS="$TMP_DIR/stubs"
SRC="$TMP_DIR/src"
RCONF="$TMP_DIR/rclone.conf"
CALL_LOG="$TMP_DIR/rclone.log"
mkdir -p "$CFG_DIR" "$STATE_DIR" "$STUBS" "$SRC"
echo "data" > "$SRC/file.txt"
printf 'RCLONE_ENCRYPT_V0:dummy\n' > "$RCONF"
chmod 600 "$RCONF"

cat > "$STUBS/rclone" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALL_LOG"
exit 0
STUB_EOF
cat > "$STUBS/mountpoint" <<'STUB_EOF'
#!/usr/bin/env bash
[[ "${SIM_MOUNTED:-0}" == "1" ]]
STUB_EOF
chmod +x "$STUBS/rclone" "$STUBS/mountpoint"

write_cfg() {
    cat > "$CFG_DIR/rclone-mirror.conf" <<CFG_EOF
SRC_DIR="$SRC"
RCLONE_DEST="myremote:mirror"
RCLONE_DELETED_DIR="myremote:_deleted/"
RCLONE_CONFIG="$RCONF"
MAX_DELETE=25
${1:-}
CFG_EOF
    chmod "${2:-600}" "$CFG_DIR/rclone-mirror.conf"
}

run_script() {
    HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" XDG_STATE_HOME="$FAKE_HOME/.local/state" \
        PATH="$STUBS:$PATH" CALL_LOG="$CALL_LOG" SIM_MOUNTED="${SIM_MOUNTED:-0}" \
        "$SCRIPT" "$@"
}

assert_ok "help exits 0" "$SCRIPT" --help
assert_fail "bad flag exits non-zero" "$SCRIPT" --bad-flag

write_cfg "" 644
assert_fail "rejects world/group readable config (0644)" run_script -n

write_cfg "" 600
mkdir -p "$TMP_DIR/empty"
sed -i "s|$SRC|$TMP_DIR/empty|" "$CFG_DIR/rclone-mirror.conf"
assert_fail "refuses empty source directory" run_script -n

write_cfg "REFUSE_IF_MOUNTED=\"$TMP_DIR/mnt\"" 600
SIM_MOUNTED=1 assert_fail "refuses when REFUSE_IF_MOUNTED is mounted" run_script -n

: > "$CALL_LOG"
printf -- '- *.tmp\n' > "$CFG_DIR/rclone-filter.txt"
SIM_MOUNTED=0 assert_ok "dry-run succeeds when unmounted" run_script -n
assert_ok "passes --dry-run and --max-delete 25" grep -q '^sync .* --dry-run --max-delete 25 ' "$CALL_LOG"
assert_ok "strips trailing slash from RCLONE_DELETED_DIR" bash -c "grep -q 'myremote:_deleted/[0-9]' '$CALL_LOG' && ! grep -q 'myremote:_deleted//' '$CALL_LOG'"
assert_ok "passes --filter-from when filter file exists" grep -q -- "--filter-from $CFG_DIR/rclone-filter.txt" "$CALL_LOG"
assert_ok "calls listremotes preflight" grep -q '^listremotes$' "$CALL_LOG"

print_results
