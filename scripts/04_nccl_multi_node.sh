#!/usr/bin/env bash
# =============================================================================
# 04_nccl_multi_node.sh  -  Combined all-reduce across EVERY selected node and GPU
#
#
# Run ON EACH NODE yourself (console/existing management tooling). This script
# never SSHes to other nodes, never distributes SSH keys and never changes
# firewall rules.
#
# Steps:
#   ./04_nccl_multi_node.sh versions        # on every node: publish versions to SHARED_EVIDENCE_DIR
#   ./04_nccl_multi_node.sh check-versions  # on any node: all nodes materially match?
#   ./04_nccl_multi_node.sh run             # on every node, at the same time (start rank 0 first)
#
# Baseline inputs come from config/cluster_baseline.env:
#   membership + ordering (CLUSTER_NODES; node_rank = position), coordinator
#   MASTER_ADDR:MASTER_PORT (must be owned by node 0 and reachable via existing
#   connectivity), VALIDATION_PROFILE, BASELINE_REF_NAME (must equal REF_NAME).
# Harness placeholders: same NCCL_HARNESS_ENTRY / NCCL_HARNESS_ARGS / NCCL_HARNESS_VERSION /
# NCCL_RESULT_ADAPTER as 03. USE_STANDIN=1 for pre-check (always Incomplete).
#
# Writes:  evidence/<RUN_ID>/<node>/04_nccl_multi/...
# Records: nccl_cluster (coordinator node, full evaluation incl. cluster reference)
#          nccl_cluster_member (every node: its transport, HCA traffic, HCA errors)
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
ACTION="${1:-}"
BASELINE_FILE="$CONFIG_DIR/cluster_baseline.env"
load_env_file "$BASELINE_FILE" || { echo "need $BASELINE_FILE"; exit 2; }
load_env_file "$CONFIG_DIR/perf_reference.env" || true
load_env_file "$CONFIG_DIR/expected_hardware.env" || true
OUT="$EVD/04_nccl_multi"; mkdir -p "$OUT"
read -r -a NODES <<< "$CLUSTER_NODES"
NNODES=${#NODES[@]}
SHARED="${SHARED_EVIDENCE_DIR:-$EVIDENCE_ROOT/$RUN_ID/_cluster}"; mkdir -p "$SHARED"

node_rank() { local i; for i in "${!NODES[@]}"; do [[ "${NODES[$i]}" == "$NODE_NAME" ]] && { echo "$i"; return; }; done; echo -1; }

publish_versions() {
  local v="$EVD/00_pre/versions.json"
  [[ -f "$v" ]] || { echo "run 00_inventory_health.sh pre first"; exit 2; }
  python3 - "$v" "$SHARED/versions_$NODE_NAME.json" <<'PY'
import json, subprocess, sys, os
v = json.load(open(sys.argv[1]))
g = subprocess.run(["nvidia-smi", "--query-gpu=name", "--format=csv,noheader"], capture_output=True, text=True).stdout.split("\n")
g = [x.strip() for x in g if x.strip()]
out = {"gpu_model": sorted(set(g)), "gpu_count": len(g), "driver": v.get("driver"), "pytorch": v.get("pytorch"),
       "cuda": v.get("torch_cuda"), "nccl": v.get("nccl_torch"),
       "harness_version": os.environ.get("NCCL_HARNESS_VERSION") or v.get("harness_version")}
json.dump(out, open(sys.argv[2], "w"), indent=2); print(json.dumps(out))
PY
}

check_versions() {
  python3 - "$SHARED" "$CLUSTER_NODES" <<'PY' | tee "$OUT/version_match.txt"
import json, sys, os
shared, nodes = sys.argv[1], sys.argv[2].split()
keys = ["gpu_model", "gpu_count", "driver", "pytorch", "cuda", "nccl", "harness_version"]
data, missing = {}, []
for n in nodes:
    p = os.path.join(shared, f"versions_{n}.json")
    if os.path.exists(p): data[n] = json.load(open(p))
    else: missing.append(n)
bad = []
for k in keys:
    vals = {json.dumps(d.get(k)) for d in data.values()}
    print(f"{k:22s} {' | '.join(sorted(vals))}")
    if len(vals) > 1: bad.append(k)
    if any(d.get(k) in (None, "", "UNSET") for d in data.values()): bad.append(f"{k}(unset)")
for n in missing: print("INCOMPLETE: no versions from", n)
for k in bad: print("FAIL: mismatch/unset", k)
sys.exit(1 if bad else (2 if missing else 0))
PY
}

case "$ACTION" in
  versions) publish_versions; exit 0;;
  check-versions) check_versions; exit $?;;
  run) ;;
  *) echo "usage: $0 versions|check-versions|run"; exit 2;;
