#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/bin/standard-folders.sh"

TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT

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

# 1. Empty/missing target: dry-run makes zero changes, --apply creates links + XDG user-dirs
H1="$TMP_DIR/home1"
mkdir -p "$H1/.config" "$H1/Media/Pictures" "$H1/Media/Videos" "$H1/Media/Music" "$H1/Pictures"
CFG1="$TMP_DIR/std1.conf"
cat > "$CFG1" <<EOF
XDG:PICTURES:Pictures=~/Media/Pictures
XDG:VIDEOS:Videos=~/Media/Videos
XDG:MUSIC:Music=~/Media/Music
EOF

dry_out="$(HOME="$H1" XDG_CONFIG_HOME="$H1/.config" "$SCRIPT" --config "$CFG1" 2>&1)"
assert_ok "default mode is dry-run" grep -q '^\[dry-run\]' <<<"$dry_out"
assert_ok "dry-run leaves empty ~/Pictures as real dir" test -d "$H1/Pictures" -a ! -L "$H1/Pictures"
assert_ok "dry-run does not create ~/Videos" test ! -e "$H1/Videos"

apply_out="$(HOME="$H1" XDG_CONFIG_HOME="$H1/.config" "$SCRIPT" --apply --config "$CFG1" 2>&1)"
assert_ok "apply replaces empty ~/Pictures with symlink" test -L "$H1/Pictures"
assert_ok "apply creates ~/Videos symlink" test -L "$H1/Videos"
assert_ok "apply creates ~/Music symlink" test -L "$H1/Music"
assert_ok "XDG PICTURES points to ~/Media/Pictures" \
    test "$(HOME="$H1" XDG_CONFIG_HOME="$H1/.config" xdg-user-dir PICTURES)" = "$H1/Media/Pictures"
assert_ok "apply logs completion" grep -q 'processed cleanly' <<<"$apply_out"

# Idempotent second run
idem_out="$(HOME="$H1" XDG_CONFIG_HOME="$H1/.config" "$SCRIPT" --apply --config "$CFG1" 2>&1)"
assert_ok "second run reports already linked" grep -q 'Already linked' <<<"$idem_out"
assert_ok "second run reports XDG already points" grep -q 'already points to' <<<"$idem_out"

# 2. Existing symlink pointing elsewhere is reported and never replaced
H2="$TMP_DIR/home2"
mkdir -p "$H2/.config" "$H2/Media/Pictures" "$H2/OtherPlace"
ln -s "$H2/OtherPlace" "$H2/Pictures"
CFG2="$TMP_DIR/std2.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG2"
wrong_out="$(HOME="$H2" XDG_CONFIG_HOME="$H2/.config" "$SCRIPT" --apply --config "$CFG2" 2>&1 || true)"
assert_fail "wrong existing symlink exits non-zero" \
    env HOME="$H2" XDG_CONFIG_HOME="$H2/.config" "$SCRIPT" --apply --config "$CFG2"
assert_ok "wrong existing symlink error explains refusal" grep -q 'Refusing to replace automatically' <<<"$wrong_out"
assert_ok "wrong existing symlink target untouched" test "$(readlink "$H2/Pictures")" = "$H2/OtherPlace"

# 3. Non-empty target refused by default; merge succeeds with verification
H3="$TMP_DIR/home3"
mkdir -p "$H3/.config" "$H3/Media/Pictures" "$H3/Pictures/sub"
printf 'photo-data-123\n' > "$H3/Pictures/sub/pic.jpg"
CFG3="$TMP_DIR/std3.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG3"

refuse_out="$(HOME="$H3" XDG_CONFIG_HOME="$H3/.config" "$SCRIPT" --apply --config "$CFG3" 2>&1 || true)"
assert_fail "non-empty folder refused without --merge" \
    env HOME="$H3" XDG_CONFIG_HOME="$H3/.config" "$SCRIPT" --apply --config "$CFG3"
