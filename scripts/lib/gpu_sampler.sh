#!/usr/bin/env bash
# Background GPU health sampler used during DCGM / memtest / NCCL runs.
# Read-only nvidia-smi polling -> CSV.
# usage: gpu_sampler.sh start <csv> ; gpu_sampler.sh stop <csv>
set -u
act="$1"; csv="$2"
if [[ "$act" == start ]]; then
  for p in clocks_event_reasons clocks_throttle_reasons; do
    q="timestamp,index,uuid,temperature.gpu,power.draw,clocks.sm,utilization.gpu,ecc.errors.uncorrected.volatile.total,$p.hw_thermal_slowdown,$p.hw_power_brake_slowdown,$p.sw_power_cap"
    if nvidia-smi --query-gpu="$q" --format=csv,nounits >/dev/null 2>&1; then
      nohup nvidia-smi --query-gpu="$q" --format=csv,nounits -l "${SAMPLE_SECS:-5}" > "$csv" 2>&1 &
      echo $! > "$csv.pid"; exit 0
    fi
  done
  echo "sampler: no supported query" > "$csv"; exit 1
else
  [[ -f "$csv.pid" ]] && kill "$(cat "$csv.pid")" 2>/dev/null; rm -f "$csv.pid"; exit 0
fi
