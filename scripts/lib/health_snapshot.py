#!/usr/bin/env python3
"""
Read-only GPU / kernel / HCA health snapshot + before/after comparison.

Supports the "before-and-after GPU, kernel and HCA error evidence" item and the health pass conditions of the DCGM, memory and NCCL stages.

Usage:
  health_snapshot.py snapshot --out snap.json [--hcas "mlx5_0 mlx5_1"]
  health_snapshot.py compare  PRE.json POST.json --out delta.json
  health_snapshot.py samples  gpu_samples.csv          # throttle samples during a test
  health_snapshot.py hcadelta PRE.json POST.json --out d.json   # traffic + error delta only

compare / hcadelta / samples exit codes: 0 = clean, 1 = Fail, 2 = Incomplete/needs review.
Nothing here writes to hardware; it only runs nvidia-smi queries, reads dmesg /
journalctl and /sys.
"""
import argparse, csv, glob, io, json, os, re, subprocess, sys, time

# XIDs NVIDIA documents as hardware / memory / interconnect / fall-off-bus class.
# Any NEW xid not in this set is still flagged (needs engineering review).
MATERIAL_XIDS = {48, 61, 62, 63, 64, 74, 79, 92, 94, 95, 110, 119, 120, 121,
                 122, 123, 136, 140, 143, 144, 145, 146, 147, 148, 149, 150, 151, 154}
# HCA counters treated as "material link-error counters".
HCA_ERR_COUNTERS = ["symbol_error", "link_error_recovery", "link_downed",
                    "port_rcv_errors", "port_rcv_remote_physical_errors",
                    "local_link_integrity_errors", "excessive_buffer_overrun_errors",
                    "port_xmit_constraint_errors", "port_rcv_constraint_errors",
                    "VL15_dropped"]
HCA_TRAFFIC_COUNTERS = ["port_xmit_data", "port_rcv_data"]  # units: 4-byte words


def run(cmd, timeout=120):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except FileNotFoundError:
        return 127, "", f"{cmd[0]}: not found"
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"


def smi_query(fields, kind="--query-gpu"):
    rc, out, err = run(["nvidia-smi", f"{kind}={','.join(fields)}", "--format=csv,noheader,nounits"])
    if rc != 0:
        return None, (err or out).strip()
    rows = []
    for row in csv.reader(io.StringIO(out)):
        if row:
            rows.append({f: v.strip() for f, v in zip(fields, row)})
    return rows, ""


def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except Exception:
        return None


def kernel_log():
    rc, out, _ = run(["dmesg", "-T"])
    src = "dmesg"
    if rc != 0 or not out:
        rc, out, _ = run(["journalctl", "-k", "-b", "--no-pager", "-o", "short-iso"])
        src = "journalctl -k -b"
    if rc != 0:
        return None, src
    return out.splitlines(), src


