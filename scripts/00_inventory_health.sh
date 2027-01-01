#!/usr/bin/env bash
# =============================================================================
# 00_inventory_health.sh  -  Node readiness pre-checks (items a-h) and
#                            before/after health evidence
#
# Usage:
#   sudo ./00_inventory_health.sh pre     # inventory + initial health, BEFORE any test
#   sudo ./00_inventory_health.sh post    # final health, AFTER all tests; diffs vs pre
#
# READ-ONLY. Runs nvidia-smi queries, ibstat/ibv_devinfo, lspci, dmesg/journalctl,
# reads /sys. Does not reset GPUs, restart services, touch DCGM, SSH keys or firewalls.
# Run as root so dmesg, lspci LnkSta and full counters are readable.
#
# Writes to: evidence/<RUN_ID>/<node>/00_<phase>/...
# Records:   node_a_presence ... node_g_no_faults (pre), final_health (post)
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
PHASE="${1:-pre}"
[[ "$PHASE" == pre || "$PHASE" == post ]] || { echo "usage: $0 pre|post"; exit 2; }
need_root_warn
load_env_file "$CONFIG_DIR/expected_hardware.env" || true
OUT="$EVD/00_$PHASE"; mkdir -p "$OUT"
log "== 00_inventory_health ($PHASE) profile=$PROFILE run=$RUN_ID -> $OUT"

# ---------- raw evidence (always captured, both phases) ----------------------
capture "$OUT/nvidia-smi_q.txt"          nvidia-smi -q
capture "$OUT/nvidia-smi_ecc.txt"        nvidia-smi -q -d ECC
capture "$OUT/nvidia-smi_row_remap.txt"  nvidia-smi -q -d ROW_REMAPPER
capture "$OUT/nvidia-smi_perf.txt"       nvidia-smi -q -d PERFORMANCE
capture "$OUT/gpu_inventory.csv"         nvidia-smi --query-gpu=index,name,serial,uuid,pci.bus_id,vbios_version,driver_version --format=csv
capture "$OUT/nvidia-smi_topo.txt"       nvidia-smi topo -m
capture "$OUT/nvlink_status.txt"         nvidia-smi nvlink -s
capture "$OUT/nvlink_errors.txt"         nvidia-smi nvlink -e
capture "$OUT/compute_apps.csv"          nvidia-smi --query-compute-apps=pid,process_name,gpu_uuid,used_memory --format=csv
capture "$OUT/ibstat.txt"                ibstat
capture "$OUT/ibv_devinfo_v.txt"         ibv_devinfo -v
capture "$OUT/ibdev2netdev.txt"          ibdev2netdev -v
capture "$OUT/lspci_mellanox_vvv.txt"    lspci -vvv -d 15b3:
capture "$OUT/lspci_nvidia_vvv.txt"      lspci -vvv -d 10de:
capture "$OUT/ip_link_stats.txt"         ip -s -s link
capture "$OUT/kernel_xid.txt"            bash -c 'dmesg -T 2>/dev/null | grep -i "NVRM: Xid" || journalctl -k -b --no-pager | grep -i "NVRM: Xid" || echo "no XID lines"'
capture "$OUT/kernel_hw_errors.txt"      bash -c 'dmesg -T 2>/dev/null | grep -Ei "Hardware Error|mce:|EDAC|AER:|PCIe Bus Error" || echo "no matching lines"'
capture "$OUT/fabricmanager.txt"         bash -c 'systemctl is-active nvidia-fabricmanager 2>&1; nvidia-smi -q | grep -A3 -i "^ *Fabric"'
capture "$OUT/lscpu.txt"                 lscpu
capture "$OUT/meminfo.txt"               cat /proc/meminfo
capture "$OUT/lsblk.txt"                 lsblk -o NAME,MODEL,SERIAL,SIZE,TYPE,MOUNTPOINT
capture "$OUT/numa.txt"                  numactl -H
capture "$OUT/top_cpu_procs.txt"         bash -c 'ps -eo pid,user,pcpu,pmem,etime,comm --sort=-pcpu | head -30'
python3 "$LIB_DIR/health_snapshot.py" snapshot --out "$OUT/health_snapshot.json" --hcas "${COMPUTE_HCAS:-}" > "$OUT/health_snapshot.log" 2>&1

