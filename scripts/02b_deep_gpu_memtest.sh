#!/usr/bin/env bash
# =============================================================================
# 02b_deep_gpu_memtest.sh  -  DEEP PROFILE ONLY: DCGM GPU memtest patterns 0-10
#                             as ELEVEN SEPARATE invocations
#
# Requirement: each invocation must (a) select one specific pattern, (b) request
# sixty seconds for that pattern, (c) include every GPU, (d) pass on every GPU.
# "A combined or unverified memtest command does not establish that all eleven
# patterns were completed."  Deep is never started automatically - you must
# set VALIDATION_PROFILE=Deep deliberately.
#
# PARAMETER NAMES - verified against NVIDIA DCGM docs ("Memtest Diagnostic",
# docs.nvidia.com/datacenter/dcgm/latest/user-guide/diag-cuda-mats.html, checked at authoring time):
#   plugin "memtest" (level 4 / `-r 4`, DCGM >= 2.4.0)
#   memtest.test0 ... memtest.test10   boolean  (defaults: test7=true, test10=true, others false)
#   memtest.test_duration              seconds  (default 600)
# NVIDIA's own example:  dcgmi diag -r 4 -p memtest.test0=true\;memtest.test7=false\;memtest.test10=false\;memtest.test_duration=60
#
# STILL VERIFY ON THE NODE before the window (DCGM version-dependent):
#   1) `dcgmi diag -r memtest ...` (run by plugin name) is accepted by YOUR dcgmi.
#      If not, set MEMTEST_RUN_SPEC=4 - but note `-r 4` may also run other level-4
#      plugins on newer DCGM; record that in the evidence.
#   2) The JSON reports a "memtest" result per GPU (parse.txt shows this).
#   3) Run `dcgmi diag -r memtest -p memtest.test0=true\;memtest.test7=false\;memtest.test10=false\;memtest.test_duration=60`
#      once on a spare node and confirm the output names Test0 only.
# Each pattern explicitly sets ALL eleven flags so defaults (test7/test10=true) can't leak in.
#
# Safety: installed DCGM only; no upgrades, no service restarts.
# Writes:  evidence/<RUN_ID>/<node>/02b_gpu_memtest/pattern_<N>.json ...
# Records: gpu_memtest_p0 ... gpu_memtest_p10 and gpu_memtest_all
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
if [[ "$PROFILE" != "Deep" ]]; then
  log "VALIDATION_PROFILE=$PROFILE - Deep memtest not applicable. Set VALIDATION_PROFILE=Deep to run ."
  exit 0
fi
stop_on_prior_failure
OUT="$EVD/02b_gpu_memtest"; mkdir -p "$OUT"
RUN_SPEC="${MEMTEST_RUN_SPEC:-memtest}"
DUR="${MEMTEST_SECONDS:-60}"; [[ "$DUR" == 60 ]] || log "WARNING: profile asks for 60s per pattern; you set $DUR"
have dcgmi || { record_result gpu_memtest_all Incomplete "dcgmi missing" "$OUT"; exit 0; }
GPUS=$(nvidia-smi --query-gpu=index --format=csv,noheader | paste -sd,)
capture "$OUT/dcgmi_version.txt" dcgmi --version
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_before.json" > /dev/null 2>&1
bash "$LIB_DIR/gpu_sampler.sh" start "$OUT/gpu_samples.csv"

overall=Pass
for N in $(seq 0 10); do
  params=""
  for k in $(seq 0 10); do
    [[ $k -eq $N ]] && v=true || v=false
    params+="memtest.test$k=$v;"
  done
  params+="memtest.test_duration=$DUR"
  echo "pattern=$N start_utc=$(ts) cmd: dcgmi diag -r $RUN_SPEC -i $GPUS -j -p '$params'" >> "$OUT/commands.txt"
  # -i <all gpu ids> makes "every GPU" explicit
  dcgmi diag -r "$RUN_SPEC" -i "$GPUS" -j -p "$params" > "$OUT/pattern_$N.json" 2> "$OUT/pattern_$N.stderr"
  rc=$?
  echo "pattern=$N end_utc=$(ts) exit=$rc" >> "$OUT/commands.txt"
  python3 "$LIB_DIR/parse_dcgm.py" "$OUT/pattern_$N.json" --gpus "$GPUS" --require memtest > "$OUT/pattern_$N.parse.txt" 2>&1
  case $? in
    0) [[ $rc -eq 0 ]] && record_result "gpu_memtest_p$N" Pass "memtest test$N ${DUR}s pass on GPUs $GPUS" "$OUT/pattern_$N.json" \
                      || { record_result "gpu_memtest_p$N" Incomplete "parsed Pass but dcgmi exit=$rc" "$OUT/pattern_$N.stderr"; overall=Incomplete; } ;;
    1) record_result "gpu_memtest_p$N" Fail "$(grep -m2 FAIL "$OUT/pattern_$N.parse.txt" | tr '\n' ' ')" "$OUT/pattern_$N.json"; overall=Fail ;;
    *) record_result "gpu_memtest_p$N" Incomplete "$(grep -m2 INCOMPLETE "$OUT/pattern_$N.parse.txt" | tr '\n' ' ')" "$OUT/pattern_$N.json"; [[ $overall == Pass ]] && overall=Incomplete ;;
  esac
  # Rule: a failed/incomplete required check stops subsequent stress stages
  if [[ $overall != Pass && "${FORCE_CONTINUE:-0}" != 1 ]]; then log "stopping memtest sequence after pattern $N ($overall)"; break; fi
done
bash "$LIB_DIR/gpu_sampler.sh" stop "$OUT/gpu_samples.csv"
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_after.json" > /dev/null 2>&1
python3 "$LIB_DIR/health_snapshot.py" compare "$OUT/health_before.json" "$OUT/health_after.json" --out "$OUT/health_delta.json" > "$OUT/health_delta.txt" 2>&1; H=$?
(( H == 1 )) && overall=Fail
(( H == 2 )) && [[ $overall == Pass ]] && overall=Incomplete
done_n=$(awk -F'\t' '$2 ~ /^gpu_memtest_p/ && $3=="Pass"' "$RESULTS_TSV" | wc -l)
record_result gpu_memtest_all "$overall" "$done_n/11 patterns passed this run; health delta rc=$H" "$OUT"
