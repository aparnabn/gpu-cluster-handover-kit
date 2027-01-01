# What broke and how I fixed it: gpu-cluster-handover-kit

This file records real failures and risks found while building, deploying and hardening this project, and how each one is now guarded. The project was built through outcome-directed agentic engineering: AI agents wrote much of the code, and I set the specs, test harnesses and acceptance gates and verified the results. The evidence for this repo is thinner than for the others, because the real GPU stages could not be run without GPU hardware. So most entries are design guards checked by the smoke test.

Entries marked **Guarded against** describe a failure mode the code and tests are built to stop. They are not claims that an incident happened.

## 1. A run with nothing to test must not report Pass

- **What broke / risk:** A toolkit that trusts exit codes would report a machine with no GPUs, or with missing tools, as healthy.
- **How it showed up:** While building this copy, the kit was run on a machine with no GPU. The verdict had to come out Incomplete, and it did.
- **Root cause:** In shell-based validation, a skipped check usually exits 0.
- **Fix:** Fail closed. A skipped, missing, unparsable or cancelled check is Incomplete, exit status alone never means Pass, and missing evidence files block a Pass.
- **How we verify it stays fixed:** `tests/smoke.sh` syntax-checks every script, runs a no-GPU pass and fails unless the summary verdict is `Incomplete`. It passes today.
- **Evidence:** `tests/smoke.sh`; build session notes (16 December 2026); README "Safety design".

## 2. Guarded against: stand-in results passed off as real fabric qualification

- **What broke / risk:** The bundled stand-in all-reduce is useful for smoke tests, but its numbers could be mistaken for a real collective benchmark.
- **How it showed up:** Design guard. No incident is claimed.
- **Root cause:** Any number in a report tends to get read as a qualified result.
- **Fix:** `scripts/standin_allreduce.py` results are always recorded as Incomplete. A real harness is plugged in through `NCCL_HARNESS_ENTRY`.
- **How we verify it stays fixed:** The verdict logic in `scripts/05_collect_evidence.sh` and the smoke test above.
- **Evidence:** README "Safety design"; `scripts/standin_allreduce.py`.

## 3. Guarded against: stress tests on a faulted node, and evidence that gets overwritten

- **What broke / risk:** Handover clauses such as "no stress test on a faulted node" and "evidence must survive re-runs" were being enforced by habit, not by tooling.
- **How it showed up:** Design guard taken from real handover checklists. No incident is claimed.
- **Root cause:** Terminal scrollback is not evidence, and a re-run can overwrite the folder from the first attempt.
- **Fix:** A failed or Incomplete required check stops the later stress stages (`FORCE_CONTINUE=1` exists for diagnosis only). Each run writes to its own `RUN_ID` folder.
- **How we verify it stays fixed:** Stage scripts check the earlier verdicts before starting load. The smoke test confirms the evidence layout.
- **Evidence:** README "Safety design"; `scripts/`.

## Lessons that changed how I build

- **Make the verdict derived, not asserted.** Every clause writes a machine-readable result, and the summary is computed from those results.
- **Test the failure path first.** The most important smoke test is the one that proves an empty machine cannot pass.
- **State what was not run.** The real GPU stages have not been run in this copy, and the README says so.
