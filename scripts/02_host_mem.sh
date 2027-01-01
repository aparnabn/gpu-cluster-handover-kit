#!/usr/bin/env bash
# =============================================================================
# 02_host_mem.sh  -  Host-memory pattern test
#
#   Standard: "limited host-memory pattern test covering a. Stuck Address,
#              b. Random Value, c. Compare XOR"
#   Deep    : additionally "one full default host-memory pattern pass"
#             (run with  VALIDATION_PROFILE=Deep  or  ./02_host_mem.sh full)
#   Both    : workers "collectively request at least ninety percent of
#             MemAvailable, measured immediately before the host-memory test";
#             every worker must lock its allocation, complete every pattern,
#             report the actual tested allocation, and exit successfully.
#
# TOOL CHOICE (honest mapping): "Stuck Address", "Random Value" and "Compare XOR"
# are the literal test names printed by **memtester** (pyropus.ca). memtester
# always runs Stuck Address; MEMTESTER_TEST_MASK selects the other tests by bit
# index (bits can change between releases), so this script PROVES the mask on a
# tiny 4 MB dry run and refuses to continue unless exactly those three names
# appear. stressapptest / stress-ng do NOT print these pattern names, so they
# would need written approval as a substitute - not used here.
#
# Needs root (mlock) and memtester >= 4.3 (MEMTESTER_TEST_MASK support).
# Install memtester BEFORE the validation window (package install is not done here).
#
# Usage:  sudo ./02_host_mem.sh            # Standard (3 patterns)
#         sudo ./02_host_mem.sh full       # Deep full default pass
# Tunables: MEM_PCT (default 90, never below 90), MEM_WORKERS (default = 2 x NUMA nodes)
# Writes:  evidence/<RUN_ID>/<node>/02_host_mem_<mode>/
# Records: host_mem_standard | host_mem_full
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
MODE="${1:-standard}"; [[ "$MODE" == full ]] || MODE=standard
TEST_ID="host_mem_$MODE"
stop_on_prior_failure
OUT="$EVD/02_host_mem_$MODE"; mkdir -p "$OUT"
log "== 02_host_mem ($MODE) -> $OUT"

[[ $EUID -eq 0 ]] || { record_result "$TEST_ID" Incomplete "must run as root so memtester can mlock" "$OUT"; exit 0; }
have memtester || { record_result "$TEST_ID" Incomplete "memtester not installed" "$OUT"; exit 0; }
capture "$OUT/memtester_version.txt" bash -c 'memtester 2>&1 | head -3'

# --- Standard: build + PROVE the mask for Random Value + Compare XOR ----------
MASK=""
if [[ "$MODE" == standard ]]; then
  MASK="${MEMTESTER_MASK_OVERRIDE:-0x3}"   # memtester 4.x tests[] order: 0=Random Value, 1=Compare XOR
  MEMTESTER_TEST_MASK=$MASK memtester 4M 1 > "$OUT/mask_dryrun.txt" 2>&1
  got=$(grep -oE "^ *(Stuck Address|Random Value|Compare [A-Z]+|Sequential Increment|Solid Bits|Block Sequential|Checkerboard|Bit Spread|Bit Flip|Walking (Ones|Zeroes)|(8|16)-bit Writes)" "$OUT/mask_dryrun.txt" | sed 's/^ *//' | sort -u | paste -sd,)
  if [[ "$got" != "Compare XOR,Random Value,Stuck Address" ]]; then
    record_result "$TEST_ID" Incomplete "memtester mask $MASK selected [$got], not exactly Stuck Address/Random Value/Compare XOR - set MEMTESTER_MASK_OVERRIDE for this memtester version" "$OUT/mask_dryrun.txt"
    exit 0
  fi
  log "mask $MASK verified -> $got"
fi

# --- Sizing: >= 90% of MemAvailable measured right now ----------------------
PCT="${MEM_PCT:-90}"; (( PCT < 90 )) && PCT=90
NUMA_NODES=$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l); (( NUMA_NODES < 1 )) && NUMA_NODES=1
WORKERS="${MEM_WORKERS:-$(( NUMA_NODES * 2 ))}"
AVAIL_KB=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
TARGET_KB=$(( (AVAIL_KB * PCT + 99) / 100 ))
PER_MB=$(( (TARGET_KB / WORKERS + 1023) / 1024 ))
REQ_TOTAL_KB=$(( PER_MB * 1024 * WORKERS ))
{
  echo "measured_utc=$(ts)"; echo "MemAvailable_kB=$AVAIL_KB"; echo "pct=$PCT"; echo "target_kB=$TARGET_KB"
  echo "workers=$WORKERS numa_nodes=$NUMA_NODES per_worker_MB=$PER_MB requested_total_kB=$REQ_TOTAL_KB"
  echo "requested_pct_of_avail=$(awk -v r=$REQ_TOTAL_KB -v a=$AVAIL_KB 'BEGIN{printf "%.2f", 100*r/a}')"
  echo "ulimit_l=$(ulimit -l)"; echo "overcommit=$(cat /proc/sys/vm/overcommit_memory)"
} > "$OUT/allocation_plan.txt"
cat "$OUT/allocation_plan.txt" >&2
cp /proc/meminfo "$OUT/meminfo_before.txt"

