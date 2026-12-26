#!/usr/bin/env bash
# Format, lint, types and tests, Python and Mac app. Needs: Xcode 26+, brew install ruff pyright swiftlint
set -euo pipefail
cd "$(dirname "$0")/.."
ruff check --quiet --no-cache --output-format=concise .
ruff format --quiet --no-cache --check . || { echo "Python formatting is off. Run: ruff format ." >&2; exit 1; }
out=$(pyright) || { printf '%s\n' "$out" >&2; exit 1; }
xcrun swift-format lint --strict --parallel -r macos/Package.swift macos/Sources macos/Tests
swiftlint lint --quiet --no-cache --strict --config macos/.swiftlint.yml macos/Sources
py=python3
if [ -x .venv/bin/python ]; then py=.venv/bin/python; fi
out=$("$py" -m unittest discover -s tests -q 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
out=$(swift test -Xswiftc -warnings-as-errors --package-path macos 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
