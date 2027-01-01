# Handover acceptance checklist (generic template)

> **How this was built:** outcome-directed agentic engineering. Aparna Narayana wrote the specs, test harnesses, acceptance gates and verification loops; AI coding agents wrote much of the code; she reviewed, tested and decided what shipped.
>
> **Disclaimer:** Generic re-implementation; contains no proprietary or customer data.

Work top to bottom. Every gate must come out **Pass**. **Incomplete counts as not passed.**

## 0. Result definitions

| Status | Meaning | Typical triggers |
|---|---|---|
| Pass | Every required check completed with passing evidence and every applicable reference was met | All checks pass, evidence files exist |
| Fail | A measured health, correctness or performance requirement failed | DCGM subtest fail, uncorrectable ECC, memtest error, wrong all-reduce result, bandwidth below reference, rising link errors |
| Incomplete | A required test, tool, reference, rank, sample, result or evidence item is missing, skipped, unavailable, cancelled or unfinished | No reference agreed, harness missing, timeout, missing rank, memory under 90%, DCGM skip, logs missing |

Rules: a successful exit code alone is not a Pass. Cancellation cannot produce a Pass. Missing evidence prevents a Pass. A Fail/Incomplete required check stops later stress stages (final health and evidence collection still run).

## 1. Agree these in writing before the run

| # | Item | Why |
|---|---|---|
| 1 | Named performance reference: minimum all-reduce bus bandwidth (decimal GB/s, 16 GiB payload) for local path, NIC path and whole cluster, with the configuration it applies to | Without it the performance results are Incomplete; never pick it after seeing a failing result |
| 2 | The reference NCCL harness, version, entry point, arguments, output format | Results from another harness are not interchangeable without explicit sign-off |
| 3 | Test window length and who may start/stop it | Defines the acceptance clock |
| 4 | Access method (SSH/VPN/bastion/portal and management path) | Needed for the manual reachability proof |
| 5 | Validation profile: Standard (default) or Deep | Deep is selected expressly, never automatically |
| 6 | Cluster scope: node list, rank order, coordinator address:port already reachable | No firewall changes or key distribution are allowed |
| 7 | Any exceptions: equipment, requirement changed, impact, mitigation, date | Exceptions must be explicit and recorded |
| 8 | Where evidence is stored and for how long | Evidence must be retained and reviewable |

**Lock the inputs:** after sign-off, `chmod 444 config/perf_reference.env config/cluster_baseline.env` and record their `sha256sum` in the summary.

## 2. Setup (per node)

1. Copy the kit to the node; copy each `config/*.env.example` to `.env` and fill it. Add one serials file per node (`serial,uuid` per line).
2. Install prerequisites through normal change control, not from these scripts: `memtester`, `numactl`, RDMA utilities (`ibstat`, `ibv_devinfo`), PyTorch with NCCL, the reference harness. DCGM must already be installed and its host engine running.
3. Confirm no other workload is running on the node.

## 3. Gates

| Gate | Command | Pass when | Typical fix |
|---|---|---|---|
| Pre-checks a-g | `00_inventory_health.sh pre` | GPUs/HCAs match spec, interconnect healthy, tooling present, reachability proven, no faults | Reseat/replace parts; fix link rate; record manual proof with `manual_result.sh` |
| DCGM L3 | `01_dcgm_l3.sh` | `dcgmi diag -r 3` parses clean, no subtest disabled or skipped, no new ECC/XID | Investigate the failing GPU; do not restart DCGM from the scripts |
| Host memory | `02_host_mem.sh` | memtester patterns on ≥90% of available RAM, no errors | Replace DIMM; free memory; run as root for mlock |
| Deep GPU memtest | `02b_deep_gpu_memtest.sh` (Deep only) | All 11 patterns pass on every GPU | Row-remap/reset or RMA |
| NCCL single node | `03_nccl_single_node.sh` | Correct reductions, expected transport proven, bandwidth ≥ reference, link errors flat | Check topology, HCA state, NCCL environment |
| NCCL multi node | `04_nccl_multi_node.sh versions / check-versions / run` | Versions match, all ranks present, bandwidth ≥ cluster reference | Align software versions; fix fabric |
| Post health | `00_inventory_health.sh post` | No new GPU/kernel/HCA errors since pre | Root-cause any delta |
| Roll-up | `05_collect_evidence.sh [cluster]` | Verdict Pass, manifest and tarball produced | Fill the missing result or evidence |

## 4. Failure handling

- **Fail:** record it; fix the root cause; re-run with `NEW_RUN=1` so earlier evidence stays unchanged.
- **Incomplete:** identify the missing input/tool/rank; do not sign off.
- Never use `FORCE_CONTINUE=1` results as a clean run.

## 5. Hand-over package

Deliver the validation summary (see [SUMMARY_TEMPLATE.md](SUMMARY_TEMPLATE.md)), the evidence tarballs and the SHA-256 of locked inputs.
