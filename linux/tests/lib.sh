# shellcheck shell=bash
# Shared helpers for ScriptLabs Linux bash tests.

PASS=0
FAIL=0

assert_ok() {
    local label="$1"
    shift
    if "$@"; then
        printf 'PASS: %s\n' "$label"
        PASS=$((PASS + 1))
    else
        printf 'FAIL: %s\n' "$label" >&2
        FAIL=$((FAIL + 1))
    fi
}

assert_fail() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        printf 'FAIL: %s (expected non-zero exit)\n' "$label" >&2
        FAIL=$((FAIL + 1))
    else
        printf 'PASS: %s\n' "$label"
        PASS=$((PASS + 1))
    fi
}

print_results() {
    printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
    [ "$FAIL" -eq 0 ]
}
