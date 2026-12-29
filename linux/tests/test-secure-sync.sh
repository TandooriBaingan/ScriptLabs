#!/usr/bin/env bash
# End-to-end test suite for secure-sync.sh
# Usage: ./test-secure-sync.sh [--keep] [/path/to/secure-sync.sh]
set -euo pipefail

KEEP_SANDBOX=0
TARGET_SCRIPT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --keep) KEEP_SANDBOX=1; shift ;;
        -h|--help)
            printf 'Usage: %s [--keep] [/path/to/secure-sync.sh]\n' "$0"
            exit 0
            ;;
        *)
            TARGET_SCRIPT="$1"
            shift
            ;;
    esac
done

if [[ -z "$TARGET_SCRIPT" ]]; then
    SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -f "$SCRIPT_DIR/../bin/secure-sync.sh" ]]; then
        TARGET_SCRIPT="$SCRIPT_DIR/../bin/secure-sync.sh"
    else
        TARGET_SCRIPT="$SCRIPT_DIR/secure-sync.sh"
    fi
fi

if [[ ! -f "$TARGET_SCRIPT" ]]; then
    printf '[FATAL] Target script not found: %s\n' "$TARGET_SCRIPT" >&2
    exit 2
fi
TARGET_SCRIPT="$(CDPATH='' cd -- "$(dirname -- "$TARGET_SCRIPT")" && pwd)/$(basename -- "$TARGET_SCRIPT")"

# Resolve 7-Zip binary for archive verification
SEVENZ_BIN=""
if command -v 7zz >/dev/null 2>&1; then
    SEVENZ_BIN="7zz"
elif command -v 7z >/dev/null 2>&1; then
    SEVENZ_BIN="7z"
else
    printf '[FATAL] Need 7zz or 7z installed to run verification assertions.\n' >&2
    exit 2
fi
command -v qpdf >/dev/null 2>&1 || { printf '[FATAL] Need qpdf installed.\n' >&2; exit 2; }
REAL_QPDF="$(command -v qpdf)"

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/secure-sync-test.XXXXXX")"
cleanup() {
    if (( KEEP_SANDBOX )); then
        printf '\n[info] Sandbox kept at: %s\n' "$SANDBOX"
    else
        rm -rf -- "$SANDBOX"
    fi
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '  [PASS] %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '  [FAIL] %s\n' "$1" >&2
}

skip() {
    SKIP_COUNT=$((SKIP_COUNT + 1))
    printf '  [SKIP] %s\n' "$1"
}

section() {
    printf '\n=== %s ===\n' "$1"
}

assert_file() {
    local path="$1" desc="${2:-exists: $1}"
    if [[ -f "$path" ]]; then pass "$desc"; else fail "$desc (missing: $path)"; fi
}

assert_no_file() {
    local path="$1" desc="${2:-absent: $1}"
    if [[ ! -e "$path" ]]; then pass "$desc"; else fail "$desc (unexpectedly exists: $path)"; fi
}

assert_contains() {
    local file="$1" literal="$2" desc="$3"
    if [[ -f "$file" ]] && grep -Fq -- "$literal" "$file"; then
        pass "$desc"
    else
        fail "$desc (expected '$literal' in $file)"
    fi
}

assert_not_contains() {
    local file="$1" literal="$2" desc="$3"
    if [[ ! -f "$file" ]] || ! grep -Fq -- "$literal" "$file"; then
        pass "$desc"
    else
        fail "$desc (unexpected '$literal' in $file)"
    fi
}

qpdf_check_ok() {
    local rc=0
    qpdf "$@" >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 || "$rc" -eq 3 ]]
}

make_pdf() {
    # qpdf 12+ rejects 0-page PDFs on --check, so write a minimal valid 1-page PDF.
    cat > "$1" <<'EOF'
%PDF-1.4
1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
xref
0 4
0000000000 65535 f 
0000000009 00000 n 
0000000058 00000 n 
0000000115 00000 n 
trailer << /Size 4 /Root 1 0 R >>
startxref
185
%%EOF
EOF
    qpdf --linearize "$1" "$1.norm" >/dev/null 2>&1 || true
    [[ -f "$1.norm" ]] && mv -f "$1.norm" "$1"
}

run_sync() {
    local pw_input="$1"
    shift
    printf '%s' "$pw_input" | bash "$TARGET_SCRIPT" "$@" >/dev/null 2>&1
}

USER_PW="OpenPass#2026"
OWNER_PW="OwnerPass#2026"
PW_RESTRICTED=$'\n'"${OWNER_PW}"$'\n'
PW_FULL="${USER_PW}"$'\n'"${OWNER_PW}"$'\n'

