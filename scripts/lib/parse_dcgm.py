#!/usr/bin/env python3
"""
Parse `dcgmi diag ... -j` JSON and decide Pass / Fail / Incomplete per the acceptance profile.

DCGM's JSON layout differs between major versions (3.x uses
"DCGM GPU Diagnostic" -> test_categories -> tests -> results[gpu_id(s)],
4.x uses entity-based results). This parser therefore walks the whole document,
collecting every object that carries a "status" and attributing it to the
nearest enclosing test "name" and GPU/entity id. Review the raw JSON too.

Usage:
  parse_dcgm.py <dcgm.json> --gpus 0,1,2,...  [--require software,memory,...]
Exit: 0 Pass, 1 Fail, 2 Incomplete. Prints a per-GPU/per-test table.

Rules :
  * any status Fail                          -> Fail
  * required test missing for any GPU, Skip, Not Run, Warn (unreviewed),
    unparsable output, missing GPU            -> Incomplete
  * otherwise every required test Pass on every GPU -> Pass
"""
import argparse, json, re, sys

ALIASES = {  # normalised name -> canonical
    "software": "software", "deployment": "software",
    "memory": "memory", "gpumemory": "memory",
    "pcie": "pcie", "pciebandwidth": "pcie",
    "diagnostic": "diagnostic", "sm_stress": "diagnostic", "smstress": "diagnostic",
    "memorybandwidth": "memory_bandwidth", "memory_bandwidth": "memory_bandwidth",
    "targetedstress": "targeted_stress", "targeted_stress": "targeted_stress",
    "targetedpower": "targeted_power", "targeted_power": "targeted_power",
    "memtest": "memtest",
}
DEFAULT_L3 = ["software", "memory", "pcie", "diagnostic", "memory_bandwidth",
              "targeted_stress", "targeted_power"]


def norm(name):
    k = re.sub(r"[\s\-]", "", str(name)).lower()
    return ALIASES.get(k, ALIASES.get(k.replace("_", ""), str(name).strip().lower()))


def ids_from(obj):
    for k in ("gpu_ids", "gpu_id", "entity_id", "gpuId", "entityId"):
        if k in obj:
            v = obj[k]
            if isinstance(v, list):
                return [str(x) for x in v]
            return [x.strip() for x in str(v).split(",") if x.strip()]
    return None


def walk(o, test=None, gpu=None, out=None, cat=None):
    if out is None:
        out = []
    if isinstance(o, dict):
        if isinstance(o.get("category"), str):
            cat = o["category"]
        t = test
        if "name" in o and isinstance(o["name"], str) and ("results" in o or "tests" in o or "status" in o):
            t = o["name"]
        if "test_name" in o:
            t = o["test_name"]
        g = ids_from(o) or gpu
        if "status" in o and isinstance(o["status"], (str, dict)):
            st = o["status"] if isinstance(o["status"], str) else o["status"].get("result", json.dumps(o["status"]))
            for gid in (g or ["(none)"]):
                m = o.get("warnings") or o.get("info") or o.get("errors") or ""
                out.append((t, gid, st, m))
                if cat and norm(cat) != norm(t or ""):
                    # e.g. DCGM 3.x "Deployment" category = software/driver health subtests
                    out.append((cat, gid, st, f"[{t}] {m}"))
        for k, v in o.items():
            if k != "status":
                walk(v, t, g, out, cat)
    elif isinstance(o, list):
        for v in o:
            walk(v, test, gpu, out, cat)
    return out


def rank(st):
    s = str(st).strip().lower()
    return 0 if s in ("pass", "passed") else (2 if s in ("fail", "failed", "error") else 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("json"); ap.add_argument("--gpus", required=True)
    ap.add_argument("--require", default=",".join(DEFAULT_L3))
    a = ap.parse_args()
    gpus = [g.strip() for g in a.gpus.split(",") if g.strip()]
    req = [norm(x) for x in a.require.split(",") if x.strip()]
    try:
        raw = open(a.json).read()
        doc = json.loads(raw[raw.index("{"):])
    except Exception as e:
        print(f"INCOMPLETE: cannot parse DCGM JSON: {e}"); return 2
    recs = walk(doc)
    table = {}
    for t, gid, st, msg in recs:
        if t is None:
            continue
        cur = table.setdefault(norm(t), {}).get(gid)
        if cur is None or rank(st) > rank(cur[0]):   # keep the worst status seen
            table[norm(t)][gid] = (st, msg)
    fail, inc = [], []
    for name, per in sorted(table.items()):
        for gid, (st, msg) in sorted(per.items()):
            s = st.strip().lower()
            print(f"{name:20s} gpu={gid:6s} {st:10s} {str(msg)[:160]}")
            if s in ("fail", "failed", "error"):
                fail.append(f"{name} gpu {gid}: {st} {str(msg)[:200]}")
            elif s not in ("pass", "passed"):
                if name in req:
                    inc.append(f"{name} gpu {gid}: {st} (not Pass; Warn needs written review, Skip/Not Run = Incomplete)")
    for r in req:
        if r not in table:
            inc.append(f"required test '{r}' absent from DCGM output")
            continue
        for g in gpus:
            per_gpu = [k for k in table[r] if k != "(none)"]
            if per_gpu and g not in table[r]:
                inc.append(f"required test '{r}' has no result for GPU {g}")
        if not [k for k in table[r] if k != "(none)"]:
            print(f"NOTE: '{r}' reported only system-level results (no per-GPU ids) - confirm per-GPU coverage in raw JSON")
    for x in fail: print("FAIL:", x)
    for x in inc: print("INCOMPLETE:", x)
    return 1 if fail else (2 if inc else 0)


if __name__ == "__main__":
    sys.exit(main())
