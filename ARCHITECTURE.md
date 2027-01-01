# Architecture

> **How this was built:** outcome-directed agentic engineering. Aparna Narayana wrote the specs, test harnesses, acceptance gates and verification loops; AI coding agents wrote much of the code; she reviewed, tested and decided what shipped.
>
> **Disclaimer:** Generic re-implementation; contains no proprietary or customer data.

Related: [gpu-node-acceptance](https://github.com/aparnabn/gpu-node-acceptance) applies the same gating and evidence ideas in a single Python engine.

## Stages and gating

Every stage appends one row per check to a per-node `results.tsv` (`timestamp, test, status, reason, evidence path`) through `record_result` in `scripts/lib/common.sh`. Statuses are only `Pass`, `Fail`, `Incomplete`; anything else is coerced to Incomplete.

```mermaid
flowchart TD
    CFG[config/*.env from templates] --> P
    P[00 inventory + health PRE<br/>node_a .. node_g] --> G1{any Fail / Incomplete<br/>in results.tsv?}
    G1 -- yes --> SKIP[stress stages refuse to start<br/>exit 3, unless FORCE_CONTINUE=1]
    G1 -- no --> D[01 DCGM L3]
    D --> H[02 host memory]
    H --> DM{VALIDATION_PROFILE=Deep?}
    DM -- yes --> M[02b DCGM memtest patterns 0-10]
    DM -- no --> N
    M --> N[03 NCCL single node: local path + forced-IB path]
    N --> MN[04 NCCL multi node: versions -> check-versions -> run]
    MN --> POST[00 post: before/after health diff]
    SKIP --> POST
    POST --> E[05 collect evidence]
```

Final health and evidence collection are always attempted, even after a failure.

## Evidence pipeline

```mermaid
flowchart LR
    S[stage scripts] -->|raw logs, JSON, HCA counters| EV[evidence/RUN_ID/node/NN_stage/]
    S -->|record_result| R[results.tsv]
    MAN[manual_result.sh] -->|append, never rewrite| R
    R --> C[05_collect_evidence.sh]
    EV --> C
    C --> V{required tests all present?<br/>evidence paths exist?}
    V --> SUM[SUMMARY.md + summary.json]
    V --> MF[MANIFEST.sha256]
    SUM & MF & EV --> T[node_RUN_ID_evidence.tar.gz]
    T --> CL[cluster mode: merge all nodes' results]
```

## Verdict rules

| Condition | Verdict |
|---|---|
| Any required test Fail (health, correctness, performance below reference, rising link errors) | **Fail** |
| Else, any required test Incomplete, missing, not run, evidence missing, reference blank | **Incomplete** |
| Else (all required Pass, references met) | **Pass** |

"Required" grows with the profile: Standard needs inventory a-g, DCGM L3, host memory, NCCL local/NIC and final health; Deep adds the eleven GPU memtest patterns, an all-patterns check and a full host-memory pass.

## Components

| Piece | Role |
|---|---|
| `lib/common.sh` | RUN_ID/evidence paths, `record_result`, `capture`, stop-on-failure rule |
| `lib/health_snapshot.py` | Collect/diff GPU, kernel (XID) and HCA error counters |
| `lib/parse_dcgm.py` | DCGM JSON to Pass/Fail/Incomplete (a clean process exit is not enough) |
| `lib/eval_allreduce.py` | Correctness, transport proof and reference comparison for all-reduce results |
| `lib/gpu_sampler.sh` | Read-only nvidia-smi polling during load |
| `standin_allreduce.py` | PyTorch smoke test for pre-checks; never formal evidence |

## Design decisions

- **Shell + tiny Python helpers:** runs on a bare node with only standard tooling.
- **Verdict derived from data:** the roll-up reads results.tsv and checks files exist.
- **Human steps are first-class:** manual checks are recorded as Incomplete until someone signs them via `manual_result.sh`.