assert_ok "refusal message explains --merge" grep -q -- '--merge' <<<"$refuse_out"
assert_ok "non-empty folder preserved untouched" test -f "$H3/Pictures/sub/pic.jpg" -a ! -L "$H3/Pictures"

merge_out="$(HOME="$H3" XDG_CONFIG_HOME="$H3/.config" "$SCRIPT" --apply --merge --config "$CFG3" 2>&1)"
assert_ok "merge reports verified" grep -q 'Merged, verified, and symlinked' <<<"$merge_out"
assert_ok "merged folder became symlink" test -L "$H3/Pictures"
assert_ok "merged file exists in Media target" test -f "$H3/Media/Pictures/sub/pic.jpg"
assert_ok "merged file matches content" grep -q 'photo-data-123' "$H3/Media/Pictures/sub/pic.jpg"

# 4. Merge verification failure aborts delete (stubbed sha256sum mismatch on target)
H4="$TMP_DIR/home4"
mkdir -p "$H4/.config" "$H4/Media/Pictures" "$H4/Pictures"
printf 'precious-photo\n' > "$H4/Pictures/keep.jpg"
CFG4="$TMP_DIR/std4.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG4"

BAD_BIN="$TMP_DIR/bad-sha-bin"
mkdir -p "$BAD_BIN"
for cmd in bash dirname basename readlink realpath find sort mkdir rmdir rm cp mv ln cat grep awk mktemp date chmod xargs xdg-user-dir xdg-user-dirs-update; do
    ln -sf "$(command -v "$cmd")" "$BAD_BIN/$cmd"
done
# Stub sha256sum to return different 64-hex hashes for target path to simulate corruption
cat > "$BAD_BIN/sha256sum" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == *"/Media/Pictures/"* ]]; then
    printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$1"
else
    printf '1111111111111111111111111111111111111111111111111111111111111111  %s\n' "$1"
fi
EOF
chmod +x "$BAD_BIN/sha256sum"

fail_merge_out="$(HOME="$H4" XDG_CONFIG_HOME="$H4/.config" PATH="$BAD_BIN" "$SCRIPT" --apply --merge --config "$CFG4" 2>&1 || true)"
assert_fail "verification failure exits non-zero" \
    env HOME="$H4" XDG_CONFIG_HOME="$H4/.config" PATH="$BAD_BIN" "$SCRIPT" --apply --merge --config "$CFG4"
assert_ok "verification failure logs checksum mismatch" grep -q 'checksum mismatch' <<<"$fail_merge_out"
assert_ok "verification failure aborts delete of source folder" \
    test -d "$H4/Pictures" -a ! -L "$H4/Pictures" -a -f "$H4/Pictures/keep.jpg"

# 5. Pre-existing user-dirs.dirs entry is not masked after symlink creation and gets backed up
H5="$TMP_DIR/home5"
mkdir -p "$H5/.config" "$H5/Media/Pictures" "$H5/Pictures"
printf 'XDG_PICTURES_DIR="$%s/Pictures"\n' 'HOME' > "$H5/.config/user-dirs.dirs"
CFG5="$TMP_DIR/std5.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG5"

xdg_mask_out="$(HOME="$H5" XDG_CONFIG_HOME="$H5/.config" "$SCRIPT" --apply --config "$CFG5" 2>&1)"
assert_ok "pre-existing user-dirs.dirs updated despite symlink" \
    test "$(HOME="$H5" XDG_CONFIG_HOME="$H5/.config" xdg-user-dir PICTURES)" = "$H5/Media/Pictures"
assert_ok "pre-existing user-dirs.dirs backed up before update" \
    test -n "$(find "$H5/.config" -maxdepth 1 -name 'user-dirs.dirs.bak.*' -print -quit)"
assert_ok "update_xdg_dir logs updated target" grep -q "Updated XDG PICTURES -> $H5/Media/Pictures" <<<"$xdg_mask_out"

