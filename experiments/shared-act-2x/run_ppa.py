#!/usr/bin/env python3
"""DUAL-S3 2x shared-activation RTL, four-state E2E and pre-layout matched PPA.

Python 3.8+ stdlib. --prepare-only extracts sources, vectors and Tcl.
--sim-only requires irun. Full execution needs irun, dc_shell, pt_shell and
the same 28HPC+ library and SRAM DB as the frozen single-tile narrow run.
"""
import argparse
import datetime
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time
import zipfile

TOP = 'dual_s3_shared_act_2x_top'
TB = 'tb_dual_s3_shared_act_2x'
RUN_PREFIX = 'dual_s3_shared_act_2x_'
CORE_SHA = 'c6688fded9c4af856994f2386c90a10b1b31cbef1b650cc8159673d7fb09dbd6'
SRAM_SHA = 'dd0d5b65c0bb2fa087daa84d1d029370a19ad8797f56610bfa079c1b26af7236'
TRACE_CYCLES = (2415, 3069)
LOGICAL_MACS = 1179648
ARCHITECTURE = "DUAL-S3-SHARED-2X"
PE_COUNT = 512
INPUT_BITS = 645
SRAM_COUNT = 12

# Single-tile narrow result returned from the completed matched 28HPC+ run.
SINGLE_POWER_MW = 213.9
SINGLE_AREA = 156376.235941
SINGLE_ENERGY = 0.8758010864257812
SINGLE_LOGICAL_MACS = 589824


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def save(path, value):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(value, indent=2, allow_nan=False) + '\n')
    temp.replace(path)


def load(path):
    return json.loads(path.read_text())


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def ensure_bytes(path, content):
    require(not path.exists() or path.read_bytes() == content,
            'Staged file changed: ' + str(path))
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)


def tool_runner(wall_seconds):
    def run(command, cwd, log, label, env=None):
        print(label + ' log: ' + str(log), flush=True)
        start = time.monotonic()
        with Path(log).open('w') as stream:
            process = subprocess.Popen(command, cwd=str(cwd), env=env, stdout=stream,
                                       stderr=subprocess.STDOUT, start_new_session=True)
            try:
                while True:
                    remaining = wall_seconds - (time.monotonic() - start)
                    require(remaining > 0, '%s exceeded %ds. See %s' % (label, wall_seconds, log))
                    try:
                        return process.wait(timeout=min(10, remaining))
                    except subprocess.TimeoutExpired:
                        print('%s running: %ds; log bytes=%d' %
                              (label, time.monotonic()-start, Path(log).stat().st_size),
                              flush=True)
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait()
    return run


def start_phase(path):
    if path.exists():
        stamp = datetime.datetime.now().strftime('%Y%m%d_%H%M%S_%f')
        path.rename(path.with_name(path.name + '_failed_' + stamp))
    path.mkdir()


def attest(report, name, files, net_hash):
    save(report / (name + '_complete.json'), {
        'net_sha256': net_hash, 'files': {str(p): sha(p) for p in files},
    })


def check_attest(report, name, dc, net_hash):
    marker = report / (name + '_complete.json')
    if not marker.exists():
        return False
    evidence = load(marker)
    require(evidence['net_sha256'] == net_hash and evidence['files'],
            'Saved ' + name + ' does not match mapped netlist')
    dc.verify_evidence(evidence['files'])
    print('Reusing verified ' + str(report), flush=True)
    return True


