#!/usr/bin/env bash
# =============================================================================
# manual_result.sh - record the outcome of a MANUAL check (e.g. node_f_reachability,
# a reviewed DCGM "Warn", an XID root-cause review) into this node's results.tsv.
# The newest row for a test wins in 05_collect_evidence.sh; the earlier row stays
# in the file (history is never rewritten).
#
# usage: ./manual_result.sh <test_id> <Pass|Fail|Incomplete> "<reason incl. who/when>" <evidence_file>
# e.g.   ./manual_result.sh node_f_reachability Pass "bastion login + BMC verified by <initials> <date>" evidence/.../00_pre/access_proof.txt
# A Pass requires the evidence file to exist.
# =============================================================================
source "$(dirname "$0")/lib/common.sh"
[[ $# -eq 4 ]] || { sed -n '2,12p' "$0"; exit 2; }
[[ "$2" != Pass || -s "$4" ]] || { echo "evidence file $4 missing/empty - cannot record Pass"; exit 2; }
record_result "$1" "$2" "MANUAL: $3" "$4"
