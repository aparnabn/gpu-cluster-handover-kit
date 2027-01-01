#!/usr/bin/env python3
"""
standin_allreduce.py  -  *** STAND-IN FOR PRE-CHECKS ONLY ***

    THIS IS NOT THE REFERENCE NCCL HARNESS AND IS NOT A SUBSTITUTE FOR IT.
    The acceptance profile expects a versioned, agreed reference all-reduce harness.
    Results from this script must never be presented to the receiving party as
    formal validation, and its bandwidth numbers must not be used to set or check
    the approved performance reference (references from another harness are not
    interchangeable unless both parties approve the substitution in writing).

Purpose: let the operator smoke-test nodes BEFORE the formal run, using the same
method the profile describes, so problems surface early:
  a. payloads 8 B, 1 MiB, 1 GiB, 16 GiB
  b. 2 warmup repetitions
  c. 5 measured repetitions
  d. one process per GPU (launch with torchrun)
  e. correctness check of EVERY output element after EVERY reduction
  f. median timing of the slowest rank per payload
  algbw = bytes / time ; busbw = algbw * 2*(n-1)/n ; decimal GB/s (1e9)

Timing interpretation (document it with the receiving party): per measured repetition each rank
times its all_reduce with CUDA events after a barrier; the script reports
  primary  = max over ranks of (each rank's median of 5)   ["median of slowest rank"]
  alt      = median over reps of (max over ranks per rep)
Confirm which one the real reference harness uses.

Correctness: input element i on rank r = (r+1) * ((i mod 13) + 1) in float32
(exact integers). After SUM, element i must equal n(n+1)/2 * ((i mod 13)+1).
Exact for n*(n+1)/2*13 < 2^24, i.e. up to ~1600 ranks. Input is re-filled before
every reduction (all_reduce is in-place). The check runs on the GPU in chunks.

Launch (single node, one process per GPU):
  torchrun --standalone --nproc_per_node=8 standin_allreduce.py --out result.json
Multi-node: see 04_nccl_multi_node.sh.
Memory: 16 GiB payload needs ~16 GiB + NCCL buffers + ~2 GiB check scratch per GPU.
"""
import argparse, datetime, json, os, socket, statistics, sys, time

import torch
import torch.distributed as dist

PAYLOADS = {"8B": 8, "1MiB": 1 << 20, "1GiB": 1 << 30, "16GiB": 16 << 30}
MOD = 13
CHUNK = 1 << 28  # elements per fill/check chunk (1 GiB of float32)


def fill(t, rank):
    n = t.numel()
    for s in range(0, n, CHUNK):
        e = min(n, s + CHUNK)
        idx = (torch.arange(e - s, device=t.device, dtype=torch.int32) + (s % MOD)) % MOD
        t[s:e] = (idx + 1).to(torch.float32) * float(rank + 1)


def check(t, world):
    """Return number of wrong elements (every element checked)."""
    tri = world * (world + 1) // 2
    bad = 0
    n = t.numel()
    for s in range(0, n, CHUNK):
        e = min(n, s + CHUNK)
        idx = (torch.arange(e - s, device=t.device, dtype=torch.int32) + (s % MOD)) % MOD
        exp = (idx + 1).to(torch.float32) * float(tri)
        bad += int((t[s:e] != exp).sum().item())
    return bad


