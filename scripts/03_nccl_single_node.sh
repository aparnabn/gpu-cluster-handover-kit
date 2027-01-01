#!/usr/bin/env bash
# =============================================================================
# 03_nccl_single_node.sh  -  Single-node all-reduce: LOCAL GPU path and forced
#                            InfiniBand NIC path
#
# REFERENCE TOOL: the versioned **reference NCCL all-reduce harness**, via PyTorch,
# one process per GPU. NVIDIA nccl-tests is NOT interchangeable. Get the
# harness + version from the receiving party before handover and fill the placeholders below.
#
#   NCCL_HARNESS_ENTRY    path to the harness entry script/module for torchrun   <-- FILL
#   NCCL_HARNESS_ARGS     args it needs (payloads 8B,1MiB,1GiB,16GiB; 2 warmup; 5 measured)  <-- FILL
#   NCCL_HARNESS_VERSION  version string, recorded in evidence                     <-- FILL
#   NCCL_RESULT_ADAPTER   command converting harness output -> eval schema (see lib/eval_allreduce.py)
#                         called as: $NCCL_RESULT_ADAPTER <harness_stdout_file> <out_json>
#
# Pre-check mode (NOT formal evidence): USE_STANDIN=1 runs standin_allreduce.py;
# results are always recorded Incomplete for formal sign-off.
#
# Runs:
#   local : NCCL defaults; logs must show P2P or NVLS. GPU topology saved.
#   nic   : NCCL_P2P_DISABLE=1 NCCL_SHM_DISABLE=1 NCCL_NVLS_ENABLE=0 NCCL_NET=IB
#           + HCA counters snapshotted before/after (traffic on every participating
#           port, no increase in material link-error counters).
# NCCL_DEBUG=INFO for both. Nothing here changes system config.
#
# Writes:  evidence/<RUN_ID>/<node>/03_nccl_single/{local,nic}/...
# Records: nccl_local, nccl_nic
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
stop_on_prior_failure
load_env_file "$CONFIG_DIR/perf_reference.env" || true
load_env_file "$CONFIG_DIR/expected_hardware.env" || true
OUT="$EVD/03_nccl_single"; mkdir -p "$OUT"
NGPU=$(nvidia-smi --query-gpu=index --format=csv,noheader | wc -l)
capture "$OUT/nvidia-smi_topo.txt" nvidia-smi topo -m
cp "$CONFIG_DIR/perf_reference.env" "$OUT/perf_reference.env.snapshot" 2>/dev/null
sha256sum "$CONFIG_DIR/perf_reference.env" > "$OUT/performance_reference.sha256" 2>/dev/null

if [[ -n "${NCCL_HARNESS_ENTRY:-}" ]]; then
  MODE=reference; ENTRY="$NCCL_HARNESS_ENTRY"; ARGS="${NCCL_HARNESS_ARGS:-}"
elif [[ "${USE_STANDIN:-0}" == 1 ]]; then
  MODE=standin; ENTRY="$SCRIPTS_DIR/standin_allreduce.py"; ARGS=""
  log "USE_STANDIN=1: pre-check only, results will be recorded Incomplete (not the reference harness)"
else
  record_result nccl_local Incomplete "reference NCCL harness not configured (NCCL_HARNESS_ENTRY unset)" "$OUT"
  record_result nccl_nic   Incomplete "reference NCCL harness not configured (NCCL_HARNESS_ENTRY unset)" "$OUT"
  exit 0
fi
echo "mode=$MODE entry=$ENTRY args=$ARGS harness_version=${NCCL_HARNESS_VERSION:-UNSET} ngpu=$NGPU" > "$OUT/harness.txt"

