#!/usr/bin/env python3
"""
Evaluate one all-reduce run (single-node local path, single-node NIC path, or
multi-node cluster) against the configured performance reference.

Inputs
  --result   JSON in the schema written by standin_allreduce.py:
               {"world_size": N, "STAND_IN": bool, "results": [
                  {"payload": "16GiB", "correct": true, "busbw_GBps": x, "algbw_GBps": y,
                   "measured": 5, "warmups": 2, ...}, ...]}
             For the real reference NCCL harness, write a small adapter that converts
             its output into this schema (NCCL_RESULT_ADAPTER in 03/04) once the receiving party has
             shared the harness and its output format.
  --nccl-log combined NCCL_DEBUG=INFO log
  --path     local | nic | cluster
  --ref      approved 16 GiB busbw minimum, decimal GB/s ("" => Incomplete)
  --ranks    expected rank count
  --hca-delta  JSON from health_snapshot.py hcadelta (nic / cluster)
Exit: 0 Pass, 1 Fail, 2 Incomplete
"""
import argparse, json, re, sys

REQUIRED = ["8B", "1MiB", "1GiB", "16GiB"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--result", required=True); ap.add_argument("--nccl-log", required=True)
    ap.add_argument("--path", choices=["local", "nic", "cluster"], required=True)
    ap.add_argument("--ref", default=""); ap.add_argument("--ranks", type=int, required=True)
    ap.add_argument("--hca-delta", default="")
    ap.add_argument("--member-only", action="store_true",
                    help="non-coordinator cluster member: check only its NCCL log + HCA traffic/errors")
    ap.add_argument("--min-port-bytes", type=int, default=1 << 30,
                    help="min RDMA bytes per participating port to count as 'traffic observed'")
    a = ap.parse_args()
    fail, inc, notes = [], [], []

    # ---- results / correctness / completeness --------------------------------
    try:
        r = {"world_size": a.ranks, "results": [{"payload": p, "correct": True} for p in REQUIRED]} \
            if a.member_only else json.load(open(a.result))
    except Exception as e:
        print(f"INCOMPLETE: result file unreadable ({e}) - missing ranks/timeout/crash?"); return 2
    if r.get("STAND_IN"):
        inc.append("result produced by STAND-IN standin_allreduce.py, not the reference NCCL harness - pre-check only")
    if int(r.get("world_size", -1)) != a.ranks:
        inc.append(f"world_size {r.get('world_size')} != expected ranks {a.ranks} (missing rank)")
    by = {x.get("payload"): x for x in r.get("results", [])}
    for p in REQUIRED:
        x = by.get(p)
        if not x:
            inc.append(f"payload {p} missing"); continue
        if x.get("measured", 5) < 5 or x.get("warmups", 2) < 2:
            inc.append(f"payload {p}: {x.get('warmups')} warmups/{x.get('measured')} measured (need 2/5)")
        if x.get("correct") is not True:
            fail.append(f"payload {p}: INCORRECT reduction ({x.get('wrong_elements_all_ranks')} wrong elements)")
        notes.append(f"{p}: algbw={x.get('algbw_GBps', float('nan')):.2f} busbw={x.get('busbw_GBps', float('nan')):.2f} GB/s")
    bw16 = by.get("16GiB", {}).get("busbw_GBps")

    # ---- transport proof from NCCL logs ---------------------------------------
    try:
        log = open(a.nccl_log, errors="replace").read()
    except Exception:
        log = ""; inc.append("NCCL log missing (transport unverified)")
    if log:
        if "NCCL INFO" not in log:
            inc.append("NCCL log has no 'NCCL INFO' lines - was NCCL_DEBUG=INFO set? transport unverified")
        p2p = re.search(r"via P2P/", log); nvls = re.search(r"NVLS", log)
        net_ib = re.search(r"via NET/IB", log); shm = re.search(r"via SHM", log)
        using = re.findall(r"NET/IB ?: Using (.*)", log)
        if a.path == "local":
            if not (p2p or nvls):
                inc.append("local path: no 'via P2P/' or NVLS lines in NCCL log ")
            else:
                notes.append("local transport: " + ("P2P " if p2p else "") + ("NVLS" if nvls else ""))
        else:
            if not net_ib:
                inc.append(f"{a.path} path: no 'via NET/IB' channel lines - IB transport not demonstrated")
            if a.path == "nic" and (p2p or shm):
                inc.append("nic path: P2P/SHM channels still present - env overrides not effective")
            if a.path == "nic" and re.search(r"NVLS.*(Connected|comm)", log):
                inc.append("nic path: NVLS appears active despite NCCL_NVLS_ENABLE=0")
            if using:
                notes.append("NET/IB devices: " + using[-1].strip())
        for pat in (r"NCCL WARN.*", r"unhandled (system|cuda) error.*", r"Watchdog caught collective operation timeout.*",
                    r"ibv_\w+ failed.*", r"NCCL error.*"):
            for m in re.findall(pat, log)[:3]:
                inc.append(f"NCCL log error: {m[:160]}")

    # ---- HCA traffic + error counters ------------------------------------------
    if a.path in ("nic", "cluster"):
        if not a.hca_delta:
            inc.append("no before/after HCA counter delta")
        else:
            d = json.load(open(a.hca_delta))
            for x in d.get("fail", []):
                fail.append(f"material HCA error counter increase: {x}")
            ports = d.get("hca", {}).get("ports", {})
            devs = set(re.findall(r"\](\w+):(\d+)", " ".join(re.findall(r"NET/IB ?: Using (.*)", log)))) if log else set()
            want = {f"{dv}/{pt}" for dv, pt in devs} or {p for p, i in ports.items() if (i.get("state_after") or "").find("ACTIVE") >= 0 and i.get("link_layer") == "InfiniBand"}
            if not want:
                inc.append("could not determine participating HCA ports")
            for p in sorted(want):
                tb = ports.get(p, {}).get("traffic_bytes", {})
                tx, rx = tb.get("port_xmit_data", 0), tb.get("port_rcv_data", 0)
                notes.append(f"{p}: tx={tx/1e9:.2f}GB rx={rx/1e9:.2f}GB")
                if tx < a.min_port_bytes or rx < a.min_port_bytes:
                    inc.append(f"{p}: RDMA traffic not observed (tx={tx} rx={rx} bytes)")

    # ---- performance reference -----------------------------------------
    if a.member_only:
        notes.append("member-only check: bandwidth/correctness judged on the coordinator node's result")
    elif not a.ref.strip():
        inc.append(f"no approved {a.path} performance reference recorded - result cannot Pass")
    elif bw16 is None:
        inc.append("no 16 GiB bus bandwidth measured")
    elif float(bw16) < float(a.ref):
        fail.append(f"16GiB busbw {float(bw16):.2f} GB/s < approved reference {float(a.ref):.2f} GB/s")
    else:
        notes.append(f"16GiB busbw {float(bw16):.2f} >= reference {float(a.ref):.2f} GB/s")

    for n in notes: print("NOTE:", n)
    for x in fail: print("FAIL:", x)
    for x in inc: print("INCOMPLETE:", x)
    # Requirement: incorrect reductions, increased port errors, bandwidth below reference => Fail;
    # missing tools/ranks, timeouts, unverified transport, missing reference => Incomplete.
    return 1 if fail else (2 if inc else 0)


if __name__ == "__main__":
    sys.exit(main())
