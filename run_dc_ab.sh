#!/usr/bin/env bash
# Run the baseline and candidate with the same library and nominal SDC.
set -euo pipefail
cd "$(dirname "$0")"
: "${TARGET_LIB:?Set absolute path to your 28 nm standard-cell DB}"
: "${SRAM_DB64:?Set absolute path to TEM5N28HPCPLVTA64X64M4SWSO DB}"
: "${DC_MAX_CORES:=4}"
test -r "$TARGET_LIB"
test -r "$SRAM_DB64"
command -v dc_shell >/dev/null
command -v pt_shell >/dev/null
export TARGET_LIB SRAM_DB64 DC_MAX_CORES
export SIXWAY_STAGE="$PWD" SIXWAY_FLOW="$PWD/flow"
mkdir -p reports
report_root="$(mktemp -d "$PWD/reports/dual_s3_fp16_scale_ab_XXXXXXXX")"
printf 'REPORTS %s\n' "$report_root"
sha256sum "$TARGET_LIB" "$SRAM_DB64" > "$report_root/library.sha256"
for TOP in sixway_dual_s3_e2e_top dual_s3_fp16_scale_e2e_top; do
  export TOP SIXWAY_REPORT="$report_root/$TOP"
  mkdir "$SIXWAY_REPORT"
  (
    cd "$SIXWAY_REPORT"
    dc_shell -f "$SIXWAY_FLOW/dc.tcl" > dc.log 2>&1
    grep -q 'SIXWAY E2E DC MAPPED: GENERATED' dc.log
    pt_shell -f "$SIXWAY_FLOW/pt.tcl" > pt.log 2>&1
    grep -q 'SIXWAY E2E NOMINAL STA: GENERATED' pt.log
    cat pt_metrics.json
    grep -E 'Total cell area|Combinational area|Noncombinational area' dc_area.rpt || true
  )
done
