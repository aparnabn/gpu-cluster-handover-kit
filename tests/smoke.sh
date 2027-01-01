#!/usr/bin/env bash
# Syntax checks + a no-GPU run. On a machine without GPUs the verdict MUST be Incomplete, never Pass.
set -u
cd "$(dirname "$0")/.."
fail=0
for f in scripts/*.sh scripts/lib/*.sh; do bash -n "$f" || { echo "syntax error: $f"; fail=1; }; done
for f in scripts/*.py scripts/lib/*.py; do python3 -m py_compile "$f" || { echo "py error: $f"; fail=1; }; done
tmp="$(mktemp -d)"
export EVIDENCE_ROOT="$tmp/evidence" NODE_NAME=smoke-node
bash scripts/00_inventory_health.sh pre >/dev/null 2>&1
bash scripts/05_collect_evidence.sh >/dev/null 2>&1
verdict="$(python3 -c "import json,glob;print(json.load(open(glob.glob('$tmp/evidence/*/smoke-node/summary.json')[0]))['node_result'])" 2>/dev/null)"
echo "summary: $verdict"
case "$verdict" in *Incomplete*) echo "OK: no-GPU run is Incomplete";; *) echo "FAIL: expected Incomplete"; fail=1;; esac
find . -name __pycache__ -type d -exec rm -rf {} + 2>/dev/null
rm -rf "$tmp"
exit $fail
