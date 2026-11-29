#!/usr/bin/env python3
"""Reproduce DUAL S3 GAcc RTL simulation and formal checks."""
import argparse
from pathlib import Path
import re
import subprocess

from run_synth import MODES


def run(command, root, log):
    with log.open("w") as stream:
        result = subprocess.run(command, cwd=root, stdout=stream, stderr=subprocess.STDOUT)
    if result.returncode:
        raise RuntimeError(f"Command failed. See {log}")
    return log.read_text()


def simulate(args):
    pkg = Path("rtl/pkg/fp4_types_pkg.sv")
    sources = [pkg, *(p.relative_to(args.root) for p in
                       sorted((args.root / "rtl").rglob("*.sv"))
                       if p.relative_to(args.root) != pkg)]
    flags = ["--binary", "--timing", "--assert", "-Wno-fatal", "-j", str(args.jobs),
             "-CFLAGS", "-std=c++20", "+incdir+vectors"]
    if args.pip_verilator_workaround:
        flags += ["-MAKEFLAGS", "CFG_CXXFLAGS_PCH_I=-include"]

    def test(name, tb, options):
        build = args.out / ("obj_" + name)
        run([args.verilator, *flags, "--top-module", tb, "--Mdir", str(build),
             *options, *map(str, sources), f"tb/{tb}.sv"],
            args.root, args.out / (name + "_build.log"))
        return run([str(build / ("V" + tb))], args.root, args.out / (name + ".log"))

    variants = (args.variant,) if args.variant else tuple(MODES)
    reference = None
    for variant in variants:
        split, narrow = MODES[variant]
        text = test("e2e_" + variant, "tb_sixway_dual_s3_e2e",
                    [f"-GGACC_SPLIT={split}", f"-GGACC_NARROW={narrow}"])
        cycles = re.findall(r"^SIXWAY_EPOCH_PASS .* cycles=(\d+)$", text, re.M)
        if len(cycles) != 2 or "final_lane_checks=11776" not in text or "SIXWAY_CLEAR_PASS" not in text:
            raise ValueError(f"Missing E2E coverage in {variant}")
        if reference is not None and cycles != reference:
            raise ValueError(f"E2E cycle mismatch in {variant}")
        reference = cycles
        print(f"{variant} E2E PASS cycles={'/'.join(cycles)}", flush=True)
    if not args.variant:
        text = test("extrema", "tb_gacc_k32_extrema", [])
        marker = "GACC_K32_EXTREMA_PASS variants=4 groups=10 checks=10240 positive=9216 negative=-9216"
        if marker not in text:
            raise ValueError("Missing K32 stress coverage")
        print(marker, flush=True)


def prove(args):
    for width in (15, 16):
        script = (
            "read_verilog -sv rtl/datapath/signed_magnitude_accum.sv; "
            "copy signed_magnitude_accum gold; copy signed_magnitude_accum candidate; "
            f"chparam -set GACC_W {width} gold; "
            f"chparam -set GACC_W {width} -set SPLIT_UPDATE 1 candidate; "
            "proc; miter -equiv -flatten gold candidate proof; hierarchy -top proof; "
            "async2sync; opt; sat -verify -tempinduct -seq 2 -prove trigger 0 -set-init-zero"
        )
        text = run([args.yosys, "-Q", "-p", script], args.root,
                   args.out / f"formal_split_{width}.log")
        if "Induction step proven: SUCCESS!" not in text:
            raise ValueError(f"Missing sequential induction result at width {width}")
        print(f"split W{width} sequential induction PASS", flush=True)
    script = ("read_verilog -sv tb/formal_k32_range.sv; prep -top formal_k32_range; "
              "sat -verify -set legal 1 -prove proven 1")
    text = run([args.yosys, "-Q", "-p", script], args.root, args.out / "formal_k32_range.log")
    if "no model found: SUCCESS!" not in text:
        raise ValueError("Missing K32 range proof result")
    print("K32 range and sign extension PASS", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).parent / "rtl_snapshot")
    parser.add_argument("--out", type=Path, default=Path("check_out"))
    parser.add_argument("--check", choices=("all", "sim", "formal"), default="all")
    parser.add_argument("--variant", choices=MODES)
    parser.add_argument("--verilator", default="verilator")
    parser.add_argument("--yosys", default="yosys")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--pip-verilator-workaround", action="store_true")
    args = parser.parse_args()
    args.root, args.out = args.root.resolve(), args.out.resolve()
    args.out.mkdir(exist_ok=True, parents=True)
    if args.check in ("all", "formal"):
        prove(args)
    if args.check in ("all", "sim"):
        simulate(args)


if __name__ == "__main__":
    main()
