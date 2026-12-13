#!/usr/bin/env python3
"""Replay SVT power, or synthesize one lower-voltage or clock-gated case."""

import argparse
from decimal import Decimal
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from breakdown import SCOPES, summarize, write_figures
from power_activity import HERE, MW, NUMBER, TOP, digest, parse_power, require, run_checked, sram_activity


FAMILIES = {'std': r'tcbn28hpcplusbwp7t30p140(?:svt)?_?',
            'sram': r'tem5n28hpcplvta64x64m4swso(?:_\d+[a-z])?_?'}
FILE = re.compile(r'(?P<prefix>.+?)tt(?P<voltage>0p\d+|1p0|1)v25c(?:_(?P<view>nldm|ccs))?'
                  r'\.(?P<suffix>db|lib(?:\.gz)?)$', re.I)
E2E_PASS = 'E2E_PASS K256+K96 accepted=352 groups=11 outputs=512 first_input_cycles=256'
POWER_COMPLETE = 'VT_POWER_COMPLETE'
CG_MIN_BITS = 8
SELECTIVE_CG = r'''
set max_stats [get_cells -hierarchical -quiet -filter {full_name =~ u_frontend/stat_max_bits_reg*}]
set protected_count [sizeof_collection $max_stats]
if {$protected_count == 0} {error "Cannot find the frontend running-maximum registers"}
if {[set_clock_gating_objects -exclude [get_object_name $max_stats]] ne "1"} {
  error "Could not exclude the running-maximum registers from clock gating"
}
puts "SVT_CG_MAX_STATS_EXCLUDED $protected_count"
'''
CG_COMPILE = r'''
set cg_style_status 0
redirect -tee -variable cg_style_output {
  set cg_style_status [set_clock_gating_style -sequential_cell latch -positive_edge_logic and -negative_edge_logic or -minimum_bitwidth @CG_MIN_BITS@]
}
if {$cg_style_status ne "1" || [regexp -line -nocase {^[ \t]*(Error|Fatal):|\(PWR-(191|132)\)} $cg_style_output]} {
  puts stderr "Error: DC did not accept the requested discrete clock-gating style"
  exit 1
}
puts "SVT_CG_STYLE discrete_latch min_bits=@CG_MIN_BITS@"
compile_ultra -no_autoungroup -gate_clock
redirect [file join $REPORT_DIR dc_clock_gating.rpt] {report_clock_gating}
'''.replace('@CG_MIN_BITS@', str(CG_MIN_BITS))


def corner(path):
    match = FILE.fullmatch(path.name)
    if match:
        for kind, family in FAMILIES.items():
            if re.fullmatch(family, match['prefix'], re.I):
                return kind, Decimal(match['voltage'].replace('p', '.')), match['view'], match['suffix']
    return None


def inventory(roots):
    matches = {'std': [], 'sram': []}
    seen = set()
    for root in roots:
        if not root.is_dir():
            continue
        for folder, _, names in os.walk(root):
            for name in names:
                path = Path(folder) / name
                spec = corner(path)
                if spec and path not in seen and os.access(path, os.R_OK):
                    matches[spec[0]].append((path, *spec[1:]))
                    seen.add(path)
    return matches


def use_db(kind, voltage, explicit, matches):
    if explicit:
        path = explicit.absolute()
        spec = corner(path)
        require(path.is_file() and spec and spec[0:2] == (kind, voltage) and spec[3] == 'db'
                and (kind != 'std' or spec[2] != 'ccs'), f'Wrong {kind} family, voltage, timing model, or format: {path}')
        return path
    paths = sorted(path for path, volts, view, suffix in matches[kind]
                   if volts == voltage and suffix == 'db' and view != 'ccs')
    require(paths, f'No matched {kind} DB at TT {voltage} V 25 C. Run --inventory.')
    require(len({digest(path) for path in paths}) == 1,
            f'Multiple different {kind} DBs. Select --{kind}-db from: ' + ', '.join(map(str, paths)))
    return paths[0]