# 6. Hidden dotfiles, leading-dash filenames, and target root permission preservation
H6="$TMP_DIR/home6"
mkdir -p "$H6/.config" "$H6/Media/Pictures" "$H6/Pictures/.secret_dir"
chmod 700 "$H6/Media/Pictures"
chmod 755 "$H6/Pictures"
printf 'dotfile\n' > "$H6/Pictures/.hidden"
printf 'secret\n' > "$H6/Pictures/.secret_dir/item"
printf 'dashfile\n' > "$H6/Pictures/-odd name.txt"
CFG6="$TMP_DIR/std6.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG6"

HOME="$H6" XDG_CONFIG_HOME="$H6/.config" "$SCRIPT" --apply --merge --config "$CFG6" >/dev/null 2>&1
assert_ok "hidden dotfile merged" test -f "$H6/Media/Pictures/.hidden"
assert_ok "hidden dotdir file merged" test -f "$H6/Media/Pictures/.secret_dir/item"
assert_ok "leading-dash filename merged" test -f "$H6/Media/Pictures/-odd name.txt"
assert_ok "target root permissions preserved (700)" \
    test "$(stat -c '%a' "$H6/Media/Pictures")" = "700"

# 7. Destination file/dir symlink traps are rejected and staging restored
H7="$TMP_DIR/home7"
mkdir -p "$H7/.config" "$H7/Media/Pictures" "$H7/Pictures/trapdir" "$H7/Outside"
printf 'evil\n' > "$H7/Pictures/trapdir/evil.txt"
ln -s "$H7/Outside" "$H7/Media/Pictures/trapdir"
CFG7="$TMP_DIR/std7.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG7"

trap_dir_out="$(HOME="$H7" XDG_CONFIG_HOME="$H7/.config" "$SCRIPT" --apply --merge --config "$CFG7" 2>&1 || true)"
assert_fail "destination dir symlink trap exits non-zero" \
    env HOME="$H7" XDG_CONFIG_HOME="$H7/.config" "$SCRIPT" --apply --merge --config "$CFG7"
assert_ok "destination dir symlink trap logs refusal" grep -q 'is a symlink; refusing to follow' <<<"$trap_dir_out"
assert_ok "destination dir symlink trap restores source folder" test -f "$H7/Pictures/trapdir/evil.txt" -a ! -L "$H7/Pictures"
assert_ok "destination dir symlink trap does not write outside target" test ! -e "$H7/Outside/evil.txt"

H7B="$TMP_DIR/home7b"
mkdir -p "$H7B/.config" "$H7B/Media/Pictures" "$H7B/Pictures" "$H7B/Outside"
printf 'payload\n' > "$H7B/Pictures/trapfile"
printf 'victim\n' > "$H7B/Outside/victim"
ln -s "$H7B/Outside/victim" "$H7B/Media/Pictures/trapfile"
CFG7B="$TMP_DIR/std7b.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG7B"

trap_file_out="$(HOME="$H7B" XDG_CONFIG_HOME="$H7B/.config" "$SCRIPT" --apply --merge --config "$CFG7B" 2>&1 || true)"
assert_fail "destination file symlink trap exits non-zero" \
    env HOME="$H7B" XDG_CONFIG_HOME="$H7B/.config" "$SCRIPT" --apply --merge --config "$CFG7B"
assert_ok "destination file symlink trap logs refusal" grep -q 'is a symlink; refusing to follow' <<<"$trap_file_out"
assert_ok "destination file symlink trap restores source folder" test -f "$H7B/Pictures/trapfile" -a ! -L "$H7B/Pictures"

# 8. Escaping and chained relative symlinks rejected; valid internal relative symlink preserved
H8="$TMP_DIR/home8"
mkdir -p "$H8/.config" "$H8/Media/Pictures" "$H8/Pictures" "$H8/Outside"
printf 'x\n' > "$H8/Outside/secret"
ln -s "../Outside/secret" "$H8/Pictures/escape"
CFG8="$TMP_DIR/std8.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG8"