# Per-port HCA counters
for d in /sys/class/infiniband/*/ports/*; do
  [[ -d "$d" ]] || continue
  echo "== $d state=$(cat "$d/state" 2>/dev/null) rate=$(cat "$d/rate" 2>/dev/null) layer=$(cat "$d/link_layer" 2>/dev/null)"
  for c in "$d"/counters/* "$d"/hw_counters/*; do [[ -f "$c" ]] && echo "$(basename "$c") $(cat "$c" 2>/dev/null)"; done
done > "$OUT/hca_counters.txt" 2>&1

# ---------- versions  --------------------------------
python3 - "$OUT/versions.json" <<'PY' > "$OUT/versions.log" 2>&1
import json, subprocess, sys, shutil, re
def sh(c):
    try: return subprocess.run(c, shell=True, capture_output=True, text=True, timeout=60).stdout.strip()
    except Exception as e: return f"ERR {e}"
v = {}
v["driver"] = sh("nvidia-smi --query-gpu=driver_version --format=csv,noheader | sort -u")
m = re.search(r"CUDA Version:\s*([\d.]+)", sh("nvidia-smi")); v["cuda_driver_api"] = m.group(1) if m else ""
v["nvcc"] = sh("nvcc --version | tail -2 | tr '\n' ' '") if shutil.which("nvcc") else "not installed"
try:
    import torch
    v["pytorch"] = torch.__version__; v["torch_cuda"] = torch.version.cuda
    n = torch.cuda.nccl.version(); v["nccl_torch"] = ".".join(map(str, n)) if isinstance(n, tuple) else str(n)
    v["torch_cuda_available"] = torch.cuda.is_available(); v["torch_gpu_count"] = torch.cuda.device_count()
except Exception as e:
    v["pytorch"] = f"ERROR: {e}"
v["nccl_system_libs"] = sh("ldconfig -p | grep -o 'libnccl.so[.0-9]*' | sort -u | tr '\n' ' '")
v["dcgmi"] = sh("dcgmi --version 2>&1 | head -5 | tr '\n' ' '") if shutil.which("dcgmi") else "not installed"
v["nv_hostengine"] = sh("nv-hostengine --version 2>&1 | head -3 | tr '\n' ' '") if shutil.which("nv-hostengine") else "not found"
v["dcgm_operational"] = "yes" if shutil.which("dcgmi") and "GPU" in sh("dcgmi discovery -l 2>&1") else "no"
v["ofed"] = sh("ofed_info -s 2>/dev/null") or sh("modinfo mlx5_core 2>/dev/null | grep ^version")
v["rdma_tools"] = {t: bool(shutil.which(t)) for t in ["ibstat", "ibv_devinfo", "ib_write_bw", "perfquery"]}
v["kernel"] = sh("uname -r"); v["os"] = sh(". /etc/os-release; echo $PRETTY_NAME")
v["harness_version"] = sh("echo ${NCCL_HARNESS_VERSION:-}") or "UNSET"
json.dump(v, open(sys.argv[1], "w"), indent=2); print(json.dumps(v, indent=2))
PY

# ---------- POST phase: diff against PRE and stop ----------------------------
if [[ "$PHASE" == post ]]; then
  PRE="$EVD/00_pre/health_snapshot.json"
  if [[ ! -f "$PRE" ]]; then
    record_result final_health Incomplete "no pre-test snapshot to compare against" "$OUT"
    exit 0
  fi
  python3 "$LIB_DIR/health_snapshot.py" compare "$PRE" "$OUT/health_snapshot.json" --out "$OUT/health_delta.json" > "$OUT/health_delta.txt" 2>&1
  rc=$?
  case $rc in
    0) record_result final_health Pass "no new XID/ECC/row-remap/thermal/power-brake/HCA errors vs pre" "$OUT/health_delta.txt";;
    1) record_result final_health Fail "$(grep -m3 FAIL "$OUT/health_delta.txt" | tr '\n' ' ')" "$OUT/health_delta.txt";;
    *) record_result final_health Incomplete "$(grep -m3 REVIEW "$OUT/health_delta.txt" | tr '\n' ' ')" "$OUT/health_delta.txt";;
  esac
  exit 0
fi

# ---------- PRE phase: Node readiness a-g ------------------------------
# (a) presence / visibility
ngpu=$(nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null | wc -l)
nib=$(grep -l -x "InfiniBand" /sys/class/infiniband/*/ports/*/link_layer 2>/dev/null | wc -l)
if [[ -z "$EXPECTED_GPU_COUNT" || -z "$EXPECTED_HCA_COUNT" ]]; then
  record_result node_a_presence Incomplete "EXPECTED_GPU_COUNT/EXPECTED_HCA_COUNT not set in expected_hardware.env (gpus=$ngpu ib_ports=$nib)" "$OUT/gpu_inventory.csv"
elif (( ngpu == EXPECTED_GPU_COUNT && nib >= EXPECTED_HCA_COUNT )); then
  record_result node_a_presence Pass "gpus=$ngpu ib_ports=$nib (CPU/mem/storage/NIC listings in lscpu/meminfo/lsblk/ip_link - review vs expected spec)" "$OUT"
else
  record_result node_a_presence Fail "gpus=$ngpu (expect $EXPECTED_GPU_COUNT) ib_ports=$nib (expect $EXPECTED_HCA_COUNT)" "$OUT"
fi

# (b) GPU quantity, model, serial, UUID vs expected spec
python3 - "$OUT/gpu_inventory.csv" "${EXPECTED_SERIALS_FILE:-}" "${EXPECTED_GPU_MODEL:-}" "$REPO_ROOT" > "$OUT/node_b_check.txt" 2>&1 <<'PY'
import csv, sys, os
inv, exp, model, root = sys.argv[1:5]
rows = [r for r in csv.reader(l for l in open(inv) if not l.startswith("#")) if r]
hdr, rows = [h.strip() for h in rows[0]], rows[1:]
recs = [dict(zip(hdr, [c.strip() for c in r])) for r in rows if len(r) == len(hdr)]
problems, incomplete = [], []
if not model: incomplete.append("EXPECTED_GPU_MODEL unset")
else:
    for r in recs:
        if model not in r.get("name", ""): problems.append(f"GPU {r['index']} model '{r['name']}' != '{model}'")
if not exp: incomplete.append("EXPECTED_SERIALS_FILE unset")
else:
    p = exp if os.path.isabs(exp) else os.path.join(root, exp)
    if not os.path.exists(p): incomplete.append(f"serials file {p} missing")
    else:
        want = [l.strip().split(",") for l in open(p) if l.strip() and not l.startswith("#")]
        ws = {w[0] for w in want}; wu = {w[1] for w in want if len(w) > 1}
        have_s = {r.get("serial") for r in recs}; have_u = {r.get("uuid") for r in recs}
        for s in ws - have_s: problems.append(f"Expected serial {s} not present")
        for s in have_s - ws: problems.append(f"serial {s} present but not in expected spec")
        for u in wu - have_u: problems.append(f"Expected UUID {u} not present")
for x in problems: print("FAIL:", x)
for x in incomplete: print("INCOMPLETE:", x)
sys.exit(1 if problems else (2 if incomplete else 0))
PY
case $? in 0) record_result node_b_gpu_identity Pass "GPU count/model/serial/UUID match expected spec" "$OUT/node_b_check.txt";;
           1) record_result node_b_gpu_identity Fail "$(head -3 "$OUT/node_b_check.txt" | tr '\n' ' ')" "$OUT/node_b_check.txt";;
           *) record_result node_b_gpu_identity Incomplete "$(head -3 "$OUT/node_b_check.txt" | tr '\n' ' ')" "$OUT/node_b_check.txt";; esac

# (c) HCA quantity, model, port state, link width, link rate
{
  bad=0; inc=0
  [[ -n "$EXPECTED_IB_RATE" ]] || { echo "INCOMPLETE: EXPECTED_IB_RATE unset"; inc=1; }
  for d in /sys/class/infiniband/*/ports/*; do
    [[ -d "$d" ]] || continue
    dev=$(echo "$d" | cut -d/ -f5)
    [[ -n "$COMPUTE_HCAS" && " $COMPUTE_HCAS " != *" $dev "* ]] && continue
    [[ "$(cat "$d/link_layer" 2>/dev/null)" == "InfiniBand" ]] || continue
    st=$(cat "$d/state"); ph=$(cat "$d/phys_state"); rt=$(cat "$d/rate")
    echo "$dev port $(basename "$d"): state=$st phys=$ph rate=$rt"
    [[ "$st" == *ACTIVE* && "$ph" == *LinkUp* ]] || { echo "FAIL: $dev not ACTIVE/LinkUp"; bad=1; }
    [[ -z "$EXPECTED_IB_RATE" || "$rt" == "$EXPECTED_IB_RATE"* ]] || { echo "FAIL: $dev rate $rt != $EXPECTED_IB_RATE"; bad=1; }
  done
  if [[ -n "$EXPECTED_HCA_PCIE_WIDTH" ]]; then
    if grep -q "LnkSta:" "$OUT/lspci_mellanox_vvv.txt"; then
      grep -E "^[0-9a-f]+:|LnkSta:" "$OUT/lspci_mellanox_vvv.txt"
      if grep "LnkSta:" "$OUT/lspci_mellanox_vvv.txt" | grep -v -q "Width $EXPECTED_HCA_PCIE_WIDTH"; then echo "FAIL: HCA PCIe width not $EXPECTED_HCA_PCIE_WIDTH on some function (check downgraded entries)"; bad=1; fi
      if [[ -n "$EXPECTED_HCA_PCIE_SPEED" ]] && grep "LnkSta:" "$OUT/lspci_mellanox_vvv.txt" | grep -v -q "Speed $EXPECTED_HCA_PCIE_SPEED"; then echo "FAIL: HCA PCIe speed not $EXPECTED_HCA_PCIE_SPEED on some function"; bad=1; fi
    else echo "INCOMPLETE: lspci LnkSta unreadable (run as root)"; inc=1; fi
  else echo "INCOMPLETE: EXPECTED_HCA_PCIE_WIDTH unset"; inc=1; fi
  [[ -n "$EXPECTED_HCA_MODEL" ]] && { grep -q "$EXPECTED_HCA_MODEL" "$OUT/lspci_mellanox_vvv.txt" "$OUT/ibv_devinfo_v.txt" || { echo "FAIL: HCA model $EXPECTED_HCA_MODEL not found"; bad=1; }; }
  echo "bad=$bad inc=$inc"
} > "$OUT/node_c_check.txt" 2>&1
if grep -q "^bad=1" "$OUT/node_c_check.txt"; then record_result node_c_hca Fail "$(grep -m3 FAIL "$OUT/node_c_check.txt" | tr '\n' ' ')" "$OUT/node_c_check.txt"
elif grep -q "inc=1" "$OUT/node_c_check.txt"; then record_result node_c_hca Incomplete "$(grep -m3 INCOMPLETE "$OUT/node_c_check.txt" | tr '\n' ' ')" "$OUT/node_c_check.txt"
else record_result node_c_hca Pass "all compute HCA ports ACTIVE/LinkUp at expected rate and PCIe width" "$OUT/node_c_check.txt"; fi

# (d) interconnects without material errors: NVLink, NVSwitch/Fabric Manager, PCIe AER, Ethernet
{
  bad=0
  have nvidia-smi || echo "INCOMPLETE: nvidia-smi unavailable - interconnect state unknown"
  grep -q "^# exit: 0" "$OUT/nvlink_status.txt" || echo "INCOMPLETE: nvidia-smi nvlink -s did not complete (NVLink unverified; if the spec has no NVLink, note it)"
  grep -qi "inactive" "$OUT/nvlink_status.txt" && { echo "FAIL: inactive NVLink lanes"; bad=1; }
  # Fabric state on NVSwitch systems should be Completed/Success
  if grep -qi "State *: *In Progress\|Status *: *Fail\|State *: *Not Started" "$OUT/fabricmanager.txt"; then echo "FAIL: GPU fabric not Completed/Success"; bad=1; fi
  grep -Eiq "AER:.*(Fatal|Uncorrected)" "$OUT/kernel_hw_errors.txt" && { echo "FAIL: PCIe AER fatal/uncorrected in kernel log"; bad=1; }
  # GPU PCIe max link vs expectation
  if [[ -n "$EXPECTED_GPU_PCIE_WIDTH" ]]; then
    nvidia-smi --query-gpu=index,pcie.link.gen.max,pcie.link.width.max --format=csv,noheader | while IFS=, read -r i g w; do
      [[ "${w// /}" == "$EXPECTED_GPU_PCIE_WIDTH" ]] || echo "FAIL: GPU $i PCIe width max $w"; done
  fi
  echo "NVLink error counters: review $OUT/nvlink_errors.txt (non-zero replay/recovery/CRC = investigate)"
  echo "bad=$bad"
} > "$OUT/node_d_check.txt" 2>&1
if grep -q "FAIL" "$OUT/node_d_check.txt"; then record_result node_d_interconnect Fail "$(grep -m3 FAIL "$OUT/node_d_check.txt" | tr '\n' ' ')" "$OUT/node_d_check.txt"
elif grep -q "INCOMPLETE" "$OUT/node_d_check.txt"; then record_result node_d_interconnect Incomplete "$(grep -m3 INCOMPLETE "$OUT/node_d_check.txt" | tr '\n' ' ')" "$OUT/node_d_check.txt"
else record_result node_d_interconnect Pass "NVLink active, fabric OK, no fatal AER (Ethernet/NVLink counters reviewed manually)" "$OUT/node_d_check.txt"; fi

# (e) tooling installed and operational
python3 - "$OUT/versions.json" > "$OUT/node_e_check.txt" 2>&1 <<'PY'
import json, sys
v = json.load(open(sys.argv[1])); miss = []
if not v.get("driver"): miss.append("driver")
if str(v.get("pytorch", "")).startswith("ERROR"): miss.append("pytorch")
if not v.get("torch_cuda_available"): miss.append("torch CUDA not available")
if not v.get("nccl_torch"): miss.append("NCCL (torch)")
if v.get("dcgm_operational") != "yes": miss.append("DCGM not operational (dcgmi discovery failed) - do NOT restart/upgrade it from this script; escalate")
for t, ok in v.get("rdma_tools", {}).items():
    if t in ("ibstat", "ibv_devinfo") and not ok: miss.append(t)
if v.get("harness_version") in ("", "UNSET"): miss.append("NCCL_HARNESS_VERSION unset (harness not installed/recorded)")
print("\n".join(miss) or "all present"); sys.exit(1 if miss else 0)
PY
[[ $? -eq 0 ]] && record_result node_e_tooling Pass "driver/CUDA/NCCL/PyTorch/DCGM/RDMA tools/harness present" "$OUT/versions.json" \
               || record_result node_e_tooling Incomplete "missing: $(tr '\n' ';' < "$OUT/node_e_check.txt")" "$OUT/node_e_check.txt"

# (f) reachability through agreed production + management paths: must be proven from
#     OUTSIDE the node (bastion/VPN/portal agreed in the spec).
record_result node_f_reachability Incomplete "MANUAL: prove login via the agreed access path and mgmt/BMC path; save transcript to $OUT/access_proof.txt then run: scripts/manual_result.sh node_f_reachability Pass \"<who/when/path>\" <that file>" "$OUT/access_proof.txt"

# (g) no unauthorized workload / unresolved HW fault / thermal / network fault
{
  if grep -q "^# exit: 0" "$OUT/compute_apps.csv"; then
    apps=$(grep -cE '^[0-9]+,' "$OUT/compute_apps.csv" || true)
    echo "gpu compute apps running: $apps"
    (( apps > 0 )) && echo "FAIL: processes on GPUs (unauthorized workload?) - see compute_apps.csv"
  else
    echo "INCOMPLETE: could not list GPU compute processes"
  fi
  python3 - "$OUT/health_snapshot.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
for g in s.get("gpus", []):
    for k in ("rr_pending", "rr_failure"):
        if str(g.get(k, "")).lower() in ("yes", "1"): print(f"FAIL: GPU {g['index']} {k}")
    for k in ("hw_thermal_slowdown", "hw_power_brake_slowdown"):
        if str(g.get(k, "")).lower() == "active": print(f"FAIL: GPU {g['index']} {k} active at idle")
    if str(g.get("ecc.errors.uncorrected.volatile.total", "0")) not in ("0", "[N/A]", "N/A"):
        print(f"FAIL: GPU {g['index']} volatile uncorrectable ECC {g['ecc.errors.uncorrected.volatile.total']}")
xid = s.get("xid_lines")
if xid is None: print("INCOMPLETE: kernel log unreadable")
elif xid: print(f"REVIEW: {len(xid)} XID lines in this boot's kernel log - resolve root cause before handover")
for m in s.get("missing", []): print("INCOMPLETE:", m)
PY
} > "$OUT/node_g_check.txt" 2>&1
if grep -q "FAIL" "$OUT/node_g_check.txt"; then record_result node_g_no_faults Fail "$(grep -m3 FAIL "$OUT/node_g_check.txt" | tr '\n' ' ')" "$OUT/node_g_check.txt"
elif grep -q "INCOMPLETE\|REVIEW" "$OUT/node_g_check.txt"; then record_result node_g_no_faults Incomplete "$(grep -m3 -e INCOMPLETE -e REVIEW "$OUT/node_g_check.txt" | tr '\n' ' ')" "$OUT/node_g_check.txt"
else record_result node_g_no_faults Pass "no workloads, no remap/thermal/ECC/XID faults" "$OUT/node_g_check.txt"; fi

log "Pre-checks done. Item (h) = all subsequent tests; see $RESULTS_TSV"