def activity_window(log):
    require(E2E_PASS in log.splitlines(), 'Missing successful end-to-end workload completion')
    ticks = []
    for key in ('START', 'STOP'):
        match = re.search(rf'^POWER_{key}_PS (\d+)\s*$', log, re.M)
        require(match, f'Missing power window {key}')
        ticks.append(int(match[1]))
    start, stop = ticks
    require(stop - start == 481000, f'Unexpected activity window: {ticks}')
    return start, stop


def workload_metadata(scratch, start, stop):
    return {'window_ns': [start / 1000, stop / 1000], 'logical_macs': 352 * 256,
            'input_sha256': digest(scratch / 'build/input.hex')}


def rtl_activity(rtl, irun, scratch, output):
    (scratch / 'rtl').symlink_to(rtl / 'rtl', target_is_directory=True)
    shutil.copyfile(rtl / 'rtl.f', scratch / 'rtl.f')
    build = scratch / 'build'
    subprocess.run([sys.executable, str(HERE / 'generate_vectors.py')], cwd=scratch, check=True)
    log = run_checked([irun, '-64bit', '-sv', '-timescale', '1ns/1ps', '-access', '+rwc',
                       '-f', 'rtl.f', str(HERE / 'tb_e2e.sv'), '-top', 'tb_e2e',
                       '-nclibdirname', str(scratch / 'INCA_libs'),
                       '-logfile', str(output / 'irun_detail.log')], scratch, output / 'irun.log', E2E_PASS)
    start, stop = activity_window(log)
    activity = output / 'sram_activity.tsv'
    unknown = sram_activity(build / 'sram_samples.txt', activity, start, stop)
    vcd = build / 'rtl_activity.vcd'
    meta = {**workload_metadata(scratch, start, stop), 'vcd_sha256': digest(vcd),
            'max_sram_q_unknown_ns': unknown}
    env = {'VT_START_NS': str(Decimal(start) / 1000), 'VT_STOP_NS': str(Decimal(stop) / 1000),
           'VT_VCD': str(vcd), 'VT_SRAM_ACTIVITY': str(activity)}
    print(f'ACTIVITY_WINDOW {stop-start} ps, {meta["logical_macs"]} logical MAC', flush=True)
    return meta, env


def synthesize(rtl, dc, pt, out, env, gated, selective):
    directory = out / 'mapping'
    directory.mkdir()
    tcl_text = (rtl / 'flow/dc.tcl').read_text()
    if gated:
        command = '\ncompile_ultra -no_autoungroup\n'
        require(tcl_text.count(command) == 1, 'Cannot locate expected compile_ultra command')
        compile_text = SELECTIVE_CG + CG_COMPILE if selective else CG_COMPILE
        if selective:
            compile_text += 'redirect [file join $REPORT_DIR dc_clock_ungated.rpt] {report_clock_gating -ungated}\n'
        tcl_text = tcl_text.replace(command, compile_text)
        # Start recording guidance before elaboration as well as clock insertion.
        tcl_text = tcl_text.replace('set TOP $::env(TOP)\n',
            'set TOP $::env(TOP)\nset_svf [file join $REPORT_DIR clock_gated.svf]\n', 1)
    tcl = directory / 'dc_svt.tcl'
    tcl.write_text(tcl_text)
    run_env = dict(env, TOP=TOP, SIXWAY_STAGE=str(rtl), SIXWAY_FLOW=str(rtl / 'flow'), SIXWAY_REPORT=str(directory))
    log = run_checked([dc, '-f', str(tcl)], directory, directory / 'dc.log', 'SIXWAY E2E DC MAPPED: GENERATED', run_env)
    gating = {}
    if gated:
        require(f'SVT_CG_STYLE discrete_latch min_bits={CG_MIN_BITS}' in log.splitlines(),
                'Missing accepted discrete clock-gating configuration')
        gating = read_clock_gating(directory / 'dc_clock_gating.rpt')
        if selective:
            excluded = re.search(r'^SVT_CG_MAX_STATS_EXCLUDED ([1-9]\d*)\s*$', log, re.M)
            require(excluded, 'The running-maximum exclusion was not applied')
            gating['clock_gating_excluded_max_stat_objects'] = int(excluded[1])
        print(f'SVT_CG_INSERTED elements={gating["clock_gating_elements"]} '
              f'gated_registers={gating["clock_gated_registers"]}', flush=True)
    pt_script = HERE.parents[1] / 'flow/pt.tcl'
    run_checked([pt, '-f', str(pt_script)], directory, directory / 'pt.log',
                'SIXWAY E2E NOMINAL STA: GENERATED', run_env)
    timing = json.loads((directory / 'pt_metrics.json').read_text())
    report = (directory / 'dc_area.rpt').read_text()
    match = re.search(rf'^\s*Total cell area\s*:\s*({NUMBER})', report, re.M)
    require(match, 'Cannot read DC total cell area')
    return directory, {**timing, **gating, 'total_cell_area': float(match[1])}