def prepare_sta(directory, flow, libraries, cores, dc, run):
    source = directory / 'src'
    report = directory / 'synthesis'
    netlist = report / (TOP + '_mapped.v')
    env = dict(os.environ, SIXWAY_STAGE=str(source), SIXWAY_REPORT=str(report),
               SIXWAY_FLOW=str(flow), SIXWAY_VARIANT=ARCHITECTURE,
               EXPECTED_PRIMARY_BITS=str(INPUT_BITS), TOP=TOP, TARGET_LIB=str(libraries[0]),
               SRAM_DB64=str(libraries[1]), DC_MAX_CORES=str(cores))
    if not (report / 'dc_complete.json').exists():
        start_phase(report)
        rc = run(['dc_shell', '-f', str(flow / 'dc.tcl')], report,
                 report / 'dc_stdout.log', 'DC ' + ARCHITECTURE, env)
        require(rc == 0, 'DC failed. See ' + str(report / 'dc_stdout.log'))
        _, net_hash, _ = dc.check_dc(report, TOP)
        sdc = report / (TOP + '_mapped.sdc')
        attest(report, 'dc', sorted(p for p in report.glob('dc_*') if p.is_file()) +
               [netlist, sdc], net_hash)
    total, net_hash, warnings = dc.check_dc(report, TOP)
    check_attest(report, 'dc', dc, net_hash)
    if not check_attest(report, 'sta', dc, net_hash):
        # A failed STA attempt can leave partial output. Remove only its derived artifacts.
        for path in list(report.glob('pt_*')) + [report / n for n in
                     ('leaf_area.tsv', 'scope_area.json', 'scope_paths.tsv')]:
            if path.is_file():
                path.unlink()
        rc = run(['pt_shell', '-f', str(flow / 'pt.tcl')], report,
                 report / 'pt_stdout.log', 'PT STA ' + ARCHITECTURE, env)
        errors, _ = dc.diagnostic([report / 'pt_stdout.log'] + sorted(report.glob('pt_*.rpt')))
        require(rc == 0 and not errors, 'PT STA failed: ' + repr(errors[:3]) +
                '. See ' + str(report / 'pt_stdout.log'))
    metrics = load(report / 'pt_metrics.json')
    require(metrics['top'] == TOP and metrics['nominal_clock_ns'] == 1.0 and
            metrics['sram64_count'] == SRAM_COUNT and sha(netlist) == net_hash,
            'STA timing, SRAM, or netlist binding mismatch')
    setup = dc.finite(metrics['setup_slack_ns'])
    scopes = dc.check_area(report, total, INPUT_BITS)
    hold_report = (report / 'pt_hold_pre_cts.rpt').read_text(errors='replace')
    hold_match = re.search(r'\bslack\s+\([^)]+\)\s+([+-]?[0-9.]+(?:[Ee][+-]?\d+)?)',
                           hold_report, re.I)

    endpoints = dict(line.split('\t',1) for line in
                     (report/'pt_worst_path.tsv').read_text().splitlines())
    if not (report / 'sta_complete.json').exists():
        attest(report, 'sta', list(report.glob('pt_*')) +
               [report / n for n in ('leaf_area.tsv', 'scope_area.json', 'scope_paths.tsv')],
               net_hash)
    return {
        'architecture': ARCHITECTURE, 'top': TOP, 'tb': TB, 'netlist': str(netlist),
        'mapped_sha256': net_hash, 'sram64_macros': SRAM_COUNT, 'whole_top_cell_area': total,
        'scopes': scopes, 'setup_slack_ns': setup, 'setup_pass_1ns': setup >= 0,
        'setup_margin_100ps_pass': setup >= 0.10,
        'pre_cts_hold_slack_ns': dc.finite(hold_match[1]) if hold_match else None,
        'setup_worst_path': endpoints, 'dc_warning_count': len(warnings),
    }