esc_out="$(HOME="$H8" XDG_CONFIG_HOME="$H8/.config" "$SCRIPT" --apply --merge --config "$CFG8" 2>&1 || true)"
assert_fail "escaping relative symlink exits non-zero" \
    env HOME="$H8" XDG_CONFIG_HOME="$H8/.config" "$SCRIPT" --apply --merge --config "$CFG8"
assert_ok "escaping relative symlink logs escape conflict" grep -q 'escapes source folder' <<<"$esc_out"
assert_ok "escaping relative symlink restores source folder" test -L "$H8/Pictures/escape" -a ! -L "$H8/Pictures"

H8B="$TMP_DIR/home8b"
mkdir -p "$H8B/.config" "$H8B/Media/Pictures" "$H8B/Pictures/sub" "$H8B/Outside"
ln -s ".." "$H8B/Pictures/sub/l1"
ln -s "l1/../../Outside" "$H8B/Pictures/sub/l2"
CFG8B="$TMP_DIR/std8b.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG8B"

chain_out="$(HOME="$H8B" XDG_CONFIG_HOME="$H8B/.config" "$SCRIPT" --apply --merge --config "$CFG8B" 2>&1 || true)"
assert_fail "chained escaping relative symlink exits non-zero" \
    env HOME="$H8B" XDG_CONFIG_HOME="$H8B/.config" "$SCRIPT" --apply --merge --config "$CFG8B"
assert_ok "chained escaping relative symlink logs error" grep -q 'chained relative symlink' <<<"$chain_out"
assert_ok "chained escaping relative symlink restores source folder" test -L "$H8B/Pictures/sub/l2" -a ! -L "$H8B/Pictures"

H8C="$TMP_DIR/home8c"
mkdir -p "$H8C/.config" "$H8C/Media/Pictures" "$H8C/Pictures/sub"
printf 'ok\n' > "$H8C/Pictures/sub/ok.txt"
ln -s "sub/ok.txt" "$H8C/Pictures/good_link"
CFG8C="$TMP_DIR/std8c.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG8C"

good_link_out="$(HOME="$H8C" XDG_CONFIG_HOME="$H8C/.config" "$SCRIPT" --apply --merge --config "$CFG8C" 2>&1)"
assert_ok "valid internal relative symlink merge succeeds" \
    grep -q 'Merged, verified, and symlinked' <<<"$good_link_out"
assert_ok "valid internal relative symlink preserved" \
    test "$(readlink "$H8C/Media/Pictures/good_link")" = "sub/ok.txt"

# 9. FIFO special files are rejected safely
H9="$TMP_DIR/home9"
mkdir -p "$H9/.config" "$H9/Media/Pictures" "$H9/Pictures"
mkfifo "$H9/Pictures/mypipe"
CFG9="$TMP_DIR/std9.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG9"

fifo_out="$(HOME="$H9" XDG_CONFIG_HOME="$H9/.config" "$SCRIPT" --apply --merge --config "$CFG9" 2>&1 || true)"
assert_fail "FIFO special file exits non-zero" \
    env HOME="$H9" XDG_CONFIG_HOME="$H9/.config" "$SCRIPT" --apply --merge --config "$CFG9"
assert_ok "FIFO special file logs unsupported error" grep -q 'unsupported special file' <<<"$fifo_out"
assert_ok "FIFO special file restores source folder" test -p "$H9/Pictures/mypipe" -a ! -L "$H9/Pictures"

# 10. Overlapping, root, and $HOME paths are rejected
H10="$TMP_DIR/home10"
mkdir -p "$H10/.config" "$H10/Pictures/sub"
CFG10A="$TMP_DIR/std10a.conf"
printf 'XDG:PICTURES:Pictures=~/Pictures/sub\n' > "$CFG10A"
assert_fail "nested target inside local path rejected" \
    env HOME="$H10" XDG_CONFIG_HOME="$H10/.config" "$SCRIPT" --apply --config "$CFG10A"