# ---------------------------------------------------------------------------
# Build primary fixture vault
# ---------------------------------------------------------------------------
VAULT="$SANDBOX/TestVault"
MIRROR="$SANDBOX/TestVault-Encrypted"
mkdir -p "$VAULT/sub [nested]" "$VAULT/empty_dir"

make_pdf "$VAULT/report.pdf"
make_pdf "$VAULT/Contract-Encrypted.pdf"
make_pdf "$VAULT/Bracket [Case].pDf"
make_pdf "$VAULT/Glob (a*b?).Pdf"
make_pdf "$VAULT/.hidden.pdf"
make_pdf "$VAULT/sub [nested]/nested.pdf"

# Pre-encrypted PDF (tests qpdf password retry path)
make_pdf "$SANDBOX/raw_preenc.pdf"
qpdf --encrypt "" "$OWNER_PW" 256 -- "$SANDBOX/raw_preenc.pdf" "$VAULT/already_locked.pdf" >/dev/null 2>&1

# Copy-as-is files (including dotfile with copy extension)
printf 'dummy zip bytes\n'   > "$VAULT/bundle.zip"
printf 'dummy xlsx bytes\n'  > "$VAULT/sheet.xlsx"
printf 'hidden zip bytes\n'  > "$VAULT/.archive.zip"

# Skip-extension files (including dotfile script)
printf '#!/bin/sh\necho hi\n' > "$VAULT/ignore.sh"
printf 'Write-Host hi\n'      > "$VAULT/legacy.ps1"
printf '#!/bin/sh\n'          > "$VAULT/.helper.sh"

# Encryptable files (spaces, brackets, extensionless dotfile, nested)
printf 'secret text v1\n'     > "$VAULT/my notes [draft].txt"
printf 'API_KEY=demo123\n'    > "$VAULT/.env"
printf 'col1,col2\n1,2\n'     > "$VAULT/sub [nested]/data file.csv"

# ---------------------------------------------------------------------------
# Test 1: Dry-run makes zero filesystem changes
# ---------------------------------------------------------------------------
section "1. Dry-run safety"
if run_sync "$PW_RESTRICTED" -n -m 1 "$VAULT"; then
    pass "Dry-run exited 0"
else
    fail "Dry-run returned non-zero"
fi
assert_no_file "$MIRROR" "Dry-run did not create mirror directory"

# ---------------------------------------------------------------------------
# Test 2: Restrictions-only + Mode 1 (PDFs, dotfiles, brackets, skip/copy)
# ---------------------------------------------------------------------------
section "2. Mode 1 (Individual .7z) + Restrictions-Only"
if run_sync "$PW_RESTRICTED" -m 1 "$VAULT"; then
    pass "Mode 1 run exited 0"
else
    fail "Mode 1 run failed"
fi

assert_no_file "$MIRROR/sync_errors.log"  "No sync_errors.log generated"
assert_no_file "$MIRROR/sync_orphans.log" "No false-positive sync_orphans.log generated"

# PDFs
assert_file "$MIRROR/report-Restricted.pdf"             "Standard PDF encrypted"
assert_file "$MIRROR/Contract-Encrypted-Restricted.pdf" "Double-suffix PDF encrypted cleanly"
assert_file "$MIRROR/Bracket [Case]-Restricted.pdf"     "Bracket + mixed-case .pDf encrypted"
assert_file "$MIRROR/Glob (a*b?)-Restricted.pdf"        "Wildcard-char PDF encrypted"
assert_file "$MIRROR/.hidden-Restricted.pdf"            "Dotfile PDF routed to QPDF (not 7z)"
assert_no_file "$MIRROR/.hidden.pdf.7z"                 "Dotfile PDF was NOT 7-zipped"
assert_file "$MIRROR/already_locked-Restricted.pdf"     "Pre-encrypted PDF re-encrypted cleanly"
assert_file "$MIRROR/sub [nested]/nested-Restricted.pdf" "Nested bracket-dir PDF encrypted"

if qpdf --is-encrypted "$MIRROR/report-Restricted.pdf" >/dev/null 2>&1 \
   && qpdf_check_ok --check "$MIRROR/report-Restricted.pdf"; then
    pass "Restrictions-Only PDF is encrypted and opens without user password"
else
    fail "Restrictions-Only PDF verification failed"
fi

# Copy-as-is & skipped scripts
assert_file "$MIRROR/bundle.zip"         "Copy-as-is .zip copied"
assert_file "$MIRROR/.archive.zip"       "Dotfile .archive.zip copied as-is"
assert_no_file "$MIRROR/.archive.zip.7z" "Dotfile .archive.zip was NOT double-archived"
assert_no_file "$MIRROR/ignore.sh"       "Skipped .sh excluded"
assert_no_file "$MIRROR/legacy.ps1"      "Skipped .ps1 excluded"
assert_no_file "$MIRROR/.helper.sh"      "Dotfile .helper.sh skipped"
assert_no_file "$MIRROR/.helper.sh.7z"   "Dotfile .helper.sh was NOT 7-zipped"

