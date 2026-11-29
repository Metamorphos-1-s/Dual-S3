#!/usr/bin/env python3
"""Map the real DUAL S3 PE and 16x16 K32 array with generic CMOS gates."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess


ARRAY = "mixshift_array16x16_flat_c16_row_triple_top"
PE = "mixshift_row_triple_pe_core"
MODES = {"orig": (0, 0), "split": (1, 0), "narrow": (0, 1), "both": (1, 1)}


def summary(netlist, top):
    module = netlist["modules"][top]
    logic = []
    sinks = []
    depth = {bit: 0 for port in module["ports"].values() if port["direction"] == "input"
             for bit in port["bits"]}
    depth.update({"0": 0, "1": 0})
    registers = Counter()
    gates = Counter()
    for cell in module["cells"].values():
        kind = cell["type"]
        if kind == "$scopeinfo":
            continue
        if re.fullmatch(r"\$_[A-Z]*DFF[A-Z]*_[A-Z0-9]+_", kind):
            registers[kind] += 1
            depth.update({bit: 0 for bit in cell["connections"]["Q"]})
            sinks += [bit for pin, bits in cell["connections"].items()
                      if pin not in ("C", "Q") for bit in bits]
        else:
            gates[kind] += 1
            logic.append(cell)
    while logic:
        pending = []
        for cell in logic:
            inputs = [bit for pin, direction in cell["port_directions"].items()
                      if direction == "input" for bit in cell["connections"][pin]]
            if any(bit not in depth for bit in inputs):
                pending.append(cell)
                continue
            outputs = [bit for pin, direction in cell["port_directions"].items()
                       if direction == "output" for bit in cell["connections"][pin]]
            depth.update({bit: 1 + max(depth[i] for i in inputs) for bit in outputs})
        if len(pending) == len(logic):
            raise ValueError(f"{top} contains unresolved or unrecognized cells")
        logic = pending
    sinks += [bit for port in module["ports"].values() if port["direction"] == "output"
              for bit in port["bits"]]
    return {"gates": sum(gates.values()), "register_bits": sum(registers.values()),
            "max_comb_levels": max(depth[bit] for bit in sinks), "gate_types": gates,
            "register_types": registers}


def run_one(args, scope, variant):
    split, narrow = MODES.get(variant, (0, 0))
    top = PE if scope == "pe" else ARRAY
    if scope == "pe":
        params = f"-set LOCAL_GACC_W {16-narrow} -set GACC_SPLIT_UPDATE {split}"
    else:
        params = f"-set S3_GACC_SPLIT {split} -set S3_GACC_NARROW {narrow}"
    root = args.baseline_root if variant == "stock" else args.root
    parameter_command = "" if variant == "stock" else f"chparam {params} {top}; "
    tag = f"{scope}_{variant}"
    mapped = args.out / (tag + ".json")
    script = (
        "read_verilog -sv rtl/codec/*.sv rtl/datapath/*.sv rtl/control/*.sv "
        "rtl/pe/mixshift*sv rtl/array/mixshift_array_boundary_pipeline.sv "
        f"rtl/top/{ARRAY}.sv; {parameter_command}"
        f"synth -top {top} -flatten -noabc; abc -g cmos; clean -purge; "
        f"check -assert; write_json {json.dumps(str(mapped))}"
    )
    log = args.out / (tag + ".log")
    with log.open("w") as stream:
        ret = subprocess.run([args.yosys, "-Q", "-p", script], cwd=root,
                             stdout=stream, stderr=subprocess.STDOUT)
    if ret.returncode:
        raise RuntimeError(f"Mapping failed. See {log}")
    counts = summary(json.loads(mapped.read_text()), top)
    print(tag, *(counts[k] for k in ("gates", "register_bits", "max_comb_levels")), flush=True)
    return scope, variant, counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).parent / "rtl_snapshot")
    parser.add_argument("--baseline-root", type=Path, help="Optional unpatched RTL root")
    parser.add_argument("--out", type=Path, default=Path("synth_out"))
    parser.add_argument("--yosys", default="yosys")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    args.root, args.out = args.root.resolve(), args.out.resolve()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.baseline_root:
        args.baseline_root = args.baseline_root.resolve()
    variants = (*MODES, "stock") if args.baseline_root else tuple(MODES)
    results = {"pe": {}, "array16x16": {}}
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        futures = [executor.submit(run_one, args, scope, mode)
                   for scope in results for mode in variants]
        for future in futures:
            scope, mode, counts = future.result()
            results[scope][mode] = counts
    results["gate_set"] = "ABC cmos"
    (args.out / "summary.json").write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
