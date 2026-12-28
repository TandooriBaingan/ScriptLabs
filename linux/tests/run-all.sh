#!/usr/bin/env bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

passed_suites=0
failed_suites=0
failed_names=()

for test_script in "$TESTS_DIR"/test-*.sh; do
    name="$(basename "$test_script")"
    printf '=== Running %s ===\n' "$name"
    if "$test_script"; then
        passed_suites=$((passed_suites + 1))
    else
        failed_suites=$((failed_suites + 1))
        failed_names+=("$name")
    fi
done

printf '\n=== Summary: %d suite(s) passed, %d suite(s) failed ===\n' "$passed_suites" "$failed_suites"
if (( failed_suites > 0 )); then
    printf 'Failed: %s\n' "${failed_names[*]}" >&2
    exit 1
fi
