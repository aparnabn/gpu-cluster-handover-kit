# gpu-cluster-handover-kit

A small, read-only **shell toolkit (~860 lines)** that turns the clauses of a GPU-cluster handover agreement into automated checks and rolls the evidence up into a **Pass / Fail / Incomplete** verdict and a tarball.

> **How this was built:** outcome-directed agentic engineering. Aparna Narayana wrote the specs, test harnesses, acceptance gates and verification loops; AI coding agents wrote much of the code; she reviewed, tested and decided what shipped.
>
> **Disclaimer:** Generic re-implementation; contains no proprietary or customer data.

Companion repo: [gpu-node-acceptance](https://github.com/aparnabn/gpu-node-acceptance) (a stdlib-Python engine with approval gating, a 301-case catalogue and PDF/HTML reports; locally `../gpu-node-acceptance`). Use that for a full one-command run; use this kit when you want small, auditable shell stages that map one-to-one to checklist items.

## Problem

When a GPU cluster changes hands, the receiving party needs proof that each node matches the agreed spec and is healthy under load. In practice that proof is a pile of terminal scrollback. Clauses such as "run a DCGM level 3 diagnostic", "no stress test on a faulted node" or "evidence must survive for review" are checked by hand, inconsistently, and "it exited 0" gets reported as "it passed".

This kit makes each clause a script that writes a machine-readable result, so the verdict is derived, not asserted.

## What it tests

| Stage | Script | Checks |
|---|---|---|
| Inventory / health (pre) | `00_inventory_health.sh pre` | GPU presence, model, serial/UUID vs expected list, HCA count/rate/PCIe width, NVLink/interconnect, tooling versions, manual reachability proof, no faults (ECC, row-remap, XID, throttle, stray workloads) |
| DCGM Level 3 | `01_dcgm_l3.sh` | `dcgmi diag -r 3 -j` with GPU memory test, JSON parsed; never restarts DCGM |
| Host memory | `02_host_mem.sh` | `memtester` patterns across ≥90% of available RAM |
| Deep GPU memtest (optional) | `02b_deep_gpu_memtest.sh` | DCGM memtest patterns 0-10 as separate 60 s runs |
| NCCL single node | `03_nccl_single_node.sh` | All-reduce over the local GPU path and a forced InfiniBand path, HCA counters before/after |
| NCCL multi node | `04_nccl_multi_node.sh` | Version match across nodes, then a baseline-defined cluster all-reduce |
| Health (post) | `00_inventory_health.sh post` | Before/after diff of GPU, kernel and HCA error counters |
| Evidence roll-up | `05_collect_evidence.sh` | Pass/Fail/Incomplete per node (or `cluster`), summary, SHA-256 manifest, tarball |
| Manual checks | `manual_result.sh` | Append an auditable manual result (e.g. access proof) |

Bandwidth thresholds are **never shipped**: you fill `config/perf_reference.env` from a reference your parties agreed in writing; a blank reference makes the related result Incomplete.

## Quick start

```bash
cp config/expected_hardware.env.example config/expected_hardware.env   # fill from your spec
cp config/perf_reference.env.example    config/perf_reference.env
cp config/cluster_baseline.env.example  config/cluster_baseline.env    # multi-node only

sudo scripts/00_inventory_health.sh pre
sudo scripts/01_dcgm_l3.sh
sudo scripts/02_host_mem.sh
sudo scripts/03_nccl_single_node.sh
sudo scripts/00_inventory_health.sh post
scripts/05_collect_evidence.sh          # SUMMARY.md, summary.json, MANIFEST.sha256, tarball

# Environment knobs (all optional): EVIDENCE_ROOT, CONFIG_DIR, NODE_NAME, RUN_ID,
# VALIDATION_PROFILE=Standard|Deep, NCCL_HARNESS_ENTRY / _ARGS / _VERSION, NCCL_RESULT_ADAPTER
```

Syntax check and no-GPU smoke test: `bash tests/smoke.sh`.

Full procedure: [docs/CHECKLIST.md](docs/CHECKLIST.md). Hand-over summary: [docs/SUMMARY_TEMPLATE.md](docs/SUMMARY_TEMPLATE.md).

## Sample output (synthetic)

```text
[2026-01-01T10:00:01Z] [node-01] RESULT node_a_presence   = Pass       : gpus=8 ib_ports=8
[2026-01-01T10:00:03Z] [node-01] RESULT node_b_gpu_identity = Pass     : GPU count/model/serial/UUID match expected spec
[2026-01-01T10:00:04Z] [node-01] RESULT node_f_reachability = Incomplete : MANUAL: prove login via the agreed access path ...
[2026-01-01T10:45:20Z] [node-01] RESULT dcgm_l3           = Pass       : all subtests passed, 0 new ECC/XID
[2026-01-01T10:46:02Z] [node-01] RESULT nccl_nic          = Incomplete : no approved nic performance reference recorded - result cannot Pass

SUMMARY.md
| test               | status     | reason                                |
| node_a_presence    | Pass       | gpus=8 ib_ports=8                     |
| node_f_reachability| Incomplete | MANUAL: ...                           |
| nccl_nic           | Incomplete | no approved performance reference ... |
| final_health       | Incomplete | not run / no result recorded          |
node_result: Incomplete
```

The overall verdict is **Incomplete**, not Pass: one manual check and one reference are still open.

## Safety design

- **Read-only by construction:** checks and owned test runs only. Never upgrades or restarts DCGM or any service, never resets GPUs, never changes clocks, power limits or drivers.
- **No SSH key distribution and no firewall changes.** Multi-node runs are started by you on each node; the scripts never SSH to peers and need existing connectivity.
- **Fail closed:** a skipped, missing, unparsable or cancelled check is Incomplete; exit status alone never means Pass; missing evidence files block a Pass.
- **Stop rule:** a Fail/Incomplete required check stops later stress stages (`FORCE_CONTINUE=1` exists for diagnosis only); final health and evidence collection still run.
- **Immutable history:** each run has its own `RUN_ID` folder; re-runs get a new one.
- **Pre-check stand-in is labelled:** `standin_allreduce.py` is for smoke tests; its results are always recorded Incomplete.
- **No secrets or real data:** `config/*.env` and `evidence/` are git-ignored; only `*.env.example` ships.

## Layout

```text
scripts/            numbered stages + lib/ (common.sh, parsers, sampler)
config/             *.env.example templates (placeholders only)
docs/               CHECKLIST.md (generic template), SUMMARY_TEMPLATE.md
tests/smoke.sh      syntax checks + no-GPU run that must end Incomplete
ARCHITECTURE.md     stages, gating, evidence pipeline
```

## Engineering notes

- [ARCHITECTURE.md](ARCHITECTURE.md): stages, gating and evidence pipeline.
- [What broke and how I fixed it](WHAT_BROKE.md): real failures, root causes, fixes and the tests that keep them fixed.

## License

MIT, see [LICENSE](LICENSE).