# Individual .7z files + header encryption verification
assert_file "$MIRROR/my notes [draft].txt.7z"            "Bracket/space file 7-zipped"
assert_file "$MIRROR/.env.7z"                            "Extensionless dotfile .env 7-zipped"
assert_file "$MIRROR/sub [nested]/data file.csv.7z"      "Nested encryptable file 7-zipped"

if "$SEVENZ_BIN" t -p"$OWNER_PW" "$MIRROR/my notes [draft].txt.7z" >/dev/null 2>&1; then
    pass "Individual .7z verifies with owner password"
else
    fail "Individual .7z failed decryption test"
fi

if ! "$SEVENZ_BIN" l -p"WrongPassword" "$MIRROR/.env.7z" >/dev/null 2>&1; then
    pass "Header encryption (-mhe=on) blocks listing with wrong password"
else
    fail "Header encryption check failed (listed archive with wrong password)"
fi

# Ensure zero leftover .tmp files
if [[ -z "$(find "$MIRROR" -name '*.tmp' -print)" ]]; then
    pass "No leftover .tmp staging files in mirror"
else
    fail "Found leftover .tmp staging files in mirror"
fi

# ---------------------------------------------------------------------------
# Test 3: Incremental update detection
# ---------------------------------------------------------------------------
section "3. Incremental sync on modified file"
sleep 1.1
printf 'secret text v2 - updated\n' > "$VAULT/my notes [draft].txt"
if run_sync "$PW_RESTRICTED" -m 1 "$VAULT"; then
    extracted="$("$SEVENZ_BIN" x -so -p"$OWNER_PW" "$MIRROR/my notes [draft].txt.7z" 2>/dev/null || true)"
    if [[ "$extracted" == *"v2 - updated"* ]]; then
        pass "Modified source file triggered re-encryption with new content"
    else
        fail "Re-encrypted archive did not contain updated content"
    fi
else
    fail "Incremental Mode 1 run failed"
fi

# ---------------------------------------------------------------------------
# Test 4: Orphan detection & stale log cleanup
# ---------------------------------------------------------------------------
section "4. Orphan detection + stale log cleanup"
rm -f -- "$VAULT/report.pdf" "$VAULT/my notes [draft].txt" "$VAULT/bundle.zip"
if run_sync "$PW_RESTRICTED" -m 1 "$VAULT"; then
    assert_file "$MIRROR/sync_orphans.log" "sync_orphans.log created when orphans exist"
    assert_contains "$MIRROR/sync_orphans.log" "report-Restricted.pdf"   "Deleted PDF reported as orphan"
    assert_contains "$MIRROR/sync_orphans.log" "my notes [draft].txt.7z" "Deleted .7z source reported as orphan"
    assert_contains "$MIRROR/sync_orphans.log" "bundle.zip"              "Deleted copy-as-is file reported as orphan"
    assert_not_contains "$MIRROR/sync_orphans.log" "Contract-Encrypted-Restricted.pdf" "Double-suffix PDF NOT false orphan"
    assert_not_contains "$MIRROR/sync_orphans.log" "Bracket [Case]-Restricted.pdf"     "Bracket PDF NOT false orphan"
    assert_not_contains "$MIRROR/sync_orphans.log" "Glob (a*b?)-Restricted.pdf"        "Wildcard PDF NOT false orphan"
    assert_not_contains "$MIRROR/sync_orphans.log" ".hidden-Restricted.pdf"            "Dotfile PDF NOT false orphan"
    assert_not_contains "$MIRROR/sync_orphans.log" ".env.7z"                           "Dotfile .env.7z NOT false orphan"
else
    fail "Orphan scan run failed"
fi

# Remove orphans from mirror and re-run -> stale log must disappear
rm -f -- "$MIRROR/report-Restricted.pdf" "$MIRROR/my notes [draft].txt.7z" "$MIRROR/bundle.zip"
if run_sync "$PW_RESTRICTED" -m 1 "$VAULT"; then
    assert_no_file "$MIRROR/sync_orphans.log" "Stale sync_orphans.log removed once orphans cleared"
else
    fail "Post-cleanup run failed"
fi

# ---------------------------------------------------------------------------
# Test 5: Mode 2 (Combined .7z) + Full Encryption + Backdated File Rebuild
# ---------------------------------------------------------------------------
section "5. Mode 2 (Combined .7z) + Full Encryption + Backdated file"
VAULT2="$SANDBOX/ComboVault"
MIRROR2="$SANDBOX/ComboVault-Encrypted"
mkdir -p "$VAULT2"
make_pdf "$VAULT2/locked.pdf"
printf 'alpha\n' > "$VAULT2/alpha.txt"
printf 'beta\n'  > "$VAULT2/beta.txt"