def main():
    ap = argparse.ArgumentParser(description="STAND-IN all-reduce pre-check (not the reference NCCL harness)")
    ap.add_argument("--out", default="standin_allreduce.json")
    ap.add_argument("--payloads", default="8B,1MiB,1GiB,16GiB",
                    help="comma list from 8B,1MiB,1GiB,16GiB (all four recommended)")
    ap.add_argument("--warmup", type=int, default=2)
    ap.add_argument("--iters", type=int, default=5)
    ap.add_argument("--label", default="", help="e.g. local-path / nic-path / cluster")
    ap.add_argument("--timeout-min", type=int, default=30)
    a = ap.parse_args()

    local_rank = int(os.environ.get("LOCAL_RANK", 0))
    torch.cuda.set_device(local_rank)
    tmo = datetime.timedelta(minutes=a.timeout_min)
    try:  # device_id (PyTorch >= 2.3) binds the communicator to this GPU eagerly
        dist.init_process_group("nccl", timeout=tmo, device_id=torch.device("cuda", local_rank))
    except TypeError:
        dist.init_process_group("nccl", timeout=tmo)
    rank, world = dist.get_rank(), dist.get_world_size()
    dev = torch.device("cuda", local_rank)
    host = socket.gethostname()

    results = []
    for name in [p.strip() for p in a.payloads.split(",") if p.strip()]:
        nbytes = PAYLOADS[name]
        numel = max(1, nbytes // 4)  # float32
        buf = torch.empty(numel, dtype=torch.float32, device=dev)
        times, wrong = [], 0
        for it in range(a.warmup + a.iters):
            fill(buf, rank)
            torch.cuda.synchronize(); dist.barrier()
            st, en = torch.cuda.Event(enable_timing=True), torch.cuda.Event(enable_timing=True)
            st.record(); dist.all_reduce(buf, op=dist.ReduceOp.SUM); en.record()
            torch.cuda.synchronize()
            ms = st.elapsed_time(en)
            w = check(buf, world)          # every element, every reduction (incl. warmups)
            wrong += w
            if it >= a.warmup:
                times.append(ms / 1000.0)
        # gather per-rank timing + correctness
        t_local = torch.tensor(times, dtype=torch.float64, device=dev)
        t_all = [torch.zeros_like(t_local) for _ in range(world)]
        dist.all_gather(t_all, t_local)
        w_t = torch.tensor([wrong], dtype=torch.int64, device=dev)
        dist.all_reduce(w_t)
        if rank == 0:
            per_rank = [x.tolist() for x in t_all]
            med_per_rank = [statistics.median(r) for r in per_rank]
            slow_rank = max(range(world), key=lambda r: med_per_rank[r])
            t_primary = med_per_rank[slow_rank]
            t_alt = statistics.median([max(per_rank[r][i] for r in range(world)) for i in range(a.iters)])
            algbw = nbytes / t_primary / 1e9
            busbw = algbw * 2 * (world - 1) / world
            results.append({"payload": name, "bytes": nbytes, "elements": numel, "dtype": "float32",
                            "warmups": a.warmup, "measured": a.iters,
                            "wrong_elements_all_ranks": int(w_t.item()), "correct": int(w_t.item()) == 0,
                            "slowest_rank": slow_rank, "time_s_median_slowest_rank": t_primary,
                            "time_s_alt_median_of_per_rep_max": t_alt,
                            "algbw_GBps": algbw, "busbw_GBps": busbw,
                            "per_rank_times_s": per_rank})
            print(f"[{a.label}] {name:6s} n={world} correct={int(w_t.item())==0} "
                  f"t={t_primary*1e3:.3f}ms algbw={algbw:.2f}GB/s busbw={busbw:.2f}GB/s", flush=True)
        del buf; torch.cuda.empty_cache()

    if rank == 0:
        out = {"tool": "standin_allreduce.py", "STAND_IN": True,
               "WARNING": "Pre-check stand-in only. NOT the reference NCCL harness. Not valid as formal evidence.",
               "label": a.label, "world_size": world, "utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
               "host_rank0": host, "torch": torch.__version__, "cuda": torch.version.cuda,
               "nccl": ".".join(map(str, torch.cuda.nccl.version())),
               "busbw_formula": "algbw*2*(n-1)/n", "units": "decimal GB/s",
               "results": results}
        json.dump(out, open(a.out, "w"), indent=2)
    dist.barrier()
    dist.destroy_process_group()
    return 0


if __name__ == "__main__":
    sys.exit(main())