python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_before.json" > /dev/null 2>&1
echo "start_utc=$(ts)" > "$OUT/timestamps.txt"
pids=()
for ((w=0; w<WORKERS; w++)); do
  node=$(( w % NUMA_NODES ))
  pre=(); have numactl && pre=(numactl --cpunodebind="$node" --membind="$node")
  if [[ -n "$MASK" ]]; then
    ( MEMTESTER_TEST_MASK=$MASK "${pre[@]}" memtester "${PER_MB}M" 1 > "$OUT/worker_$w.log" 2>&1; echo $? > "$OUT/worker_$w.rc" ) &
  else
    ( "${pre[@]}" memtester "${PER_MB}M" 1 > "$OUT/worker_$w.log" 2>&1; echo $? > "$OUT/worker_$w.rc" ) &
  fi
  pids+=($!)
done
wait "${pids[@]}"
echo "end_utc=$(ts)" >> "$OUT/timestamps.txt"
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_after.json" > /dev/null 2>&1
python3 "$LIB_DIR/health_snapshot.py" compare "$OUT/health_before.json" "$OUT/health_after.json" --out "$OUT/health_delta.json" > "$OUT/health_delta.txt" 2>&1; H=$?

# --- Evaluate every worker ----------------------------------------------------
python3 - "$OUT" "$WORKERS" "$PER_MB" "$MODE" "$AVAIL_KB" <<'PY' > "$OUT/worker_summary.txt" 2>&1
import re, sys, os
out, n, per, mode, avail = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
need = ["Stuck Address", "Random Value", "Compare XOR"]
full = need + ["Compare SUB", "Compare MUL", "Compare DIV", "Compare OR", "Compare AND",
               "Sequential Increment", "Solid Bits", "Block Sequential", "Checkerboard",
               "Bit Spread", "Bit Flip", "Walking Ones", "Walking Zeroes"]
# 8-bit / 16-bit Writes only exist when memtester was built with TEST_NARROW_WRITES; checked if present.
want = need if mode == "standard" else full
fail, inc, tested_mb = [], [], 0
for w in range(n):
    log = open(f"{out}/worker_{w}.log", errors="replace").read().replace("\b", "")
    rc = open(f"{out}/worker_{w}.rc").read().strip() if os.path.exists(f"{out}/worker_{w}.rc") else "missing"
    m = re.findall(r"got\s+(\d+)MB", log); got = int(m[-1]) if m else 0
    locked = "locked." in log and "not locked" not in log.lower()
    tested_mb += got
    status = []
    if got < per: inc.append(f"worker {w}: allocation shortfall got {got}MB < requested {per}MB"); status.append("SHORT")
    if not locked: inc.append(f"worker {w}: allocation not mlocked"); status.append("UNLOCKED")
    extra = [p for p in ("8-bit Writes", "16-bit Writes") if mode != "standard" and p in log]
    for p in want + extra:
        # progress text (setting/testing, spinner) sits between ':' and the final 'ok'
        mm = re.search(rf"^\s*{re.escape(p)}\s*:(.*)$", log, re.M)
        if not mm: inc.append(f"worker {w}: pattern '{p}' result missing"); status.append(f"MISSING:{p}")
        elif "FAILURE" in mm.group(1): fail.append(f"worker {w}: {p} FAILURE"); status.append(f"FAIL:{p}")
        elif not mm.group(1).rstrip().endswith("ok"): inc.append(f"worker {w}: {p} did not finish"); status.append(f"UNFINISHED:{p}")
    if "FAILURE" in log: fail.append(f"worker {w}: comparison FAILURE in log")
    if rc != "0":
        (fail if rc in ("2", "4", "6") else inc).append(f"worker {w}: exit {rc}")
    print(f"worker {w}: requested={per}MB tested={got}MB locked={locked} rc={rc} {' '.join(status) or 'OK'}")
pct = 100.0 * tested_mb * 1024 / avail
print(f"total_tested_MB={tested_mb} = {pct:.2f}% of MemAvailable at start")
if pct < 90: inc.append(f"actual tested allocation {pct:.2f}% < 90% of MemAvailable")
for x in fail: print("FAIL:", x)
for x in inc: print("INCOMPLETE:", x)
sys.exit(1 if fail else (2 if inc else 0))
PY
W=$?
if (( W == 1 || H == 1 )); then
  record_result "$TEST_ID" Fail "$(grep -h -m3 FAIL "$OUT/worker_summary.txt" "$OUT/health_delta.txt" | tr '\n' ' ')" "$OUT"
elif (( W != 0 || H != 0 )); then
  record_result "$TEST_ID" Incomplete "$(grep -h -m3 -e INCOMPLETE -e REVIEW "$OUT/worker_summary.txt" "$OUT/health_delta.txt" | tr '\n' ' ')" "$OUT"
else
  record_result "$TEST_ID" Pass "$(grep total_tested "$OUT/worker_summary.txt"); all workers locked, all patterns ok" "$OUT/worker_summary.txt"
fi