if run_sync "$PW_FULL" -m 2 "$VAULT2"; then
    pass "Mode 2 Full Encryption run exited 0"
else
    fail "Mode 2 Full Encryption run failed"
fi

assert_file "$MIRROR2/locked-Encrypted.pdf"       "Full-encryption PDF uses -Encrypted suffix"
assert_file "$MIRROR2/_ComboVault-Combined.7z"    "Root combined archive matches PS1 naming (_ComboVault-Combined.7z)"
assert_no_file "$MIRROR2/_Root-Combined.7z"       "Legacy _Root-Combined.7z name not used"
assert_no_file "$MIRROR2/sync_orphans.log"        "Combined archive is not flagged as orphan"

if ! qpdf_check_ok --check "$MIRROR2/locked-Encrypted.pdf" \
   && qpdf_check_ok --password="$USER_PW" --check "$MIRROR2/locked-Encrypted.pdf"; then
    pass "Full-encryption PDF blocks empty password and opens with user password"
else
    fail "Full-encryption PDF password check failed"
fi

# Add a backdated file (mtime in 2020) after sleeping 1.1s so dir mtime > archive mtime
sleep 1.1
printf 'backdated payload\n' > "$VAULT2/old_added.txt"
touch -d '2020-01-01 00:00:00' "$VAULT2/old_added.txt"

if run_sync "$PW_FULL" -m 2 "$VAULT2"; then
    local_list="$("$SEVENZ_BIN" l -p"$OWNER_PW" "$MIRROR2/_ComboVault-Combined.7z" 2>/dev/null || true)"
    if grep -Fq 'old_added.txt' <<<"$local_list"; then
        pass "Adding a backdated file triggered combined archive rebuild"
    else
        fail "Backdated file was missed in combined archive"
    fi
else
    fail "Mode 2 rebuild run failed"
fi

# ---------------------------------------------------------------------------
# Test 6: Relative dash-prefixed SOURCE_DIR after '--'
# ---------------------------------------------------------------------------
section "6. CLI '--' terminator with relative dash-prefixed folder"
DASH_VAULT="$SANDBOX/-dash-vault"
DASH_MIRROR="$SANDBOX/-dash-vault-Encrypted"
mkdir -p "$DASH_VAULT"
make_pdf "$DASH_VAULT/item.pdf"

if ( cd "$SANDBOX" && run_sync "$PW_RESTRICTED" -m 1 -- -dash-vault ); then
    assert_file "$DASH_MIRROR/item-Restricted.pdf" "'--' routed to relative -dash-vault properly"
    assert_no_file "$SANDBOX/secure-sync-test-Encrypted" "Unrelated sandbox parent was not mirrored"
else
    fail "'--' relative dash-prefixed directory test failed"
fi

# ---------------------------------------------------------------------------
# Test 7: Mode 2 nested subfolder, deletion rebuild, empty-encryptables orphan
# ---------------------------------------------------------------------------
section "7. Mode 2 nested subfolder, deletion rebuild, and empty-encryptables orphan"
VAULT_M2="$SANDBOX/Mode2Extra"
MIRROR_M2="$SANDBOX/Mode2Extra-Encrypted"
mkdir -p "$VAULT_M2/sub [dir]"
make_pdf "$VAULT_M2/keep.pdf"
printf 'one\n' > "$VAULT_M2/sub [dir]/one.txt"
printf 'two\n' > "$VAULT_M2/sub [dir]/two.txt"

if run_sync "$PW_RESTRICTED" -m 2 "$VAULT_M2"; then
    assert_file "$MIRROR_M2/sub [dir]/_sub [dir]-Combined.7z" "Nested Mode 2 combined archive created"
    assert_no_file "$MIRROR_M2/sync_orphans.log" "No orphans right after nested Mode 2 sync"
else
    fail "Nested Mode 2 initial run failed"
fi

# Delete one member -> combined archive must rebuild without the deleted file
sleep 1.1
rm -f -- "$VAULT_M2/sub [dir]/two.txt"
if run_sync "$PW_RESTRICTED" -m 2 "$VAULT_M2"; then
    listing="$("$SEVENZ_BIN" l -p"$OWNER_PW" "$MIRROR_M2/sub [dir]/_sub [dir]-Combined.7z" 2>/dev/null || true)"
    if [[ "$listing" == *"one.txt"* && "$listing" != *"two.txt"* ]]; then
        pass "Mode 2 deletion rebuilt combined archive without deleted file"
    else
        fail "Mode 2 deletion rebuild check failed"
    fi
else
    fail "Mode 2 deletion rebuild run failed"
fi