CFG10B="$TMP_DIR/std10b.conf"
printf 'LINK:Pictures/sub=~/Pictures\n' > "$CFG10B"
assert_fail "nested local path inside target rejected" \
    env HOME="$H10" XDG_CONFIG_HOME="$H10/.config" "$SCRIPT" --apply --config "$CFG10B"

CFG10C="$TMP_DIR/std10c.conf"
printf 'LINK:foo=/\n' > "$CFG10C"
assert_fail "root target rejected in config" \
    env HOME="$H10" XDG_CONFIG_HOME="$H10/.config" "$SCRIPT" --apply --config "$CFG10C"

CFG10D="$TMP_DIR/std10d.conf"
printf 'LINK:foo=~\n' > "$CFG10D"
assert_fail "HOME target rejected by assert_disjoint_paths" \
    env HOME="$H10" XDG_CONFIG_HOME="$H10/.config" "$SCRIPT" --apply --config "$CFG10D"

# 11. Unreadable subdirectories fail traversal and restore source folder
H11="$TMP_DIR/home11"
mkdir -p "$H11/.config" "$H11/Media/Pictures" "$H11/Pictures/locked_sub"
printf 'hidden-under-lock\n' > "$H11/Pictures/locked_sub/file.txt"
chmod 000 "$H11/Pictures/locked_sub"
CFG11="$TMP_DIR/std11.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG11"

unread_out="$(HOME="$H11" XDG_CONFIG_HOME="$H11/.config" "$SCRIPT" --apply --merge --config "$CFG11" 2>&1 || true)"
assert_fail "unreadable subdirectory exits non-zero" \
    env HOME="$H11" XDG_CONFIG_HOME="$H11/.config" "$SCRIPT" --apply --merge --config "$CFG11"
assert_ok "unreadable subdirectory logs traversal error" grep -q 'Pre-merge scan failed' <<<"$unread_out"
chmod 755 "$H11/Pictures/locked_sub"
assert_ok "unreadable subdirectory restores source folder" test -f "$H11/Pictures/locked_sub/file.txt" -a ! -L "$H11/Pictures"

# 12. cp fallback without rsync works end-to-end
H12="$TMP_DIR/home12"
mkdir -p "$H12/.config" "$H12/Media/Pictures/sub" "$H12/Pictures/sub"
printf 'same\n' > "$H12/Pictures/sub/same.txt"
printf 'same\n' > "$H12/Media/Pictures/sub/same.txt"
printf 'new\n' > "$H12/Pictures/sub/new.txt"
printf 'dot\n' > "$H12/Pictures/.dot"
ln -s "sub/new.txt" "$H12/Pictures/rel_link"
CFG12="$TMP_DIR/std12.conf"
printf 'XDG:PICTURES:Pictures=~/Media/Pictures\n' > "$CFG12"

NO_RSYNC_BIN="$TMP_DIR/no-rsync-bin"
mkdir -p "$NO_RSYNC_BIN"
for cmd in bash dirname basename readlink realpath find sort mkdir rmdir rm cp mv ln cat grep awk mktemp date chmod xargs sha256sum xdg-user-dir xdg-user-dirs-update; do
    ln -sf "$(command -v "$cmd")" "$NO_RSYNC_BIN/$cmd"
done

cp_fallback_out="$(HOME="$H12" XDG_CONFIG_HOME="$H12/.config" PATH="$NO_RSYNC_BIN" "$SCRIPT" --apply --merge --config "$CFG12" 2>&1)"
assert_ok "cp fallback without rsync reports verified merge" grep -q 'Merged, verified, and symlinked' <<<"$cp_fallback_out"
assert_ok "cp fallback created symlink" test -L "$H12/Pictures"
assert_ok "cp fallback copied new file" test -f "$H12/Media/Pictures/sub/new.txt"
assert_ok "cp fallback copied dotfile" test -f "$H12/Media/Pictures/.dot"
assert_ok "cp fallback preserved internal relative symlink" test "$(readlink "$H12/Media/Pictures/rel_link")" = "sub/new.txt"

printf '\nResults: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