def read_clock_gating(path):
    report = path.read_text()
    counts = {'clock_gating_style': 'discrete_latch', 'clock_gating_minimum_bitwidth': CG_MIN_BITS}
    for key, label in [('clock_gating_elements', 'clock gating elements'),
                       ('clock_gated_registers', 'gated registers')]:
        match = re.search(rf'^\s*\|?\s*Number of {label}\s*\|\s*(\d[\d,]*)\b', report, re.M | re.I)
        require(match, f'Cannot read {label} from {path}')
        counts[key] = int(match[1].replace(',', ''))
    require(counts['clock_gating_elements'] > 0 and counts['clock_gated_registers'] > 0,
            f'DC inserted no effective clock gating. See {path}')
    return counts


def scale_for(label, report):
    match = re.search(rf'{label} Power Units\s*=\s*({NUMBER})\s*(mW|uW|nW|pW|W)\b', report)
    require(match, f'No {label} power units in PrimeTime report')
    return float(match[1]) * MW[match[2]]


def mapped_netlist(directory, timing):
    netlist = directory / f'{TOP}_mapped.v'
    require(netlist.is_file() and netlist.stat().st_size > 0, f'Missing mapped netlist: {netlist}')
    require(timing['top'] == TOP and timing['nominal_clock_ns'] == 1 and timing['sram64_count'] == 10,
            'Unexpected top, SRAM inventory, or nominal clock')
    return netlist


def collect_case(source, output, netlist, timing, meta):
    log = (source / 'pt_power.log').read_text(errors='replace')
    require(POWER_COMPLETE in log.splitlines() and not re.search(r'^\s*(?:Error:|Fatal:)', log, re.M),
            f'PrimeTime power run did not complete successfully: {source / "pt_power.log"}')
    activity = re.search(r'^VT_ACTIVITY_CHECK file_inputs=(46[34])/464 sram_pins=1990\s*$', log, re.M)
    require(activity, 'Missing validated full primary/SRAM activity')
    count = re.search(r'^SVT_LEAF_EXPORT count=(\d+)\s*$', log, re.M)
    require(count and int(count[1]) > 0, 'Missing PrimeTime leaf export count')
    report = (source / 'pt_power.rpt').read_text()
    pwr = parse_power(report)
    v_reported = re.search(rf'Global Operating Voltage\s*=\s*({NUMBER})', report, re.I)
    if v_reported:
        actual_v = float(v_reported[1])
        require(abs(actual_v - meta['voltage']) < .0005, f'PrimeTime reports unexpected operating voltage {actual_v} V')
        meta['pt_reported_voltage'] = actual_v
    duration = meta['window_ns'][1] - meta['window_ns'][0]
    leaves = source / 'leaf_power.tsv'
    groups = summarize(leaves, output, duration, meta['logical_macs'], timing['total_cell_area'],
                       pwr['total_mw'], scale_for('Dynamic', report), scale_for('Leakage', report), int(count[1]))
    return {**meta, **groups, 'setup_slack_ns': timing['setup_slack_ns'], 'netlist_sha256': digest(netlist),
            'leaf_export_cells': int(count[1]), 'leaf_export_sha256': digest(leaves),
            'power_report_sha256': digest(source / 'pt_power.rpt'),
            'sram_activity_sha256': digest(source / 'sram_activity.tsv'),
            'timing_pass': timing['setup_slack_ns'] >= 0, 'total_cell_area': timing['total_cell_area'],
            'power': {**pwr, 'whole_pj_per_mac': pwr['total_mw'] * duration / meta['logical_macs']}}