# Delete last encryptable file in subfolder -> _sub [dir]-Combined.7z must be flagged as orphan
sleep 1.1
rm -f -- "$VAULT_M2/sub [dir]/one.txt"
if run_sync "$PW_RESTRICTED" -m 2 "$VAULT_M2"; then
    assert_file "$MIRROR_M2/sync_orphans.log" "Orphan log created when Mode 2 subfolder has no encryptables left"
    assert_contains "$MIRROR_M2/sync_orphans.log" "_sub [dir]-Combined.7z" "Empty-encryptables combined archive flagged as orphan"
else
    fail "Mode 2 empty-encryptables run failed"
fi

# ---------------------------------------------------------------------------
# Test 8: Mode 3 (QPDF only) and Mode 4 (Skip folder)
# ---------------------------------------------------------------------------
section "8. Mode 3 (QPDF only) and Mode 4 (Skip)"
VAULT_M3="$SANDBOX/Mode3Vault"
MIRROR_M3="$SANDBOX/Mode3Vault-Encrypted"
mkdir -p "$VAULT_M3"
make_pdf "$VAULT_M3/doc.pdf"
printf 'zip bytes\n'    > "$VAULT_M3/asset.zip"
printf 'plain secret\n' > "$VAULT_M3/secret.txt"

if run_sync "$PW_RESTRICTED" -m 3 "$VAULT_M3"; then
    assert_file "$MIRROR_M3/doc-Restricted.pdf"       "Mode 3 encrypted PDF"
    assert_file "$MIRROR_M3/asset.zip"                "Mode 3 copied copy-as-is asset"
    assert_no_file "$MIRROR_M3/secret.txt.7z"         "Mode 3 skipped non-PDF encryptable file"
    assert_no_file "$MIRROR_M3/_Mode3Vault-Combined.7z" "Mode 3 did not create combined archive"
else
    fail "Mode 3 run failed"
fi

VAULT_M4="$SANDBOX/Mode4Vault"
MIRROR_M4="$SANDBOX/Mode4Vault-Encrypted"
mkdir -p "$VAULT_M4"
make_pdf "$VAULT_M4/doc.pdf"
printf 'plain secret\n' > "$VAULT_M4/secret.txt"

if run_sync "$PW_RESTRICTED" -m 4 "$VAULT_M4"; then
    assert_no_file "$MIRROR_M4/doc-Restricted.pdf" "Mode 4 skipped PDF"
    assert_no_file "$MIRROR_M4/secret.txt.7z"      "Mode 4 skipped encryptable file"
    assert_no_file "$MIRROR_M4/sync_errors.log"    "Mode 4 produced no errors"
else
    fail "Mode 4 run failed"
fi

# ---------------------------------------------------------------------------
# Test 9: Non-PDF 7-Zip -spd literal wildcard filename test
# ---------------------------------------------------------------------------
section "9. Non-PDF 7-Zip -spd literal wildcard matching"
VAULT_SPD="$SANDBOX/SpdVault"
MIRROR_SPD="$SANDBOX/SpdVault-Encrypted"
mkdir -p "$VAULT_SPD"
printf 'literal wildcard\n' > "$VAULT_SPD/Glob (a*b?).txt"
printf 'expanded decoy\n'   > "$VAULT_SPD/Glob (axby).txt"

if run_sync "$PW_RESTRICTED" -m 1 "$VAULT_SPD"; then
    assert_file "$MIRROR_SPD/Glob (a*b?).txt.7z" "Wildcard-named .txt archived"
    assert_file "$MIRROR_SPD/Glob (axby).txt.7z" "Matching-pattern .txt archived separately"
    spd_list="$("$SEVENZ_BIN" l -spd -p"$OWNER_PW" "$MIRROR_SPD/Glob (a*b?).txt.7z" 2>/dev/null || true)"
    if [[ "$spd_list" == *"Glob (a*b?).txt"* && "$spd_list" != *"Glob (axby).txt"* ]]; then
        pass "7z -spd archived only literal 'Glob (a*b?).txt' without wildcard expansion"
    else
        fail "7z -spd failed literal isolation (pulled extra file)"
    fi
else
    fail "Mode 1 -spd wildcard test run failed"
fi

# ---------------------------------------------------------------------------
# Test 10: Error logging (corrupt PDF) & empty-vault-after-sync orphan scan
# ---------------------------------------------------------------------------
section "10. Corrupt PDF error handling & empty-vault-after-sync orphans"
VAULT_ERR="$SANDBOX/ErrVault"
MIRROR_ERR="$SANDBOX/ErrVault-Encrypted"
mkdir -p "$VAULT_ERR"
printf 'not a real pdf\n' > "$VAULT_ERR/bad.pdf"
printf 'healthy text\n'   > "$VAULT_ERR/good.txt"

if run_sync "$PW_RESTRICTED" -m 1 "$VAULT_ERR"; then
    fail "Corrupt PDF run unexpectedly exited 0"
