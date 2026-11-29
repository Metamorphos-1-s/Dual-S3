#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
sim="${1:-verilator}"
python3 model/generate_vectors.py
for top in tb_numeric tb_cacc_extrema tb_e2e; do
  case "$sim" in
    verilator)
      "${VERILATOR:-verilator}" --binary --timing --assert -Wno-fatal -j "${JOBS:-2}" \
        --output-split 0 --output-split-cfuncs 0 \
        --Mdir "build/obj_$top" --top-module "$top" \
        -f rtl.f "tb/$top.sv" > "build/$top.compile.log" 2>&1 ||
          { tail -60 "build/$top.compile.log"; exit 1; }
      "build/obj_$top/V$top" | tee "build/$top.run.log"
      ;;
    irun)
      "${IRUN:-irun}" -64bit -sv -timescale 1ns/1ps -access +rwc -f rtl.f "tb/$top.sv" -top "$top" \
        -nclibdirname "build/irun_$top" -logfile "build/$top.irun.log"
      ;;
    *)
      printf 'Usage: %s [verilator|irun]\n' "$0" >&2
      exit 2
      ;;
  esac
done
