#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf '%s\n' 'Usage: bash run_sim.sh [path/to/rtl/postprocess]' >&2
  exit 2
fi
package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
sim_tmp=$(mktemp -d "${TMPDIR:-/tmp}/dual_s3_simd.XXXXXXXX")
trap 'rm -rf -- "$sim_tmp"' EXIT

sources=(
  "$package_dir/rtl/dual_s3_fp16_simd_lane.sv"
  "$package_dir/rtl/dual_s3_fp16_simd.sv"
  "$package_dir/rtl/dual_s3_simd_epilogue.sv"
)

run_top() {
  local sim_top=$1
  local sim_arg=$2
  shift 2
  local sim_plusargs=()
  if [[ -n "$sim_arg" ]]; then
    sim_plusargs=("$sim_arg")
  fi
  if [[ -n "${SIMD_VERILATOR:-}" ]] || { ! command -v iverilog >/dev/null && command -v verilator >/dev/null; }; then
    local sim_warning_flags=(-Wno-TIMESCALEMOD)
    if [[ "$sim_top" == tb_dual_s3_cacc_simd ]]; then
      # The existing CAcc RTL reports width warnings in Verilator.
      sim_warning_flags+=(-Wno-fatal)
    fi
    "${SIMD_VERILATOR:-verilator}" --binary --timing -CFLAGS -std=c++20 -j 2 \
      --Mdir "$sim_tmp/$sim_top" "${sim_warning_flags[@]}" --top-module "$sim_top" "${sources[@]}" "$@"
    "$sim_tmp/$sim_top/V$sim_top" "${sim_plusargs[@]}"
  elif command -v iverilog >/dev/null && command -v vvp >/dev/null; then
    iverilog -g2012 -s "$sim_top" -o "$sim_tmp/$sim_top.vvp" "${sources[@]}" "$@"
    vvp "$sim_tmp/$sim_top.vvp" "${sim_plusargs[@]}"
  elif command -v irun >/dev/null; then
    (cd -- "$sim_tmp" && irun -sv -top "$sim_top" "${sources[@]}" "$@" "${sim_plusargs[@]}")
  else
    printf '%s\n' 'Install iverilog/vvp or Verilator, or load the server EDA environment for irun.' >&2
    return 1
  fi
}

python3 "$package_dir/tests/gen_vectors.py" "$sim_tmp/vectors.txt" --random-beats "${SIMD_RANDOM_BEATS:-25000}"
run_top tb_dual_s3_fp16_simd "+VECTORS=$sim_tmp/vectors.txt" "$package_dir/tests/tb_dual_s3_fp16_simd.sv"

if [[ $# -eq 1 ]]; then
  cacc_rtl=$(cd -- "$1" && pwd)
  run_top tb_dual_s3_cacc_simd "" \
    "$cacc_rtl/signed_pow2_align_sat.sv" \
    "$cacc_rtl/signed_int_pow2_to_fp16.sv" \
    "$cacc_rtl/pow2_cacc_dequant_stream.sv" \
    "$package_dir/tests/tb_dual_s3_cacc_simd.sv"
fi