def run_power(directory, flow, libraries, record, dc, power, run):
    report = directory / 'power'
    net_hash = record['mapped_sha256']
    if check_attest(report, 'power', dc, net_hash):
        return load(report / 'summary.json')
    start_phase(report)
    src = directory / 'src'
    wrapper = 'rtl/memory/fp16_group_hssram.sv'
    power.wrapper_contract(src, {'source_sha256': {wrapper: sha(src / wrapper)}})
    words = power.observers(ARCHITECTURE)
    env = dict(os.environ)
    raw, measured, _ = power.capture(report, None, src, record, words, dc, env, run)
    sim_text = (report / 'irun_stdout.log').read_text(errors='replace')
    cycles = tuple(map(int, re.findall(r'^SIXWAY_EPOCH_PASS .* cycles=(\d+)\s*$', sim_text, re.M)))
    require(cycles == TRACE_CYCLES and measured['logical_macs'] == LOGICAL_MACS and
            measured['duration_ns'] == TRACE_CYCLES[0], 'Unexpected finite workload')
    activity = power.prepare_activity(report, None, raw, words, measured)
    save(report / 'sram_control_binding.json', activity['sram_control_binding'])
    lines = ['bank\tword\trtl_bus']
    lines += ['%d\t%d\t%s' % (b['bank'], b['word'], b['rtl'])
              for b in activity['sram_q_binding']['buses']]
    (report / 'sram_mapping_plan.tsv').write_text('\n'.join(lines) + '\n')
    inputs = report / 'inputs.tcl'
    values = {'TOP': TOP, 'NETLIST': record['netlist'],
              'SDC': flow / 'matched_pre_layout.sdc', 'REPORT_DIR': report}
    inputs.write_text('\n'.join('set ' + k + ' ' + power.tcl_word(v)
                                for k, v in values.items()) +
                      '\nset link_path [list * ' +
                      ' '.join(power.tcl_word(path) for path in libraries) + ']\n')
    env.update(SIXWAY_POWER_INPUT=str(inputs), MAP_SRAM_OUTPUTS='1', SRAM_Q_OVERLAY='1',
               AUDIT_DEFAULT_NETS='1', EXPECTED_PRIMARY_BITS=str(INPUT_BITS), SIXWAY_VARIANT=ARCHITECTURE,
               VCD_FILE=activity['files']['rtl'], Q_OVERLAY_FILE=activity['files']['q'],
               CONTROL_OVERLAY_FILE=activity['files']['controls'], VCD_STRIP=power.ACTIVITY_ROOT,
               VCD_START_NS=str(measured['start_ns']), VCD_STOP_NS=str(measured['stop_ns']))
    rc = run(['pt_shell', '-f', str(flow / 'power.tcl')], report,
                        report / 'pt_power.log', 'PT power ' + directory.name, env)
    power.verify_file_table(activity['artifacts_sha256'])
    require(sha(record['netlist']) == net_hash, 'Netlist changed during power analysis')
    summary = power.summarize(report, record, rc, activity, dc)
    save(report / 'summary.json', summary)
    require(not summary['failures'] and summary['activity_power_analyzed'],
            'PT power rejected: ' + repr(summary['failures'][:5]) +
            '. See ' + str(report / 'pt_power.log'))
    attest(report, 'power', [report / 'window.json', report / 'irun_stdout.log', report / 'summary.json', report / 'pt_power.rpt',
                            report / 'leaf_cells.tsv', report / 'pt_power.log'], net_hash)
    return summary


def compact(timing, power_result):
    scopes = {name: {**scope} for name, scope in timing['scopes'].items()}
    whole = {'cell_area': timing['whole_top_cell_area']}
    whole['area_per_physical_pe'] = whole['cell_area'] / PE_COUNT
    data = {
        'gacc_local_width': 15,
        'setup_slack_ns': timing['setup_slack_ns'],
        'setup_pass_1ns': timing['setup_pass_1ns'],
        'setup_margin_100ps_pass': timing['setup_margin_100ps_pass'],
        'pre_cts_hold_slack_ns': timing['pre_cts_hold_slack_ns'],
        'setup_worst_path': timing['setup_worst_path'],
        'sram64_macros': timing['sram64_macros'],
        'scopes': dict(scopes, whole_top=whole),
    }
    if not power_result:
        return data
    duration = power_result['window']['duration_ns']
    whole_power = power_result['power_mw']['reported_total_mw']
    energy = whole_power * duration / LOGICAL_MACS
    whole.update(power_mw=whole_power, energy_pj_per_logical_mac=energy,
                 dynamic_mw=(power_result['power_mw']['internal_mw'] +
                             power_result['power_mw']['switching_mw']),
                 leakage_mw=power_result['power_mw']['leakage_mw'],
                 tops_per_w=2 / energy if energy > 0 else None)
    for name, scope in power_result['scopes'].items():
        scopes[name].update(power_mw=scope['total_mw'],
                           energy_pj_per_logical_mac=scope['energy_pj_per_logical_mac'],
                           known_energy_pj_per_logical_mac=scope['known_modeled_energy_pj_per_logical_mac'],
                           missing_power_cells=scope['missing_power_cells'])
    data.update(
        epoch_cycles=list(TRACE_CYCLES),
        primary_input_file_count=power_result['coverage']['Primary Input']['file_count'],
        sram_q_file_count=power_result['sram_pin_sources']['Q']['file'],
        functional_default_nets=power_result['default_net_audit']['review_required_net_count'],
    )
    return data


def stage(directory):
    source = Path(__file__).resolve().parent
    manifest = load(source / 'source_manifest.json')
    hashes = {}
    with zipfile.ZipFile(source / 'vectors.zip') as vectors:
        vector_names = set(vectors.namelist())
        require(vector_names == {name for name in manifest if '/vectors/' in name},
                'Vector archive and manifest differ')
        for name, expected in manifest.items():
            relative = Path(name)
            require(not relative.is_absolute() and '..' not in relative.parts,
                    'Unsafe source path: ' + name)
            content = vectors.read(name) if name in vector_names else (source / relative).read_bytes()
            digest = hashlib.sha256(content).hexdigest()
            require(digest == expected, 'Frozen source SHA-256 differs: ' + name)
            target = directory / relative
            ensure_bytes(target, content)
            hashes[str(target)] = digest
    return hashes


