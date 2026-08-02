#!/usr/bin/env bash
# build-scripts-lint.sh (Ticket T10e) — the behavior-first contract for the
# packaging scripts: every .sh in the repo must pass `bash -n` (syntax);
# when shellcheck is present it must pass shellcheck too. Exits non-zero on
# any failure. Executable locally with bash — no pwsh needed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0

mapfile -t scripts < <(find "$ROOT" -name '*.sh' -type f -not -path '*/.git/*')
if [ "${#scripts[@]}" -eq 0 ]; then
    echo "build-scripts-lint: no shell scripts found"
    exit 0
fi

for s in "${scripts[@]}"; do
    rel="${s#"$ROOT"/}"
    if ! bash -n "$s"; then
        echo "FAIL (bash -n): $rel"
        failures=$((failures + 1))
    else
        echo "ok (bash -n): $rel"
    fi
    if command -v shellcheck >/dev/null 2>&1; then
        if ! shellcheck -x "$s"; then
            echo "FAIL (shellcheck): $rel"
            failures=$((failures + 1))
        else
            echo "ok (shellcheck): $rel"
        fi
    fi
done

if [ "$failures" -gt 0 ]; then
    echo "build-scripts-lint: $failures failure(s)"
    exit 1
fi
echo "build-scripts-lint: ALL PASS"