else
    pass "Corrupt PDF run exited non-zero"
fi
assert_file "$MIRROR_ERR/sync_errors.log" "sync_errors.log created on corrupt PDF"
assert_contains "$MIRROR_ERR/sync_errors.log" "QPDF FAIL:" "sync_errors.log records QPDF FAIL"
assert_contains "$MIRROR_ERR/sync_errors.log" "bad.pdf"    "sync_errors.log names bad.pdf"
assert_file "$MIRROR_ERR/good.txt.7z" "Healthy file still encrypted despite PDF error"

# Remove corrupt PDF -> clean run clears stale sync_errors.log
rm -f -- "$VAULT_ERR/bad.pdf"
if run_sync "$PW_RESTRICTED" -m 1 "$VAULT_ERR"; then
    assert_no_file "$MIRROR_ERR/sync_errors.log" "Stale sync_errors.log cleared after clean run"
else
    fail "Clean rerun after removing corrupt PDF failed"
fi

# Empty the source vault completely -> orphan scan must still run and report good.txt.7z
rm -f -- "$VAULT_ERR/good.txt"
if run_sync "$PW_RESTRICTED" -m 1 "$VAULT_ERR"; then
    assert_file "$MIRROR_ERR/sync_orphans.log" "Empty-vault rerun generated sync_orphans.log"
    assert_contains "$MIRROR_ERR/sync_orphans.log" "good.txt.7z" "Empty-vault rerun detected orphan good.txt.7z"
else
    fail "Empty-vault rerun failed"
fi

# ---------------------------------------------------------------------------
# Test 11: Mocked-PATH checks (p7zip rejection, qpdf positional fallback, SIGINT)
# ---------------------------------------------------------------------------
section "11. Mocked-PATH tests (p7zip, qpdf positional fallback, SIGINT cleanup)"

# 11a. p7zip rejection
MOCK_P7Z="$SANDBOX/mock_p7z"
VAULT_P7Z="$SANDBOX/P7zVault"
mkdir -p "$MOCK_P7Z" "$VAULT_P7Z"
make_pdf "$VAULT_P7Z/doc.pdf"
cat > "$MOCK_P7Z/7zz" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "i" ]]; then
    printf '7-Zip [64] 16.02\np7zip Version 16.02\n'
    exit 0
fi
exit 1
EOF
cp "$MOCK_P7Z/7zz" "$MOCK_P7Z/7z"
chmod +x "$MOCK_P7Z/7zz" "$MOCK_P7Z/7z"

p7z_out="$(printf '%s' "$PW_RESTRICTED" | PATH="$MOCK_P7Z:$PATH" bash "$TARGET_SCRIPT" -m 1 "$VAULT_P7Z" 2>&1 || true)"
if grep -qi 'p7zip' <<<"$p7z_out"; then
    pass "Legacy p7zip detected and rejected with diagnostic message"
else
    fail "Legacy p7zip was not rejected (output: $p7z_out)"
fi
if printf '%s' "$PW_RESTRICTED" | PATH="$MOCK_P7Z:$PATH" bash "$TARGET_SCRIPT" -m 1 "$VAULT_P7Z" >/dev/null 2>&1; then
    fail "Script unexpectedly exited 0 with p7zip mock"
else
    pass "Script exited non-zero on p7zip mock"
fi

# 11b. qpdf < 11.7.0 positional fallback
MOCK_QPDF="$SANDBOX/mock_qpdf"
MOCK_QPDF_LOG="$SANDBOX/qpdf_args.log"
VAULT_QPOS="$SANDBOX/QpdfPosVault"
MIRROR_QPOS="$SANDBOX/QpdfPosVault-Encrypted"
mkdir -p "$MOCK_QPDF" "$VAULT_QPOS"
make_pdf "$VAULT_QPOS/pos.pdf"

cat > "$MOCK_QPDF/qpdf" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--help=encryption" ]]; then
    printf 'Encryption options (legacy positional mock)\n'
    exit 0
fi
if [[ "\${1:-}" == "@-" ]]; then
    args_buf="\$(cat)"
    printf '%s\n' "\$args_buf" >> "$MOCK_QPDF_LOG"
    printf '%s\n' "\$args_buf" | "$REAL_QPDF" @-
    exit \$?
fi
exec "$REAL_QPDF" "\$@"
EOF
chmod +x "$MOCK_QPDF/qpdf"

