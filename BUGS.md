# Known bugs

Bugs that exist in the code right now. Newest first. Remove a bug once its fix is confirmed.

<!-- Copy this for each bug:

## Short name of the bug
- Found: YYYY-MM-DD
- What happens:
- How to make it happen:
- Where: file or part of the app
- Likely cause: (say "guess" if not proven)
- Related bugs:

-->

## Memory search score test misses one case
- Found: 2027-01-02
- What happens: `scripts/eval.sh --compare evals/baseline.json` passes 28 of 29 cases; `dup_driftcheck_current` does not find `commit_driftcheck_ci`. The saved baseline passed all 29.
- How to make it happen: run that command.
- Where: `app/memory_cli.py` search, or an out of date `evals/baseline.json`
- Likely cause: (guess) the baseline is older than the change that also ranks by shared words
- Related bugs: none
