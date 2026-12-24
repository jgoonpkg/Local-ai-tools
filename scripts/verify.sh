#!/usr/bin/env bash
# Lint, types and tests. Needs: brew install ruff pyright swiftlint
set -euo pipefail
cd "$(dirname "$0")/.."
ruff check --quiet --no-cache --output-format=concise .
out=$(pyright) || { printf '%s\n' "$out" >&2; exit 1; }
swiftlint lint --quiet --no-cache --strict --config macos/.swiftlint.yml macos/Sources
py=python3
if [ -x .venv/bin/python ]; then py=.venv/bin/python; fi
out=$("$py" -m unittest discover -s tests -q 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