if printf '%s' "$PW_FULL" | PATH="$MOCK_QPDF:$PATH" bash "$TARGET_SCRIPT" -m 1 "$VAULT_QPOS" >/dev/null 2>&1; then
    assert_file "$MIRROR_QPOS/pos-Encrypted.pdf" "Positional qpdf fallback created encrypted PDF"
    assert_not_contains "$MOCK_QPDF_LOG" "--user-password=" "Positional qpdf fallback omitted --user-password="
    assert_contains "$MOCK_QPDF_LOG" "256" "Positional qpdf fallback passed positional bit-length 256"
    if ! qpdf_check_ok --check "$MIRROR_QPOS/pos-Encrypted.pdf" \
       && qpdf_check_ok --password="$USER_PW" --check "$MIRROR_QPOS/pos-Encrypted.pdf"; then
        pass "Positional-fallback PDF requires user password and opens cleanly"
    else
        fail "Positional-fallback PDF password verification failed"
    fi
else
    fail "Positional qpdf fallback run failed"
fi

# 11c. Deterministic SIGINT .tmp cleanup
if command -v python3 >/dev/null 2>&1; then
    MOCK_SIG="$SANDBOX/mock_sigint"
    VAULT_SIG="$SANDBOX/SigVault"
    MIRROR_SIG="$SANDBOX/SigVault-Encrypted"
    SIG_READY="$SANDBOX/sig_ready"
    mkdir -p "$MOCK_SIG" "$VAULT_SIG"
    printf 'interrupt me\n' > "$VAULT_SIG/slow.txt"

    cat > "$MOCK_SIG/7zz" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "i" ]]; then
    printf '7-Zip 23.01\n'
    exit 0
fi
if [[ "\${1:-}" == "a" ]]; then
    tmp_dst=""
    for arg in "\$@"; do
        [[ "\$arg" == *.tmp ]] && tmp_dst="\$arg"
    done
    if [[ -n "\$tmp_dst" ]]; then
        printf 'partial tmp bytes\n' > "\$tmp_dst"
    fi
    touch "$SIG_READY"
    sleep 30
    exit 0
fi
exit 1
EOF
    cp "$MOCK_SIG/7zz" "$MOCK_SIG/7z"
    chmod +x "$MOCK_SIG/7zz" "$MOCK_SIG/7z"

    sig_rc=0
    python3 - "$TARGET_SCRIPT" "$VAULT_SIG" "$MOCK_SIG" "$SIG_READY" "$PW_RESTRICTED" <<'PY' || sig_rc=$?
import os, signal, subprocess, sys, time

script, vault, mock_bin, ready_file, pw_input = sys.argv[1:6]
env = os.environ.copy()
env["PATH"] = mock_bin + ":" + env.get("PATH", "")

def child_setup():
    os.setsid()
    signal.signal(signal.SIGINT, signal.SIG_DFL)

proc = subprocess.Popen(
    ["bash", script, "-m", "1", vault],
    stdin=subprocess.PIPE,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
    env=env,
    preexec_fn=child_setup,
)
proc.stdin.write(pw_input.encode())
proc.stdin.close()

deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if os.path.exists(ready_file):
        break
    if proc.poll() is not None:
        sys.exit(2)
    time.sleep(0.02)
else:
    proc.kill()
    sys.exit(3)

os.killpg(proc.pid, signal.SIGINT)
rc = proc.wait(timeout=5)
sys.exit(0 if rc == 130 else 4)
PY
    if (( sig_rc == 0 )); then
        pass "SIGINT aborted run with exit code 130"
    else
        fail "SIGINT cleanup runner failed (helper rc=$sig_rc)"
    fi
    if [[ -z "$(find "$MIRROR_SIG" -name '*.tmp' -print)" ]]; then
        pass "SIGINT cleaned up active .tmp staging file"
    else
        fail "SIGINT left behind .tmp staging file"
    fi
else
    skip "python3 unavailable; skipping deterministic SIGINT test"
fi

# ---------------------------------------------------------------------------
# Test 12: Interactive PTY test (Up Arrow safety & Ctrl-D clean EOF abort)
# ---------------------------------------------------------------------------
section "12. Interactive PTY test (Up Arrow + Ctrl-D)"
if command -v python3 >/dev/null 2>&1; then
    VAULT_PTY="$SANDBOX/PtyVault"
    MIRROR_PTY="$SANDBOX/PtyVault-Encrypted"
    mkdir -p "$VAULT_PTY/sub"
    printf 'root file\n' > "$VAULT_PTY/root.txt"
    printf 'sub file\n'  > "$VAULT_PTY/sub/sub.txt"

    pty_rc=0
    python3 - "$TARGET_SCRIPT" "$VAULT_PTY" "$OWNER_PW" <<'PY' || pty_rc=$?
import os, pty, select, subprocess, sys, time

script, vault, owner_pw = sys.argv[1:4]
env = os.environ.copy()
env["NO_COLOR"] = "1"

master, slave = pty.openpty()
proc = subprocess.Popen(
    ["bash", script, vault],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    env=env,
    close_fds=True,
)
os.close(slave)

buf = bytearray()