def snapshot(hcas_filter):
    s = {"utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "host": os.uname().nodename,
         "missing": []}
    base = ["index", "uuid", "serial", "name", "pci.bus_id",
            "ecc.errors.uncorrected.volatile.total", "ecc.errors.uncorrected.aggregate.total",
            "temperature.gpu", "pcie.link.gen.max", "pcie.link.width.max",
            "pcie.link.gen.current", "pcie.link.width.current"]
    gpus, err = smi_query(base)
    if gpus is None:
        s["missing"].append(f"nvidia-smi gpu query: {err}")
        gpus = []
    # Throttle reason field names changed (clocks_throttle_reasons -> clocks_event_reasons).
    thr = None
    for prefix in ("clocks_event_reasons", "clocks_throttle_reasons"):
        f = ["uuid", f"{prefix}.hw_thermal_slowdown", f"{prefix}.hw_power_brake_slowdown",
             f"{prefix}.sw_thermal_slowdown"]
        thr, _ = smi_query(f)
        if thr is not None:
            s["throttle_prefix"] = prefix
            for g in gpus:
                for t in thr:
                    if t["uuid"] == g["uuid"]:
                        g["hw_thermal_slowdown"] = t[f[1]]
                        g["hw_power_brake_slowdown"] = t[f[2]]
                        g["sw_thermal_slowdown"] = t[f[3]]
            break
    if thr is None:
        s["missing"].append("throttle/clock-event reasons query")
    rr_f = ["gpu_uuid", "remapped_rows.correctable", "remapped_rows.uncorrectable",
            "remapped_rows.pending", "remapped_rows.failure"]
    rr, err = smi_query(rr_f, kind="--query-remapped-rows")
    if rr is None:
        s["missing"].append(f"remapped-rows query: {err}")
    else:
        for g in gpus:
            for r in rr:
                if r["gpu_uuid"] == g["uuid"]:
                    g["rr_correctable"] = r[rr_f[1]]; g["rr_uncorrectable"] = r[rr_f[2]]
                    g["rr_pending"] = r[rr_f[3]]; g["rr_failure"] = r[rr_f[4]]
    s["gpus"] = gpus
    lines, src = kernel_log()
    s["kernel_log_source"] = src
    if lines is None:
        s["missing"].append("kernel log (dmesg/journalctl) unreadable - run as root")
        s["xid_lines"] = None; s["hw_error_lines"] = None
    else:
        s["xid_lines"] = [l for l in lines if "NVRM: Xid" in l]
        s["hw_error_lines"] = [l for l in lines if re.search(
            r"Hardware Error|mce: \[Hardware|EDAC .*(UE|Uncorrected)|PCIe Bus Error.*(Fatal|Uncorrected)|AER:.*(Fatal|Uncorrected)", l)]
    # HCA ports
    hca = {}
    wanted = set(hcas_filter.split()) if hcas_filter else None
    for port_dir in sorted(glob.glob("/sys/class/infiniband/*/ports/*")):
        dev = port_dir.split("/")[4]; port = port_dir.split("/")[-1]
        if wanted and dev not in wanted:
            continue
        p = {"state": read(f"{port_dir}/state"), "phys_state": read(f"{port_dir}/phys_state"),
             "rate": read(f"{port_dir}/rate"), "link_layer": read(f"{port_dir}/link_layer"),
             "counters": {}}
        for c in glob.glob(f"{port_dir}/counters/*") + glob.glob(f"{port_dir}/hw_counters/*"):
            v = read(c)
            if v is not None and re.fullmatch(r"\d+", v):
                p["counters"][os.path.basename(c)] = int(v)
        hca[f"{dev}/{port}"] = p
    if not hca:
        s["missing"].append("no /sys/class/infiniband ports found")
    s["hca_ports"] = hca
    edac = {}
    for mc in glob.glob("/sys/devices/system/edac/mc/mc*"):
        edac[os.path.basename(mc)] = {"ue_count": read(f"{mc}/ue_count"), "ce_count": read(f"{mc}/ce_count")}
    s["edac"] = edac
    return s


def xid_num(line):
    m = re.search(r"Xid \([^)]*\): (\d+)", line)
    return int(m.group(1)) if m else None


def to_int(v):
    try:
        return int(str(v).strip())
    except Exception:
        return None


def compare(pre, post):
    fail, review = [], []
    for side, snap in (("pre", pre), ("post", post)):
        for m in snap.get("missing", []):
            review.append(f"{side}: evidence missing: {m}")
    pre_g = {g["uuid"]: g for g in pre.get("gpus", [])}
    post_g = {g["uuid"]: g for g in post.get("gpus", [])}
    for u in pre_g:
        if u not in post_g:
            fail.append(f"GPU {u} present before but missing after ")
    for u, g in post_g.items():
        p = pre_g.get(u, {})
        for k in ("ecc.errors.uncorrected.volatile.total", "ecc.errors.uncorrected.aggregate.total"):
            a, b = to_int(p.get(k)), to_int(g.get(k))
            if a is not None and b is not None and b > a:
                fail.append(f"GPU {g.get('index')} {u}: new uncorrectable ECC ({k} {a}->{b})")
        for k in ("rr_pending", "rr_failure"):
            if str(g.get(k, "")).strip().lower() in ("yes", "1", "true"):
                fail.append(f"GPU {g.get('index')} {u}: row remap {k}={g.get(k)}")
        for k in ("hw_thermal_slowdown", "hw_power_brake_slowdown"):
            if str(g.get(k, "")).strip().lower() == "active":
                fail.append(f"GPU {g.get('index')} {u}: {k} Active at post-check")
    if pre.get("xid_lines") is not None and post.get("xid_lines") is not None:
        new = [l for l in post["xid_lines"] if l not in set(pre["xid_lines"])]
        for l in new:
            n = xid_num(l)
            (fail if n in MATERIAL_XIDS else review).append(f"new XID {n}: {l.strip()}")
    if pre.get("hw_error_lines") is not None and post.get("hw_error_lines") is not None:
        for l in [l for l in post["hw_error_lines"] if l not in set(pre["hw_error_lines"])]:
            fail.append(f"new host hardware error: {l.strip()}")
    for mc, v in post.get("edac", {}).items():
        a, b = to_int(pre.get("edac", {}).get(mc, {}).get("ue_count")), to_int(v.get("ue_count"))
        if a is not None and b is not None and b > a:
            fail.append(f"EDAC {mc} uncorrectable count {a}->{b}")
    d = hca_delta(pre, post)
    for port, info in d["ports"].items():
        for c, inc in info["error_increase"].items():
            fail.append(f"HCA {port}: {c} increased by {inc}")
        if info["state_after"] and "ACTIVE" not in info["state_after"] and "ACTIVE" in (info["state_before"] or ""):
            fail.append(f"HCA {port}: went from ACTIVE to {info['state_after']}")
    return {"fail": fail, "review": review, "hca": d}


