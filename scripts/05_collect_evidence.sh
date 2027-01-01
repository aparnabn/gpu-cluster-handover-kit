#!/usr/bin/env bash
# =============================================================================
# 05_collect_evidence.sh  -  Roll up results as Pass / Fail / Incomplete using the
#                            result definitions and bundle evidence.
#
#   ./05_collect_evidence.sh            # this node: SUMMARY.md, summary.json, MANIFEST.sha256, tarball
#   ./05_collect_evidence.sh cluster    # whole baseline cluster (needs all nodes' evidence
#                                       # under evidence/<RUN_ID>/ - shared FS or copied in)
#
# Roll-up rules:
#   any required test Fail                                   -> Fail
#   any required test Incomplete, missing, or not run        -> Incomplete
#   all required tests Pass (incl. performance references)   -> Pass
#   "A successful process exit alone is insufficient"; "Missing or undeliverable
#   evidence prevents a Pass" -> evidence paths are checked for existence.
# Earlier runs are never modified; each RUN_ID is its own immutable folder.
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
MODE="${1:-node}"
RUN_DIR="$EVIDENCE_ROOT/$RUN_ID"

if [[ "$MODE" == node ]]; then
  python3 - "$EVD" "$PROFILE" "$RUN_ID" "$NODE_NAME" <<'PY'
import csv, json, os, sys, time
evd, profile, run_id, node = sys.argv[1:5]
req = ["node_a_presence", "node_b_gpu_identity", "node_c_hca", "node_d_interconnect", "node_e_tooling",
       "node_f_reachability", "node_g_no_faults", "dcgm_l3", "host_mem_standard",
       "nccl_local", "nccl_nic", "final_health"]
if profile == "Deep":
    req += [f"gpu_memtest_p{i}" for i in range(11)] + ["gpu_memtest_all", "host_mem_full"]
rows = list(csv.DictReader(open(os.path.join(evd, "results.tsv")), delimiter="\t"))
latest, history = {}, {}
for r in rows:
    latest[r["test"]] = r; history.setdefault(r["test"], []).append(r["status"])
lines, overall = [], "Pass"
def worse(a, b):
    o = {"Pass": 0, "Incomplete": 1, "Fail": 2}; return a if o[a] >= o[b] else b
for t in req:
    r = latest.get(t)
    if not r:
        st, why, ev = "Incomplete", "not run / no result recorded", ""
    else:
        st, why, ev = r["status"], r["reason"], r["evidence"]
        if st == "Pass" and ev and not os.path.exists(ev):
            st, why = "Incomplete", f"evidence missing: {ev}"
        if len(history[t]) > 1:
            why += f"  [history this run: {' -> '.join(history[t])}]"
    overall = worse(st, overall)
    lines.append((t, st, why, ev))
summary = {"node": node, "run_id": run_id, "profile": profile, "generated_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "node_result": overall, "tests": [dict(zip(["test", "status", "reason", "evidence"], l)) for l in lines]}
json.dump(summary, open(os.path.join(evd, "summary.json"), "w"), indent=2)
with open(os.path.join(evd, "SUMMARY.md"), "w") as f:
    f.write(f"# Node {node} - run {run_id} - profile {profile}\n\n**Node result: {overall}**\n\n")
    f.write("| Test | Status | Reason | Evidence |\n|---|---|---|---|\n")
    for t, st, why, ev in lines:
        f.write(f"| {t} | {st} | {why.replace('|', '/')[:300]} | {os.path.relpath(ev, evd) if ev else ''} |\n")
    f.write("\nRules: Fail if any measured health/correctness/performance requirement failed; "
            "Incomplete if any required test/tool/reference/rank/sample/result/evidence is missing; Pass only if all pass.\n")
print(open(os.path.join(evd, "SUMMARY.md")).read())
PY
  ( cd "$EVD" && find . -type f ! -name MANIFEST.sha256 -print0 | sort -z | xargs -0 sha256sum > MANIFEST.sha256 )
  tar -C "$RUN_DIR" -czf "$RUN_DIR/${NODE_NAME}_${RUN_ID}_evidence.tar.gz" "$NODE_NAME"
  log "bundle: $RUN_DIR/${NODE_NAME}_${RUN_ID}_evidence.tar.gz "
  exit 0
fi

# ------------------------------- cluster ------------------------------------
load_env_file "$CONFIG_DIR/cluster_baseline.env" || exit 2
python3 - "$RUN_DIR" "$CLUSTER_NODES" "$RUN_ID" <<'PY'
import csv, json, os, sys, time
run_dir, nodes, run_id = sys.argv[1], sys.argv[2].split(), sys.argv[3]
o = {"Pass": 0, "Incomplete": 1, "Fail": 2}
rows, overall = [], "Pass"
def latest(node, test):
    p = os.path.join(run_dir, node, "results.tsv")
    if not os.path.exists(p): return None
    r = [x for x in csv.DictReader(open(p), delimiter="\t") if x["test"] == test]
    return r[-1] if r else None
for i, n in enumerate(nodes):
    s = os.path.join(run_dir, n, "summary.json")
    ns = json.load(open(s))["node_result"] if os.path.exists(s) else "Incomplete"
    m = latest(n, "nccl_cluster_member"); ms = m["status"] if m else "Incomplete"
    rows.append((n, i, ns, ms))
    for st in (ns, ms):
        if o[st] > o[overall]: overall = st
c = latest(nodes[0], "nccl_cluster") if nodes else None
cs = c["status"] if c else "Incomplete"
if o[cs] > o[overall]: overall = cs
out = os.path.join(run_dir, "CLUSTER_SUMMARY.md")
with open(out, "w") as f:
    f.write(f"# Cluster run {run_id}\n\n**Cluster result: {overall}**  \n\n")
    f.write(f"Combined test (coordinator {nodes[0] if nodes else '?'}): **{cs}** - {c['reason'] if c else 'not run'}\n\n")
    f.write("| Node | Rank | Node result | Cluster member check |\n|---|---|---|---|\n")
    for n, i, ns, ms in rows: f.write(f"| {n} | {i} | {ns} | {ms} |\n")
print(open(out).read())
PY
tar --exclude="*.tar.gz" -C "$EVIDENCE_ROOT" -czf "$EVIDENCE_ROOT/${RUN_ID}_cluster_evidence.tar.gz" "$RUN_ID"
log "cluster bundle: $EVIDENCE_ROOT/${RUN_ID}_cluster_evidence.tar.gz"