run_path() {   # run_path <local|nic> <ref>
  local path="$1" ref="$2" d="$OUT/$1"; mkdir -p "$d"
  local -a envs=(NCCL_DEBUG=INFO NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,ENV "NCCL_DEBUG_FILE=$d/nccl_debug.%h.%p.log")
  [[ "$path" == nic ]] && envs+=(NCCL_P2P_DISABLE=1 NCCL_SHM_DISABLE=1 NCCL_NVLS_ENABLE=0 NCCL_NET=IB)
  printf '%s\n' "${envs[@]}" > "$d/env.txt"; env | grep -E '^(NCCL|UCX|CUDA)_' >> "$d/env.txt"
  python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$d/hca_before.json" --hcas "${COMPUTE_HCAS:-}" > /dev/null 2>&1
  echo "start_utc=$(ts)" > "$d/timestamps.txt"
  local -a cmd=(torchrun --standalone --nnodes=1 --nproc_per_node="$NGPU" "$ENTRY")
  if [[ $MODE == standin ]]; then cmd+=(--label "$path" --out "$d/result.json"); else read -r -a extra <<< "$ARGS"; cmd+=("${extra[@]}"); fi
  echo "${envs[*]} ${cmd[*]}" > "$d/command.txt"
  timeout "${NCCL_TIMEOUT_SECS:-3600}" env "${envs[@]}" "${cmd[@]}" > "$d/stdout.txt" 2>&1
  local rc=$?
  echo "end_utc=$(ts) exit=$rc" >> "$d/timestamps.txt"
  python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$d/hca_after.json" --hcas "${COMPUTE_HCAS:-}" > /dev/null 2>&1
  python3 "$LIB_DIR/health_snapshot.py" hcadelta "$d/hca_before.json" "$d/hca_after.json" --out "$d/hca_delta.json" > "$d/hca_delta.txt" 2>&1
  cat "$d"/nccl_debug.*.log "$d/stdout.txt" > "$d/nccl_combined.log" 2>/dev/null
  if [[ $MODE == reference ]]; then
    if [[ -n "${NCCL_RESULT_ADAPTER:-}" ]]; then $NCCL_RESULT_ADAPTER "$d/stdout.txt" "$d/result.json" > "$d/adapter.log" 2>&1
    else echo "NCCL_RESULT_ADAPTER unset - cannot evaluate harness output automatically" > "$d/adapter.log"; fi
  fi
  python3 "$LIB_DIR/eval_allreduce.py" --result "$d/result.json" --nccl-log "$d/nccl_combined.log" \
      --path "$path" --ref "$ref" --ranks "$NGPU" --hca-delta "$d/hca_delta.json" > "$d/eval.txt" 2>&1
  local e=$?
  (( rc == 124 )) && { echo "INCOMPLETE: timeout" >> "$d/eval.txt"; (( e == 0 )) && e=2; }
  (( rc != 0 && e == 0 )) && { echo "INCOMPLETE: launcher exit $rc" >> "$d/eval.txt"; e=2; }
  local why; why="$(grep -h -e FAIL -e INCOMPLETE "$d/eval.txt" | head -3 | tr '\n' ' ') $(grep -h '16GiB' "$d/eval.txt" | head -1)"
  case $e in 0) record_result "nccl_$path" Pass "$(grep -h -e '16GiB busbw' -e 'transport' "$d/eval.txt" | tr '\n' ' ')" "$d";;
             1) record_result "nccl_$path" Fail "$why" "$d";;
             *) record_result "nccl_$path" Incomplete "$why" "$d";; esac
}

run_path local "${REF_LOCAL_BUSBW_GBPS:-}"
# NIC path is a separate run regardless of local result (both are required); the
# The stop rule applies to *subsequent stress stages*, so honour it here too:
if awk -F'\t' '$2=="nccl_local" && $3=="Fail"' "$RESULTS_TSV" | grep -q . && [[ "${FORCE_CONTINUE:-0}" != 1 ]]; then
  record_result nccl_nic Incomplete "not run: local path failed " "$OUT"; exit 0
fi
run_path nic "${REF_NIC_BUSBW_GBPS:-}"