def hca_delta(pre, post):
    out = {"ports": {}}
    for port, b in post.get("hca_ports", {}).items():
        a = pre.get("hca_ports", {}).get(port, {"counters": {}})
        info = {"state_before": a.get("state"), "state_after": b.get("state"),
                "link_layer": b.get("link_layer"), "traffic_bytes": {}, "error_increase": {}}
        for c in HCA_TRAFFIC_COUNTERS:
            if c in b["counters"] and c in a.get("counters", {}):
                info["traffic_bytes"][c] = (b["counters"][c] - a["counters"][c]) * 4
        for c in HCA_ERR_COUNTERS:
            if c in b["counters"] and c in a.get("counters", {}):
                inc = b["counters"][c] - a["counters"][c]
                if inc > 0:
                    info["error_increase"][c] = inc
        out["ports"][port] = info
    return out


def samples(path):
    """Evaluate periodic nvidia-smi samples taken during a test for HW thermal slowdown / power brake."""
    bad, n = [], 0
    try:
        with open(path) as f:
            rdr = csv.reader(f)
            header = None
            for row in rdr:
                if not row:
                    continue
                if header is None:
                    header = [h.strip() for h in row]; continue
                n += 1
                rec = dict(zip(header, [c.strip() for c in row]))
                for k, v in rec.items():
                    if ("hw_thermal_slowdown" in k or "hw_power_brake" in k) and v.lower() == "active":
                        bad.append(f"{rec.get(header[0])} gpu {rec.get('index', '?')}: {k} Active")
    except FileNotFoundError:
        return 2, ["samples file missing"]
    if n == 0:
        return 2, ["no GPU health samples captured"]
    return (1 if bad else 0), bad


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("snapshot"); a.add_argument("--out", required=True); a.add_argument("--hcas", default="")
    b = sub.add_parser("compare"); b.add_argument("pre"); b.add_argument("post"); b.add_argument("--out", required=True)
    c = sub.add_parser("hcadelta"); c.add_argument("pre"); c.add_argument("post"); c.add_argument("--out", required=True)
    d = sub.add_parser("samples"); d.add_argument("csv")
    args = ap.parse_args()
    if args.cmd == "snapshot":
        s = snapshot(args.hcas)
        json.dump(s, open(args.out, "w"), indent=2)
        print(f"snapshot -> {args.out}; missing: {s['missing'] or 'none'}")
        return 0
    if args.cmd in ("compare", "hcadelta"):
        pre, post = json.load(open(args.pre)), json.load(open(args.post))
        res = compare(pre, post) if args.cmd == "compare" else {"fail": [], "review": [], "hca": hca_delta(pre, post)}
        if args.cmd == "hcadelta":
            for port, info in res["hca"]["ports"].items():
                for cn, inc in info["error_increase"].items():
                    res["fail"].append(f"HCA {port}: {cn} increased by {inc}")
        json.dump(res, open(args.out, "w"), indent=2)
        for x in res["fail"]:
            print("FAIL:", x)
        for x in res["review"]:
            print("REVIEW/INCOMPLETE:", x)
        return 1 if res["fail"] else (2 if res["review"] else 0)
    if args.cmd == "samples":
        rc, bad = samples(args.csv)
        for x in bad:
            print(x)
        return rc


if __name__ == "__main__":
    sys.exit(main())