def report_text(records):
    lines = ['| SVT case | Setup slack (ps) | Whole area (library units) | Whole avg (mW) | Whole pJ/MAC |',
             '|---|---:|---:|---:|---:|']
    for case in records:
        p = case['power']
        lines.append(f'| {case["label"]} | {1000*case["setup_slack_ns"]:+.3f} | {case["total_cell_area"]:.3f} | '
                     f'{p["total_mw"]:.4f} | {p["whole_pj_per_mac"]:.6f} |')
    for case in records:
        lines.append(f'\n{case["label"]}: PT whole top minus known leaf power '
                     f'{case["pt_minus_known_leaf_mw"]:+.6f} mW; missing whole-top leaf power '
                     f'{case["whole_missing_power_cells"]}.')
        if case.get('negative_internal_leaf_cells'):
            lines.append(f'- Signed internal power kept for {case["negative_internal_leaf_cells"]} leaves '
                         f'(minimum {case["min_internal_leaf_mw"]:.6g} mW).')
        for scope in SCOPES:
            parts = case['scopes'][scope].values()
            area = sum(p['area_per_pe'] for p in parts)
            energy = sum(p['known_pj_per_mac'] for p in parts)
            missing = sum(p['missing_power'] for p in parts)
            lines.append(f'- {scope}: area/PE {area:.6f}, known pJ/logical MAC {energy:.8f}, missing leaves {missing}.')
        if not case['timing_pass']:
            lines.append('- This case fails setup at 1 GHz. Its 1 GHz activity estimate is diagnostic.')
        if case['clock_gated']:
            lines.append(f'- Discrete latch gating, {case["clock_gating_elements"]} elements and '
                         f'{case["clock_gated_registers"]} gated registers.')
            if 'clock_gating_excluded_max_stat_objects' in case:
                lines.append(f'- Running-maximum objects excluded from clock gating: '
                             f'{case["clock_gating_excluded_max_stat_objects"]}.')
            lines.append('- Clock-gated experimental netlist. Inspect mapping and confirm equivalence before adoption.')
    if len(records) == 2:
        base, candidate = records
        lines.extend(['', '| Power (mW) | Baseline | Candidate | Change |', '|---|---:|---:|---:|'])
        for label, key in [('Whole top', 'total_mw'), ('Dynamic', 'dynamic_mw'), ('Leakage', 'leakage_mw'),
                           ('PT clock group', 'clock_group_mw'), ('PT memory group', 'memory_group_mw')]:
            value = base['power'].get(key)
            new = candidate['power'].get(key)
            if value is not None and new is not None:
                change = f'{100*(new/value-1):+.2f}%' if value else '—'
                lines.append(f'| {label} | {value:.4f} | {new:.4f} | {change} |')
    return '\n'.join(lines) + '\n'


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--run-dir', type=Path, required=True, help='Completed dual_s3_fp16_scale_vt_... directory')
    action = cli.add_mutually_exclusive_group()
    action.add_argument('--inventory', action='store_true', help='List matching readable TT 25 C corner files and exit')
    action.add_argument('--voltage', type=Decimal, choices=[Decimal('0.9'), Decimal('0.8')], help='Remap using same-voltage SVT and SRAM DBs')
    action.add_argument('--gate-clock', action='store_true', help='Remap at 1.0 V with experimental discrete latch clock gating')
    action.add_argument('--resume-power-dir', type=Path, help='Generate baseline figures from completed 1.0 V reports offline')
    cli.add_argument('--std-db', type=Path, help='Explicit low-voltage SVT NLDM DB')
    cli.add_argument('--sram-db', type=Path, help='Explicit low-voltage SRAM DB')
    cli.add_argument('--search-root', action='append', type=Path, help='Additional corner file search root')
    cli.add_argument('--baseline', type=Path, help='Previously generated nominal svt_result.json to include')
    cli.add_argument('--exclude-max-stat-gating', action='store_true',
                     help='Keep the running-maximum register bank on the parent clock')
    cli.add_argument('--rtl-root', type=Path, help='Use this checkout for a clock-gated RTL candidate')
    cli.add_argument('--case-label', help='Distinct label for offline comparisons of several candidates')
    cli.add_argument('--irun', default='irun')
    cli.add_argument('--cores', type=int, choices=range(1, 17), default=4, metavar='1..16')
    args = cli.parse_args()
    if not args.voltage and (args.std_db or args.sram_db):
        cli.error('Use --std-db and --sram-db with --voltage')
    if args.baseline and not (args.gate_clock or args.voltage):
        cli.error('Use --baseline with --gate-clock or --voltage')
    if (args.exclude_max_stat_gating or args.rtl_root) and not args.gate_clock:
        cli.error('--exclude-max-stat-gating and --rtl-root require --gate-clock')
    report = args.run_dir.resolve()
    rtl = args.rtl_root.resolve() if args.rtl_root else report.parent.parent
    manifest = json.loads((report / 'comparison.json').read_text())
    require(not manifest['failures'], 'Prior VT comparison did not complete')
    original = manifest['results']['svt']
    std, sram = Path(original['library']), Path(manifest['sram_db'])
    if args.inventory or (args.voltage and (not args.std_db or not args.sram_db)):
        roots = [std.parent, sram.parent, *(args.search_root or [])]
        matches = inventory(roots)
        for kind, records in matches.items():
            for path, volts, view, suffix in sorted(records):
                print(f'CORNER {kind} {volts} V TT 25 C {view or "default"} {suffix}: {path}', flush=True)
        for volts in (Decimal('0.9'), Decimal('0.8')):
            counts = [sum(v == volts and ext == 'db' and view != 'ccs' for _, v, view, ext in matches[kind])
                      for kind in ('std', 'sram')]
            print(f'PAIR {volts}V std_db={counts[0]} sram_db={counts[1]}', flush=True)
        if args.inventory:
            return
    sdc = rtl / 'flow/matched_pre_layout.sdc'
    require(digest(sdc) == manifest['sdc_sha256'], 'SDC differs from the completed VT run')
    require(digest(std) == original['library_sha256'] and digest(sram) == manifest['sram_db_sha256'],
            'Nominal SVT/SRAM DB differs from the completed VT run')
    voltage = args.voltage or Decimal('1.0')
    if args.voltage:
        have = matches if not (args.std_db and args.sram_db) else None
        std = use_db('std', voltage, args.std_db, have)
        sram = use_db('sram', voltage, args.sram_db, have)
    source = args.resume_power_dir.resolve() if args.resume_power_dir else None
    if source:
        require(source.parent == report and source.name.startswith('svt_low_power_')
                and not (source / 'mapping').exists(), 'Use an original nominal power directory under --run-dir')
        start, stop = activity_window((source / 'irun.log').read_text(errors='replace'))
    else:
        irun = shutil.which(args.irun) if args.irun else None
        dc = shutil.which(manifest['dc_shell']) if (args.voltage or args.gate_clock) else None
        pt = shutil.which(manifest['pt_shell'])
        require(irun and pt and (dc or not (args.voltage or args.gate_clock)),
                'Check the configured irun, DC and PrimeTime executables')
        irun = str(Path(irun).absolute())
    gating_label = ' + selective CG' if args.exclude_max_stat_gating else ' + discrete CG'
    label = args.case_label or (f'{voltage:.1f} V' + (gating_label if args.gate_clock else ''))
    output = Path(tempfile.mkdtemp(prefix='svt_low_power_', dir=report))
    print(f'SVT_REPORTS {output}\nSVT_CORNER {label} std={std} sram={sram}', flush=True)
    with tempfile.TemporaryDirectory(prefix='dual_s3_svt_') as scratch:
        directory, timing = report / 'svt', original
        if source:
            print(f'SVT_RESUME {source}', flush=True)
            subprocess.run([sys.executable, str(HERE / 'generate_vectors.py')], cwd=scratch, check=True)
            meta = workload_metadata(Path(scratch), start, stop)
            meta.update(resumed_from=str(source), vcd_sha256=None, max_sram_q_unknown_ns=None)
        else:
            env = dict(os.environ, TARGET_LIB=str(std), SRAM_DB64=str(sram), VT_SDC=str(sdc),
                       TMPDIR=scratch, TMP=scratch, TEMP=scratch, DC_MAX_CORES=str(args.cores))
            if dc:
                directory, timing = synthesize(rtl, dc, pt, output, env, args.gate_clock,
                                               args.exclude_max_stat_gating)
            print(f'SETUP_SLACK {timing["setup_slack_ns"]:+.6f} ns @ 1.0 ns', flush=True)
            meta, activity_env = rtl_activity(rtl, irun, Path(scratch), output)
            if args.gate_clock:
                for key in ('clock_gating_style', 'clock_gating_minimum_bitwidth',
                            'clock_gating_elements', 'clock_gated_registers'):
                    meta[key] = timing[key]
                if args.exclude_max_stat_gating:
                    meta['clock_gating_excluded_max_stat_objects'] = timing['clock_gating_excluded_max_stat_objects']
        meta.update(label=label, voltage=float(voltage), clock_gated=args.gate_clock,
                    std_db=str(std), sram_db=str(sram), std_sha256=digest(std), sram_sha256=digest(sram),
                    sdc_sha256=manifest['sdc_sha256'])
        netlist = mapped_netlist(directory, timing)
        if not source:
            run_checked([pt, '-f', str(HERE / 'power.tcl')], output, output / 'pt_power.log',
                        POWER_COMPLETE, dict(env, VT_NETLIST=str(netlist), **activity_env))
        case = collect_case(source or output, output, netlist, timing, meta)
    (output / 'svt_result.json').write_text(json.dumps(case, indent=2) + '\n')
    records = [case]
    if args.baseline:
        base = json.loads(args.baseline.read_text())
        require(base['voltage'] == 1 and not base['clock_gated'] and base['label'] != case['label'],
                'Use a separate non-gated 1.0 V baseline report')
        require(base['std_sha256'] == original['library_sha256'] and base['sram_sha256'] == manifest['sram_db_sha256'],
                'Baseline is not bound to the nominal libraries')
        require(all(base[key] == case[key] for key in ('window_ns', 'input_sha256', 'sdc_sha256', 'logical_macs')),
                'Baseline workload or constraints do not match')
        require(not base.get('sram_activity_sha256') or base['sram_activity_sha256'] == case['sram_activity_sha256'],
                'Baseline SRAM activity does not match')
        records.insert(0, base)
    write_figures(records, output)
    body = report_text(records)
    (output / 'summary.md').write_text(body)
    print('\n' + body)
    print(f'SVT_REPORTS {output}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        print(f'ERROR {exc}', file=sys.stderr)
        sys.exit(1)
