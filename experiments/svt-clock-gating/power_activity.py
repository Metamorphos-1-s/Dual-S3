#!/usr/bin/env python3
"""Shared VCD capture, SRAM activity, and power parsing for the DUAL-S3 flow."""

import hashlib
from pathlib import Path
import re
import subprocess
import sys


TOP = 'dual_s3_fp16_scale_e2e_top'
HERE = Path(__file__).resolve().parent
NUMBER = r'[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[Ee][+-]?\d+)?'
MW = {'W': 1000, 'mW': 1, 'uW': .001, 'nW': .000001, 'pW': .000000001}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            sha.update(block)
    return sha.hexdigest()


def run_checked(args, directory, log, marker, env=None):
    print(f'RUN {args[0]}  LOG {log}', flush=True)
    with log.open('w') as out:
        status = subprocess.run(args, cwd=directory, env=env, stdout=out,
                                stderr=subprocess.STDOUT).returncode
    output = log.read_text(errors='replace')
    errors = re.findall(r'^[ \t]*(?:Error|Fatal):[^\r\n]*', output, re.M | re.I)
    marker_seen = marker in output
    if status or not marker_seen or errors:
        print('\n'.join(errors[:5] or output.splitlines()[-25:]), file=sys.stderr)
        raise ValueError(f'Tool run failed (exit={status}, completion marker={marker_seen}), see {log}')
    return output


def sram_activity(samples, output, start, stop):
    banks = [[], []]
    previous = start + 1 - 500
    for line in samples.read_text().splitlines():
        tick, word0, word1 = line.split()
        tick = int(tick)
        if not start <= tick < stop:
            continue
        require(tick == previous + 500, 'Missing half-cycle SRAM sample')
        previous = tick
        for words, word in zip(banks, (word0, word1)):
            require(len(word) == 648, 'Unexpected SRAM sample width')
            words.append(word[::-1].lower())
    require((stop - start) % 500 == 0 and len(banks[0]) == (stop - start) // 500,
            'Incomplete SRAM sample window')

    unknown = 0
    with output.open('w') as out:
        for bank, samples_rows in enumerate(banks):
            bit_activity = []
            for index, series in enumerate(zip(*samples_rows)):
                zeros = series.count('0')
                ones = series.count('1')
                missing = len(series) - zeros - ones
                require(zeros + ones > 0 and (missing == 0 or index >= 328),
                        'SRAM input has X/Z or output never became known')
                unknown = max(unknown, missing)
                toggles = sum(a + b in ('01', '10') for a, b in zip(series, series[1:]))
                bit_activity.append((toggles, ones / (zeros + ones)))
            for word in range(5):
                pins = [('WEB', 0), ('CEB', 1)]
                pins += [(f'A[{bit}]', 2 + bit) for bit in range(5)]
                for bus, offset in [('BWEB', 0), ('D', 8 + 64 * word), ('Q', 328 + 64 * word)]:
                    pins.extend((f'{bus}[{bit}]', offset + (bit if bus != 'BWEB' else 0))
                                for bit in range(64))
                for pin, index in pins:
                    toggles, probability = bit_activity[index]
                    out.write(f'{bank}\t{word}\t{pin}\t{toggles}\t{probability:.10f}\n')
    return unknown * 0.5


def parse_power(report):
    scales = {}
    for key in ('Dynamic', 'Leakage'):
        match = re.search(rf'{key} Power Units\s*=\s*({NUMBER})\s*(mW|uW|nW|pW|W)\b', report)
        require(match, f'Cannot read {key} power unit')
        scales[key] = float(match[1]) * MW[match[2]]
    values = {}
    for label, key, scale in [
        ('Net Switching Power', 'switching_mw', 'Dynamic'),
        ('Cell Internal Power', 'internal_mw', 'Dynamic'),
        ('Cell Leakage Power', 'leakage_mw', 'Leakage'),
    ]:
        match = re.search(rf'^\s*{label}\s*=\s*({NUMBER})', report, re.M)
        require(match, f'Missing {label} in power report')
        values[key] = float(match[1]) * scales[scale]
    values['dynamic_mw'] = values['switching_mw'] + values['internal_mw']
    values['total_mw'] = values['dynamic_mw'] + values['leakage_mw']
    require(values['total_mw'] > 0 and values['dynamic_mw'] > 0, 'Unexpected zero power')
    for group, key in [('memory', 'memory_group_mw'), ('clock_network', 'clock_group_mw')]:
        match = re.search(rf'^\s*{group}\s+({NUMBER})\s+({NUMBER})\s+({NUMBER})', report, re.M)
        if match:
            values[key] = ((float(match[1]) + float(match[2])) * scales['Dynamic']
                           + float(match[3]) * scales['Leakage'])
    return values

