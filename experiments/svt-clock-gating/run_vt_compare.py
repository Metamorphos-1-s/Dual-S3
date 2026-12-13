#!/usr/bin/env python3
"""Compare ULVT and SVT on the DUAL S³ FP16-scale/CAcc24 top using its DC/PT flow."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


TOP = 'dual_s3_fp16_scale_e2e_top'
SVT_NAME = re.compile(
    r'^tcbn28hpcplusbwp7t30p140(?:svt)?tt1(?:p0)?v25c'
    r'(?:_(?:ccs|nldm))?\.(?:db|lib(?:\.gz)?)$', re.IGNORECASE)


def sha256(path):
    with path.open('rb') as source:
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def readable(path):
    if not path.is_file() or not os.access(path, os.R_OK):
        raise ValueError(f'Cannot read {path}')
    return path.absolute()


def launch(tool, script, directory, env, log_name, success):
    log = directory / log_name
    print(f'RUN {directory.name} {Path(tool).name} {log}', flush=True)
    with log.open('w') as output:
        status = subprocess.run([tool, '-f', str(script)], cwd=directory, env=env,
                                stdout=output, stderr=subprocess.STDOUT).returncode
    log_text = log.read_text(errors='replace')
    if status or success not in log_text:
        print('\n'.join(log_text.splitlines()[-20:]), file=sys.stderr)
        raise ValueError(f'{Path(tool).name} did not complete. See {log}')


def read_area(path):
    report = path.read_text(errors='replace')
    labels = {
        'total_cell_area': 'Total cell area',
        'combinational_area': 'Combinational area',
        'noncombinational_area': 'Noncombinational area',
        'sram_area': 'Macro/Black Box area',
        'cell_count': 'Number of cells',
    }
    result = {}
    for key, label in labels.items():
        match = re.search(rf'^\s*{re.escape(label)}\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*$',
                          report, re.MULTILINE)
        if not match:
            raise ValueError(f'Missing {label} in {path}')
        result[key] = int(match[1]) if key == 'cell_count' else float(match[1])
    result['standard_cell_area'] = result['total_cell_area'] - result['sram_area']
    return result


def run_one(name, library, directory, flow, dc, pt, env):
    directory.mkdir()
    env = dict(env, TARGET_LIB=str(library), SIXWAY_REPORT=str(directory))
    launch(dc, flow / 'dc.tcl', directory, env, 'dc.log', 'SIXWAY E2E DC MAPPED: GENERATED')
    launch(pt, flow / 'pt.tcl', directory, env, 'pt.log', 'SIXWAY E2E NOMINAL STA: GENERATED')
    timing = json.loads((directory / 'pt_metrics.json').read_text())
    actual = tuple(timing[key] for key in ('top', 'compile_clock_ns', 'nominal_clock_ns', 'sram64_count'))
    if actual != (TOP, 0.9, 1.0, 10):
        raise ValueError(f'Unexpected top, clock, or SRAM count in {directory}/pt_metrics.json: {actual}')
    return {'library': str(library), 'library_sha256': sha256(library),
            'vt': name, **read_area(directory / 'dc_area.rpt'), **timing}


def comparison(ulvt, svt):
    rows = [
        ('Total cell area', 'total_cell_area', 6),
        ('Standard-cell area', 'standard_cell_area', 6),
        ('Combinational area', 'combinational_area', 6),
        ('Noncombinational area', 'noncombinational_area', 6),
        ('SRAM area', 'sram_area', 6),
        ('Cell count', 'cell_count', 0),
        ('Worst setup slack @ 1.0 ns (ns)', 'setup_slack_ns', 6),
    ]
    lines = ['| Metric | ULVT | SVT | SVT - ULVT | Change |',
             '|---|---:|---:|---:|---:|']
    for label, key, digits in rows:
        old, new = ulvt[key], svt[key]
        delta = new - old
        percent = '—' if key == 'setup_slack_ns' or not old else f'{100 * delta / old:+.2f}%'
        lines.append(f'| {label} | {old:,.{digits}f} | {new:,.{digits}f} | '
                     f'{delta:+,.{digits}f} | {percent} |')
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path.cwd(), help='DUAL S³ repository root')
    parser.add_argument('--ulvt-db', type=Path, required=True)
    parser.add_argument('--svt-db', type=Path, required=True, help='Matching SVT TT 1.0 V / 25 C DB')
    parser.add_argument('--sram-db', type=Path, required=True)
    parser.add_argument('--dc-shell', default='dc_shell')
    parser.add_argument('--pt-shell', default='pt_shell')
    parser.add_argument('--cores', type=int, choices=range(1, 17), default=4, metavar='1..16')
    args = parser.parse_args()

    svt = readable(args.svt_db)
    ulvt = readable(args.ulvt_db)
    sram = readable(args.sram_db)
    if svt.suffix.lower() != '.db' or not SVT_NAME.fullmatch(svt.name):
        raise ValueError(f'SVT DB filename does not match the 28HPC+ 7-track TT 1.0 V / 25 C family: {svt}')
    if sha256(ulvt) == sha256(svt):
        raise ValueError('ULVT and SVT inputs have identical contents')

    root = args.root.resolve()
    flow = root / 'flow'
    for path in [root / 'rtl.f', root / f'rtl/sixway_dual3/{TOP}.sv',
                 flow / 'matched_pre_layout.sdc', flow / 'dc.tcl', flow / 'pt.tcl']:
        readable(path)
    dc = shutil.which(args.dc_shell)
    pt = shutil.which(args.pt_shell)
    if not dc or not pt:
        raise ValueError('Both dc_shell and pt_shell must be installed')
    dc, pt = str(Path(dc).absolute()), str(Path(pt).absolute())

    reports = root / 'reports'
    reports.mkdir(exist_ok=True)
    run = Path(tempfile.mkdtemp(prefix='dual_s3_fp16_scale_vt_', dir=reports))
    print(f'REPORTS {run}', flush=True)
    for label, library in [('ULVT', ulvt), ('SVT', svt), ('SRAM', sram)]:
        print(f'{label}_DB {library}', flush=True)
    env = dict(os.environ, TOP=TOP, SRAM_DB64=str(sram), SIXWAY_STAGE=str(root),
               SIXWAY_FLOW=str(flow), DC_MAX_CORES=str(args.cores))
    results = {}
    failures = []
    for name, library in [('ulvt', ulvt), ('svt', svt)]:
        try:
            results[name] = run_one(name, library, run / name, flow, dc, pt, env)
        except (ValueError, OSError, KeyError) as error:
            failures.append(f'{name.upper()}: {error}')

    metadata = {'sram_db': str(sram), 'sram_db_sha256': sha256(sram),
                'sdc_sha256': sha256(flow / 'matched_pre_layout.sdc'),
                'dc_shell': dc, 'pt_shell': pt, 'results': results, 'failures': failures}
    (run / 'comparison.json').write_text(json.dumps(metadata, indent=2) + '\n')
    if failures:
        raise ValueError('\n'.join(failures))
    if abs(results['ulvt']['sram_area'] - results['svt']['sram_area']) > 0.00001:
        raise ValueError(f'SRAM areas differ. Check the reports in {run}')
    table = comparison(results['ulvt'], results['svt'])
    (run / 'comparison.md').write_text(table)
    print(table, end='')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError) as error:
        print(f'ERROR {error}', file=sys.stderr)
        sys.exit(1)