esac

# ------------------------------ run -----------------------------------------
stop_on_prior_failure
R=$(node_rank)
{
  echo "utc=$(ts) node=$NODE_NAME node_rank=$R nnodes=$NNODES nodes=[$CLUSTER_NODES]"
  echo "coordinator=$MASTER_ADDR:$MASTER_PORT profile=$VALIDATION_PROFILE baseline_ref=$BASELINE_REF_NAME ref=$REF_NAME"
  sha256sum "$BASELINE_FILE" "$CONFIG_DIR/perf_reference.env"
  ls -l "$BASELINE_FILE" "$CONFIG_DIR/perf_reference.env"
} > "$OUT/baseline_inputs.txt" 2>&1
cp "$BASELINE_FILE" "$OUT/cluster_baseline.env.snapshot"
bad() { record_result nccl_cluster_member Incomplete "$1" "$OUT"; [[ $R -eq 0 ]] && record_result nccl_cluster Incomplete "$1" "$OUT"; exit 0; }
(( R >= 0 )) || bad "$NODE_NAME not in baseline CLUSTER_NODES"
[[ -n "$MASTER_ADDR" && -n "$MASTER_PORT" && -n "$NPROC_PER_NODE" ]] || bad "baseline file incomplete (MASTER_ADDR/PORT/NPROC_PER_NODE)"
[[ -n "$REF_NAME" && "$BASELINE_REF_NAME" == "$REF_NAME" ]] || bad "BASELINE_REF_NAME ($BASELINE_REF_NAME) != REF_NAME ($REF_NAME) or unset"
[[ -z "${REF_CLUSTER_SIZE_NODES:-}" || "$REF_CLUSTER_SIZE_NODES" == "$NNODES" ]] || bad "cluster reference is for $REF_CLUSTER_SIZE_NODES nodes, baseline cluster has $NNODES"
[[ "$VALIDATION_PROFILE" == "$PROFILE" ]] || bad "baseline profile $VALIDATION_PROFILE != running profile $PROFILE"
[[ -w "$BASELINE_FILE" ]] && log "WARNING: $BASELINE_FILE is writable - chmod 444 after review so membership can't drift"
NGPU=$(nvidia-smi --query-gpu=index --format=csv,noheader | wc -l)
(( NGPU == NPROC_PER_NODE )) || bad "local GPUs $NGPU != NPROC_PER_NODE $NPROC_PER_NODE"
if (( R == 0 )); then
  ip -o addr | grep -qw "$MASTER_ADDR" || bad "coordinator $MASTER_ADDR is not an address on rank-0 node $NODE_NAME"
else
  { ip route get "$MASTER_ADDR"; ping -c 2 -W 2 "$MASTER_ADDR"; } > "$OUT/coordinator_reachability.txt" 2>&1 \
    || log "WARNING: ping to coordinator failed (ICMP may be blocked); torchrun will prove TCP reachability"
fi
# node-level checks must have passed first
for t in node_a_presence node_b_gpu_identity node_c_hca node_d_interconnect node_e_tooling node_g_no_faults dcgm_l3 host_mem_standard; do
  awk -F'\t' -v t="$t" '$2==t && $3=="Pass"{f=1} END{exit !f}' "$RESULTS_TSV" || bad "node-level check $t has not passed in this run"
done
check_versions > /dev/null; vr=$?
(( vr == 0 )) || bad "cross-node version match not clean (see $OUT/version_match.txt)"

