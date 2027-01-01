#!/usr/bin/env bash
# Shared helpers for the GPU cluster handover validation scripts.
#
# SAFETY RULES:
#   * These scripts NEVER upgrade/install DCGM, restart nv-hostengine or any
#     service.
#   * They NEVER distribute SSH keys or change firewall rules.
#   * They NEVER reset GPUs, change clocks/power limits, or modify drivers.
#   * Everything is a read-only check or a validation test run whose output goes
#     to the per-node evidence directory.
set -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPTS_DIR="$REPO_ROOT/scripts"
LIB_DIR="$SCRIPTS_DIR/lib"
CONFIG_DIR="${CONFIG_DIR:-$REPO_ROOT/config}"

NODE_NAME="${NODE_NAME:-$(hostname -s)}"
EVIDENCE_ROOT="${EVIDENCE_ROOT:-$REPO_ROOT/evidence}"
# One validation run = one RUN_ID. Re-runs after a cure get a NEW RUN_ID so the
# earlier evidence and failure records stay unchanged.
# NEW_RUN=1 starts a fresh run folder (e.g. the post-cure re-validation).
[[ "${NEW_RUN:-0}" == 1 ]] && rm -f "$EVIDENCE_ROOT/.current_run_id"
RUN_ID="${RUN_ID:-$(cat "$EVIDENCE_ROOT/.current_run_id" 2>/dev/null || true)}"
if [[ -z "$RUN_ID" ]]; then
  RUN_ID="run-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$EVIDENCE_ROOT" && echo "$RUN_ID" > "$EVIDENCE_ROOT/.current_run_id"
fi
EVD="$EVIDENCE_ROOT/$RUN_ID/$NODE_NAME"
mkdir -p "$EVD"
RESULTS_TSV="$EVD/results.tsv"
[[ -f "$RESULTS_TSV" ]] || printf 'timestamp_utc\ttest\tstatus\treason\tevidence\n' > "$RESULTS_TSV"

PROFILE="${VALIDATION_PROFILE:-Standard}"   # Standard | Deep

ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
log()  { echo "[$(ts)] [$NODE_NAME] $*" | tee -a "$EVD/run.log" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# record_result <test_id> <Pass|Fail|Incomplete> <reason> [evidence path]
# Result definitions:
#   Pass       = every required check completed with passing evidence and every
#                applicable performance reference met.
#   Fail       = a measured health, correctness or performance requirement failed.
#   Incomplete = a required test/tool/reference/rank/sample/result/evidence item is
#                missing, skipped, unavailable, unsupported, cancelled or unfinished.
record_result() {
  local t="$1" s="$2" r="$3" e="${4:-}"
  case "$s" in Pass|Fail|Incomplete) ;; *) s="Incomplete"; r="(bad status) $r";; esac
  printf '%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$t" "$s" "${r//$'\t'/ }" "$e" >> "$RESULTS_TSV"
  log "RESULT $t = $s : $r"
}

# Run a command, saving stdout+stderr to a file; never aborts the script.
capture() {  # capture <outfile> <cmd...>
  local out="$1"; shift
  { echo "# cmd: $*"; echo "# utc: $(ts)"; "$@"; echo "# exit: $?"; } > "$out" 2>&1 || true
}

load_env_file() {  # load_env_file <path>  (only KEY=VALUE lines)
  [[ -f "$1" ]] || { log "missing config $1"; return 1; }
  # shellcheck disable=SC1090
  set -a; source "$1"; set +a
}

need_root_warn() {
  [[ $EUID -eq 0 ]] || log "WARNING: not root - dmesg / mlock / some counters may be unreadable (results may be Incomplete)"
}

stop_on_prior_failure() {
  # node_f_reachability is proven manually from the access path, so it does not block.
  # Rule: "A failed or incomplete required check stops subsequent stress stages,
  # although final health and evidence collection should still be attempted."
  if [[ "${FORCE_CONTINUE:-0}" != "1" ]] && awk -F'\t' 'NR>1 && $2!="node_f_reachability" && ($3=="Fail"||$3=="Incomplete"){f=1} END{exit !f}' "$RESULTS_TSV"; then
    log "A prior required check is Fail/Incomplete in $RESULTS_TSV - per the safety rules stress stages stop here."
    log "Run 00_inventory_health.sh post and 05_collect_evidence.sh. (FORCE_CONTINUE=1 overrides for diagnosis only; such results are not a clean run.)"
    exit 3
  fi
}
