#!/usr/bin/env bash
# =============================================================================
# 01_dcgm_l3.sh  -  One complete NVIDIA DCGM Level 3 diagnostic with basic GPU
#                   memory test enabled
#
# Exact command:  dcgmi diag -r 3 -j --parameters memory.is_allowed=true
#
# Safety: uses the INSTALLED DCGM. Never upgrades DCGM, never restarts
# nv-hostengine or any service. If DCGM isn't running, this records
# Incomplete and stops - fixing DCGM is a separate, change-controlled action.
# No subtest is disabled.
#
# Writes: evidence/<RUN_ID>/<node>/01_dcgm_l3/{dcgm_l3.json, parse.txt, gpu_samples.csv, health_*}
# Records: dcgm_l3
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
need_root_warn
stop_on_prior_failure
OUT="$EVD/01_dcgm_l3"; mkdir -p "$OUT"
log "== 01_dcgm_l3 -> $OUT"

if ! have dcgmi; then record_result dcgm_l3 Incomplete "dcgmi not installed" "$OUT"; exit 0; fi
capture "$OUT/dcgmi_version.txt"   dcgmi --version
capture "$OUT/dcgmi_discovery.txt" dcgmi discovery -l
if ! grep -q "GPU" "$OUT/dcgmi_discovery.txt"; then
  record_result dcgm_l3 Incomplete "DCGM host engine not reachable (dcgmi discovery failed). Not restarting it per the safety rules - escalate." "$OUT/dcgmi_discovery.txt"
  exit 0
fi
# Optional: note if a newer DCGM exists - warning only, never acted on.
echo "DCGM version check is informational only; validation uses installed version." > "$OUT/dcgm_version_note.txt"

GPUS=$(nvidia-smi --query-gpu=index --format=csv,noheader | paste -sd,)
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_before.json" > /dev/null 2>&1
bash "$LIB_DIR/gpu_sampler.sh" start "$OUT/gpu_samples.csv"
START=$(ts); echo "start_utc=$START" > "$OUT/timestamps.txt"

# --- THE REQUIRED COMMAND ---------------------------------------------------
dcgmi diag -r 3 -j --parameters memory.is_allowed=true > "$OUT/dcgm_l3.json" 2> "$OUT/dcgm_l3.stderr"
DCGM_RC=$?
# ---------------------------------------------------------------------------
echo "end_utc=$(ts)" >> "$OUT/timestamps.txt"; echo "dcgmi_exit=$DCGM_RC" >> "$OUT/timestamps.txt"
bash "$LIB_DIR/gpu_sampler.sh" stop "$OUT/gpu_samples.csv"
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_after.json" > /dev/null 2>&1

python3 "$LIB_DIR/parse_dcgm.py" "$OUT/dcgm_l3.json" --gpus "$GPUS" > "$OUT/parse.txt" 2>&1; P=$?
python3 "$LIB_DIR/health_snapshot.py" compare "$OUT/health_before.json" "$OUT/health_after.json" --out "$OUT/health_delta.json" > "$OUT/health_delta.txt" 2>&1; H=$?
python3 "$LIB_DIR/health_snapshot.py" samples "$OUT/gpu_samples.csv" > "$OUT/samples_check.txt" 2>&1; S=$?

# A successful process exit alone is insufficient - we require parse+health+samples.
if (( P == 1 || H == 1 || S == 1 )); then
  record_result dcgm_l3 Fail "parse=$P health=$H samples=$S; $(grep -h -m3 FAIL "$OUT/parse.txt" "$OUT/health_delta.txt" | tr '\n' ' ') $(head -2 "$OUT/samples_check.txt" | tr '\n' ' ')" "$OUT"
elif (( P != 0 || H != 0 || S != 0 || DCGM_RC != 0 )); then
  record_result dcgm_l3 Incomplete "dcgmi_exit=$DCGM_RC parse=$P health=$H samples=$S; $(grep -h -m3 -e INCOMPLETE -e REVIEW "$OUT/parse.txt" "$OUT/health_delta.txt" | tr '\n' ' ')" "$OUT"
else
  record_result dcgm_l3 Pass "all L3 subtests Pass on GPUs $GPUS; no XID/ECC/remap/thermal/power-brake/GPU loss" "$OUT/dcgm_l3.json"
fi