def run_simulation(args, directory):
    require(shutil.which('irun'), 'irun is absent from PATH')
    power = load_module('dual_shared_power', directory / 'power_support.py')
    dc = load_module('dual_shared_dc', directory / 'dc_support.py')
    report = directory / 'simulation'
    start_phase(report)
    src = directory / 'src'
    (report/'vectors').symlink_to(src/'vectors', target_is_directory=True)
    native = report/'irun.log'
    stdout = report/'irun_stdout.log'
    run = tool_runner(args.wall_seconds)
    command = ['irun','-64bit','-sv','-timescale','1ns/1ps','-access','+rwc',
               '-top',TB,'-incdir',str(src/'vectors'),'-nclibdirname',
               str(report/'irun_work'),'-logfile',str(native)]
    rc = run(command + [str(src/name) for name in power.RTL] + [str(src/'tb'/(TB+'.sv'))],
             report, stdout, 'irun ' + ARCHITECTURE)
    errors, _ = dc.diagnostic([stdout,native])
    accepted, epochs = power.inspect_sim(stdout.read_text(errors='replace'),ARCHITECTURE,rc,errors)
    require(accepted and tuple(e[6] for e in epochs)==TRACE_CYCLES,
            'Four-state simulation failed. ' + str(stdout))
    print('DUAL_S3_SHARED_2X_SIM_PASS cycles=2415/3069 fp16_checks=23552')
    return 0