def read_until(needle, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in buf:
            return True
        r, _, _ = select.select([master], [], [], 0.05)
        if r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
    return needle in buf

try:
    if not read_until(b"Open password"):
        sys.exit(10)
    os.write(master, b"\n")

    if not read_until(b"Restriction password"):
        sys.exit(11)
    os.write(master, (owner_pw + "\n").encode())

    if not read_until(b"Choice [1/2/3/4/A]:"):
        sys.exit(12)

    # Send Up Arrow (\e[A); must NOT match 'A' or print Invalid choice
    time.sleep(0.1)
    os.write(master, b"\x1b[A")
    time.sleep(0.25)
    while select.select([master], [], [], 0.05)[0]:
        buf.extend(os.read(master, 4096))

    if b"Apply which mode" in buf or b"Invalid choice" in buf:
        sys.exit(13)
    if proc.poll() is not None:
        sys.exit(14)

    # Skip folder 1, then send Ctrl-D on folder 2 prompt
    marker = len(buf)
    os.write(master, b"4")
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        if b"Choice [1/2/3/4/A]:" in buf[marker:]:
            break
        r, _, _ = select.select([master], [], [], 0.05)
        if r:
            chunk = os.read(master, 4096)
            if not chunk:
                break
            buf.extend(chunk)
    else:
        sys.exit(15)

    time.sleep(0.1)
    os.write(master, b"\x04")
    rc = proc.wait(timeout=5)
    while select.select([master], [], [], 0.05)[0]:
        try:
            chunk = os.read(master, 4096)
            if not chunk:
                break
            buf.extend(chunk)
        except OSError:
            break

    if rc != 130:
        sys.exit(16)
    if b"Aborted by user (EOF)." not in buf:
        sys.exit(17)
finally:
    try:
        os.close(master)
    except OSError:
        pass
    if proc.poll() is None:
        proc.kill()
        proc.wait()
PY
    if (( pty_rc == 0 )); then
        pass "PTY test: Up Arrow ignored (no [A] trigger) and Ctrl-D exited cleanly (130)"
        assert_no_file "$MIRROR_PTY/root.txt.7z" "PTY test folder 1 skipped cleanly via '4'"
        assert_no_file "$MIRROR_PTY/sub/sub.txt.7z" "PTY test folder 2 aborted cleanly via Ctrl-D"
    else
        fail "PTY interactive test failed (helper rc=$pty_rc)"
    fi
else
    skip "python3 unavailable; skipping PTY interactive test"
fi

# ---------------------------------------------------------------------------
# Test 13: CLI validation, empty restriction password, and dry-run summary
# ---------------------------------------------------------------------------
section "13. CLI validation, empty password, and dry-run summary"
VAULT_VAL="$SANDBOX/ValVault"
mkdir -p "$VAULT_VAL"
printf 'hello\n' > "$VAULT_VAL/note.txt"

assert_exit() {
    local expected="$1" desc="$2" pw_input="$3"
    shift 3
    local rc=0
    printf '%s' "$pw_input" | bash "$TARGET_SCRIPT" "$@" >/dev/null 2>&1 || rc=$?
    if (( rc == expected )); then
        pass "$desc"
    else
        fail "$desc (expected exit $expected, got $rc)"
    fi
}

assert_exit 2 "Invalid --mode rejected with exit 2"       "$PW_RESTRICTED" -m 9 "$VAULT_VAL"
assert_exit 2 "Missing --mode value rejected with exit 2" "$PW_RESTRICTED" -m
assert_exit 2 "Unexpected extra arg rejected with exit 2" "$PW_RESTRICTED" "$VAULT_VAL" "$VAULT_VAL"
assert_exit 1 "Nonexistent source dir exits 1"            "$PW_RESTRICTED" -m 1 "$SANDBOX/no-such-dir"

empty_pw_out="$(printf '\n\n' | bash "$TARGET_SCRIPT" -m 1 "$VAULT_VAL" 2>&1 || true)"
assert_exit 1 "Empty restriction password rejected with exit 1" $'\n\n' -m 1 "$VAULT_VAL"
if grep -Fq "Restriction password cannot be empty" <<<"$empty_pw_out"; then
    pass "Empty restriction password prints diagnostic"
else
    fail "Empty restriction password diagnostic missing (output: $empty_pw_out)"
fi

dry_out="$(printf '%s' "$PW_RESTRICTED" | bash "$TARGET_SCRIPT" -n -m 1 "$VAULT_VAL" 2>&1 || true)"
if grep -Fq "[dry-run] Summary: 1 planned, 0 already current, 0 errors, 0 orphans" <<<"$dry_out"; then
    pass "Dry-run prints summary line with planned count"
else
    fail "Dry-run summary line missing or wrong (output: $dry_out)"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf '\n========================================\n'
printf 'Results: %d passed, %d failed, %d skipped\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
printf '========================================\n'
(( FAIL_COUNT == 0 ))
