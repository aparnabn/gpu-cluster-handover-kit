# Validation summary template

> **How this was built:** outcome-directed agentic engineering. Aparna Narayana wrote the specs, test harnesses, acceptance gates and verification loops; AI coding agents wrote much of the code; she reviewed, tested and decided what shipped.
>
> **Disclaimer:** Generic re-implementation; contains no proprietary or customer data.

| Field | Value |
|---|---|
| Cluster / node name | `<cluster-or-node>` |
| Run ID | `<run-YYYYMMDDTHHMMSSZ>` |
| Profile | Standard / Deep |
| Date range (UTC) | `<start>` to `<end>` |
| Operator | `<name or role>` |
| Overall verdict | Pass / Fail / Incomplete |

## Inputs
- Expected hardware spec file and hash: `<sha256>`
- Performance reference name and approval record: `<reference>`
- Reference harness version: `<version>`
- Cluster baseline (nodes, order, coordinator) hash: `<sha256>`

## Per-node results
| Test | Status | Reason | Evidence path |
|---|---|---|---|
| node_a_presence … node_g_no_faults | | | |
| dcgm_l3 | | | |
| host_mem_standard | | | |
| nccl_local / nccl_nic | | | |
| final_health | | | |

## Cluster results
| Test | Status | Bandwidth vs reference | Evidence |
|---|---|---|---|
| nccl_cluster | | | |

## Software versions
Driver, CUDA, NCCL, PyTorch, DCGM, firmware: `<values or link to versions.json>`

## Exceptions and open items
`<list each with equipment, requirement, impact, mitigation, date>`

## Evidence
Tarball(s) and SHA-256: `<names and hashes>`