def execute(args, directory, hashes, libraries):
    flow = directory / 'flow'
    dc = load_module('dual_shared_dc', directory / 'dc_support.py')
    power = load_module('dual_shared_power', directory / 'power_support.py')
    run = tool_runner(args.wall_seconds)
    throughput = 2 * LOGICAL_MACS / TRACE_CYCLES[0]
    summary = {
        'status': 'DUAL_S3_SHARED_2X_INCOMPLETE', 'architecture': ARCHITECTURE,
        'compile_clock_ns': 0.9, 'analysis_clock_ns': 1.0,
        'clock_uncertainty_ns': 0.05, 'io_delay_ns': 0.1,
        'area_unit': 'library area units', 'physical_implementation_run': False,
        'physical_pe_count': PE_COUNT, 'peak_gops_at_1ghz': 2 * PE_COUNT,
        'sram64_activation_macros': 8, 'sram64_weight_macros_per_tile': 2,
        'expected_power_window_logical_macs': LOGICAL_MACS,
        'expected_power_window_ns': TRACE_CYCLES[0],
        'scope_definitions': {'whole_top': 'shared FP16 frontend and replay SRAM + two narrow tiles',
                              'sa_only': 'u_tile0/u_array + u_tile1/u_array',
                              'backend': 'both arrays + both u_dequant hierarchies'},
    }
    try:
        dc.verify_evidence(hashes)
        timing = prepare_sta(directory, flow, libraries, args.cores, dc, run)
        summary['ppa'] = compact(timing, None)
        save(directory / 'timing_summary.json', timing)
        print('2x shared STA area=' + str(timing['whole_top_cell_area']) +
              ' setup_ns=' + str(timing['setup_slack_ns']), flush=True)
        measured = run_power(directory, flow, libraries, timing, dc, power, run)
        dc.verify_evidence(hashes)
        summary['ppa'] = compact(timing, measured)
        summary['status'] = 'DUAL_S3_SHARED_2X_COMPLETE_PRE_LAYOUT'
        summary['effective_gops_at_1ghz'] = throughput
        summary['four_state_fp16_checks'] = 23552
        whole = summary['ppa']['scopes']['whole_top']
        summary['reference_single_narrow'] = {
            'logical_macs': SINGLE_LOGICAL_MACS, 'window_ns': TRACE_CYCLES[0],
            'cell_area': SINGLE_AREA, 'power_mw': SINGLE_POWER_MW,
            'energy_pj_per_logical_mac': SINGLE_ENERGY, 'tops_per_w': 2/SINGLE_ENERGY,
            'note': 'Historical matched single-tile report. In the 2x stream tile 1 inputs are a column permutation.',
        }
        summary['vs_single_narrow'] = {
            'throughput_ratio': LOGICAL_MACS/SINGLE_LOGICAL_MACS,
            'whole_area_ratio': whole['cell_area']/SINGLE_AREA,
            'whole_power_ratio': whole['power_mw']/SINGLE_POWER_MW,
            'whole_energy_per_mac_change_pct':
                (whole['energy_pj_per_logical_mac']/SINGLE_ENERGY-1)*100,
            'whole_tops_per_w_change_pct': (whole['tops_per_w']/(2/SINGLE_ENERGY)-1)*100,
            'whole_gops_per_cell_area_change_pct':
                ((LOGICAL_MACS/SINGLE_LOGICAL_MACS)/(whole['cell_area']/SINGLE_AREA)-1)*100,
        }
    except (OSError, ValueError, KeyError, TypeError) as error:
        summary['error'] = str(error)
    save(directory / 'summary.json', summary)
    print('DUAL_S3_SHARED_2X_BEGIN')
    print(json.dumps(summary, indent=2, allow_nan=False))
    print('DUAL_S3_SHARED_2X_END', flush=True)
    return 0 if 'error' not in summary else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path.cwd())
    parser.add_argument('--cores', type=int, choices=range(1,17), default=4,
                        metavar='1..16', help='DC cores (default 4)')
    parser.add_argument('--prepare-only', action='store_true', help='stage source/Tcl locally without tools or libraries')
    parser.add_argument('--sim-only', action='store_true', help='run Cadence RTL checks without DC or PT')
    parser.add_argument('--resume', type=Path, help='reuse successful checks from this report directory')
    parser.add_argument('--wall-seconds', type=int, default=21600, help='timeout per EDA invocation')
    parser.add_argument('--target-lib', default=os.environ.get('TARGET_LIB'), type=Path)
    parser.add_argument('--sram-lib', default=os.environ.get('SRAM_DB64'), type=Path)
    args = parser.parse_args()
    directory = None
    try:
        root = args.root.resolve(strict=True)
        require(root.is_dir() and args.wall_seconds >= 30, 'Invalid --root or --wall-seconds')
        reports = (root / 'reports').resolve()
        if args.resume:
            directory = (root / args.resume).resolve(strict=True)
            require(directory.parent == reports and directory.name.startswith(RUN_PREFIX),
                    '--resume must refer to this runner’s report under --root/reports')
        else:
            stamp = datetime.datetime.now().strftime('%Y%m%d_%H%M%S_%f')
            directory = reports / (RUN_PREFIX + stamp)
            directory.mkdir(parents=True)
        print('REPORTS: ' + str(directory), flush=True)
        with (directory / 'run.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            hashes = stage(directory)
            stage_binding = directory / 'staged_sha256.json'
            if stage_binding.exists():
                require(load(stage_binding) == hashes, 'Staged manifest differs on resume')
            else:
                save(stage_binding, hashes)
            if args.prepare_only:
                print('DUAL_S3_SHARED_2X_PREPARED_ONLY')
                return 0
            if args.sim_only:
                return run_simulation(args, directory)
            for executable in ('dc_shell', 'pt_shell', 'irun'):
                require(shutil.which(executable), executable + ' is absent from PATH')
            require(args.target_lib and args.sram_lib, 'Set TARGET_LIB and SRAM_DB64, or pass both library arguments')
            lib_paths = [args.target_lib.resolve(), args.sram_lib.resolve()]
            for path, digest in zip(lib_paths, (CORE_SHA, SRAM_SHA)):
                require(sha(path) == digest, 'Library differs from frozen TT/25 C binding: ' + str(path))
                hashes[str(path)] = digest
            binding = {
                'runner_sha256': sha(__file__), 'payload_sha256': PAYLOAD_SHA256,
                'tool_paths': {exe: str(Path(shutil.which(exe)).resolve())
                               for exe in ('dc_shell', 'pt_shell', 'irun')},
                'target_lib': str(lib_paths[0]), 'sram_lib': str(lib_paths[1]), 'dc_cores': args.cores,
            }
            saved = directory / 'run_binding.json'
            if saved.is_file():
                require(load(saved) == binding, 'Run binding differs. Start a new report with these settings.')
            else:
                save(saved, binding)
            return execute(args, directory, hashes, lib_paths)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print('DUAL_S3_SHARED_2X_BLOCKED: ' + str(error), file=sys.stderr)
        return 2


PAYLOAD_SHA256 = '0d4fd5feacbfaa7419cc21af3e98b240efe51d130a96e3ae39ba515b82d615e4'

if __name__ == "__main__":
    sys.exit(main())
