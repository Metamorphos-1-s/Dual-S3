#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
baseline_ref="${1:-092597455b0004de369190a12225b8b3894e7ba0}"
test_dir=experiments/svt-clock-gating
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

git show "$baseline_ref:rtl/preprocess/fp16_scaled_dual_frontend_sram.sv" |
    sed 's/^module fp16_scaled_dual_frontend_sram /module fp16_scaled_dual_frontend_baseline /'     > "$work_dir/frontend_baseline.sv"

for size in 8 16; do
    obj_dir="$work_dir/obj_$size"
    "${VERILATOR:-verilator}" --binary --timing --assert -Wno-fatal -j "${JOBS:-2}"         --Mdir "$obj_dir" --top-module tb_frontend_compare -GSIZE="$size"         rtl/memory/fp16_group_hssram.sv         rtl/preprocess/fp16_abs_to_fixed.sv rtl/preprocess/fp16_k32_scale.sv         rtl/preprocess/fp16_scaled_fp4_quantizer.sv         rtl/preprocess/fp16_scaled_dual_frontend_sram.sv         "$work_dir/frontend_baseline.sv" "$test_dir/tb_frontend_compare.sv"         > "$work_dir/compile.log" 2>&1 || { tail -80 "$work_dir/compile.log"; exit 1; }
    "$obj_dir/Vtb_frontend_compare"
done