if [[ -n "${NCCL_HARNESS_ENTRY:-}" ]]; then MODE=reference; ENTRY="$NCCL_HARNESS_ENTRY"; read -r -a EXTRA <<< "${NCCL_HARNESS_ARGS:-}"
elif [[ "${USE_STANDIN:-0}" == 1 ]]; then MODE=standin; ENTRY="$SCRIPTS_DIR/standin_allreduce.py"; EXTRA=(--label cluster --out "$OUT/result.json")
else bad "reference NCCL harness not configured"; fi

ENVS=(NCCL_DEBUG=INFO NCCL_DEBUG_SUBSYS=INIT,GRAPH,NET,ENV "NCCL_DEBUG_FILE=$OUT/nccl_debug.%h.%p.log")
printf '%s\n' "${ENVS[@]}" > "$OUT/env.txt"; env | grep -E '^(NCCL|UCX|CUDA)_' >> "$OUT/env.txt"
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/hca_before.json" --hcas "${COMPUTE_HCAS:-}" > /dev/null 2>&1
CMD=(torchrun --nnodes="$NNODES" --node_rank="$R" --nproc_per_node="$NPROC_PER_NODE"
     --master_addr="$MASTER_ADDR" --master_port="$MASTER_PORT" "$ENTRY" "${EXTRA[@]}")
echo "${ENVS[*]} ${CMD[*]}" > "$OUT/command.txt"
echo "start_utc=$(ts)" > "$OUT/timestamps.txt"
timeout "${NCCL_TIMEOUT_SECS:-5400}" env "${ENVS[@]}" "${CMD[@]}" > "$OUT/stdout.txt" 2>&1; rc=$?
echo "end_utc=$(ts) exit=$rc" >> "$OUT/timestamps.txt"
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/hca_after.json" --hcas "${COMPUTE_HCAS:-}" > /dev/null 2>&1
python3 "$LIB_DIR/health_snapshot.py" hcadelta "$OUT/hca_before.json" "$OUT/hca_after.json" --out "$OUT/hca_delta.json" > "$OUT/hca_delta.txt" 2>&1
cat "$OUT"/nccl_debug.*.log "$OUT/stdout.txt" > "$OUT/nccl_combined.log" 2>/dev/null

eval_and_record() {  # eval_and_record <test_id> [extra eval args]
  local t="$1"; shift
  python3 "$LIB_DIR/eval_allreduce.py" --result "$OUT/result.json" --nccl-log "$OUT/nccl_combined.log" --path cluster \
     --ranks "$(( NNODES * NPROC_PER_NODE ))" --hca-delta "$OUT/hca_delta.json" "$@" > "$OUT/eval_$t.txt" 2>&1
  local e=$?
  (( rc != 0 && e == 0 )) && { echo "INCOMPLETE: launcher exit $rc (timeout=124)" >> "$OUT/eval_$t.txt"; e=2; }
  local why; why="$(grep -h -e FAIL -e INCOMPLETE "$OUT/eval_$t.txt" | head -3 | tr '\n' ' ')"
  case $e in 0) record_result "$t" Pass "$(grep -h '16GiB busbw' "$OUT/eval_$t.txt") nodes=$NNODES" "$OUT";;
             1) record_result "$t" Fail "$why" "$OUT";; *) record_result "$t" Incomplete "$why" "$OUT";; esac
}
eval_and_record nccl_cluster_member --member-only
if (( R == 0 )); then
  [[ $MODE == reference && -n "${NCCL_RESULT_ADAPTER:-}" ]] && $NCCL_RESULT_ADAPTER "$OUT/stdout.txt" "$OUT/result.json" > "$OUT/adapter.log" 2>&1
  eval_and_record nccl_cluster --ref "${REF_CLUSTER_BUSBW_GBPS:-}"
  echo "NOTE: cluster Pass also requires nccl_cluster_member=Pass on EVERY node (05_collect_evidence.sh cluster)" >> "$OUT/eval_nccl_cluster.txt"
fi
