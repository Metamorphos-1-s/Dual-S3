"""Summarize measured leaf data and render editable vector figures."""

import argparse
import csv
from html import escape
import json
import math
from pathlib import Path
import re


ROLES = ['Register', 'MAC', 'Dequant', 'Accumulator', 'Shared / unresolved']
COLORS = ['#729DBD', '#237F6D', '#DFAB45', '#B96257', '#AEB5BD']
SCOPES = ['SA-only', 'Backend']
SRAM = 'TEM5N28HPCPLVTA64X64M4SWSO'
ADAPTER = re.compile(r'^(?:quant_(?:valid|act_code|act_mode|weight_code|act_scale_fp16|weight_scale_exp|group_last|final_kgroup|lsb)_q|pending_act_scale_fp16|pending_weight_scale_exp|pending_final_kgroup|pending_lsb|metadata_pending|metadata_error_o)(?:$|[_\[])')
DEQUANT_REG = re.compile(r'^(?:product_q|shift_q|aligned_q|act_scale_reg|weight_scale_reg)(?:$|[_\[])')
ACCUM_REG = re.compile(r'^(?:cacc_reg|result_value)(?:$|[_\[])')


def classify(path, sequential):
    parts = path.replace('\\', '').split('/')
    parent, leaf = parts[0], parts[-1]
    if parent == 'u_array':
        if any(re.search(r'(?:^|__)u_accum$', name) for name in parts):
            return SCOPES, 'Accumulator'
        if any(re.search(r'(?:^|__)u_(?:product_select|triple_gen|shift_gen)$', name) for name in parts):
            return SCOPES, 'MAC'
        return SCOPES, 'Register' if sequential else 'Shared / unresolved'
    if parent == 'u_dequant':
        if any(re.search(r'(?:^|__)u_(?:align|convert)$', name) for name in parts) or DEQUANT_REG.match(leaf):
            return ['Backend'], 'Dequant'
        if ACCUM_REG.match(leaf):
            return ['Backend'], 'Accumulator'
        return ['Backend'], 'Register' if sequential else 'Shared / unresolved'
    if len(parts) == 1 and ADAPTER.match(leaf):
        return ['Backend'], 'Shared / unresolved'
    return [], 'Outside scopes'


def numeric(value, name):
    if value == '':
        return None
    result = float(value)
    if not math.isfinite(result):
        raise ValueError(f'Invalid {name}: {value}')
    return result


def summarize(leaves, output, duration, macs, expected_area, power, dynamic_scale, leakage_scale,
              expected_leaves):
    buckets = {scope: {role: dict(cells=0, area=0., known_mw=0., missing_power=0)
                       for role in ROLES} for scope in SCOPES}
    frontend = dict(cells=0, area=0., known_mw=0., missing_power=0)
    seen = set()
    all_area = all_power = sram_area = 0.
    missing_whole = sram_count = 0
    negative_internal = negative_total = 0
    min_internal_mw = 0.
    with leaves.open() as inp, (output / 'leaf_ownership.tsv').open('w') as out:
        rows = csv.DictReader(inp, delimiter='\t')
        out.write('cell\tref\tscopes\tcategory\tarea\ttotal_mw\tinternal_mw\tswitching_mw\tleakage_mw\n')
        for row in rows:
            path = row['cell']
            if path in seen:
                raise ValueError(f'Duplicate leaf: {path}')
            seen.add(path)
            area = numeric(row['area'], 'leaf area')
            if area is None or area < 0:
                raise ValueError(f'Invalid leaf area: {path}')
            internal, switching, leakage, total = [numeric(row[key], key) for key in
                                                    ('internal', 'switching', 'leakage', 'total')]
            if internal is not None and internal < 0:
                negative_internal += 1
                min_internal_mw = min(min_internal_mw, internal * dynamic_scale)
            if None not in (internal, switching, leakage):
                mw = (internal + switching) * dynamic_scale + leakage * leakage_scale
            elif total is not None and dynamic_scale == leakage_scale:
                mw = total * dynamic_scale
            else:
                mw = None
            all_area += area
            if mw is None:
                missing_whole += 1
            else:
                all_power += mw
                negative_total += mw < 0
            if row['ref'].upper() == SRAM:
                sram_count += 1
                sram_area += area
                scopes, role = [], 'SRAM'
            else:
                scopes, role = classify(path, row['sequential'].lower() in ('true', '1'))
            affected = [buckets[scope][role] for scope in scopes]
            if role != 'SRAM' and path.replace('\\', '').startswith('u_frontend/'):
                affected.append(frontend)
            for item in affected:
                item['cells'] += 1
                item['area'] += area
                if mw is None:
                    item['missing_power'] += 1
                else:
                    item['known_mw'] += mw
            components = [None if value is None else value * scale for value, scale in
                          [(mw, 1), (internal, dynamic_scale), (switching, dynamic_scale), (leakage, leakage_scale)]]
            values = '\t'.join('' if value is None else f'{value:.10g}' for value in components)
            out.write(f'{path}\t{row["ref"]}\t{",".join(scopes)}\t{role}\t{area:.10g}\t{values}\n')
    if len(seen) != expected_leaves:
        raise ValueError(f'Leaf export is incomplete: report has {len(seen)}, PrimeTime exported {expected_leaves}')
    if sram_count != 10 or not math.isclose(all_area, expected_area, abs_tol=0.05, rel_tol=1e-6):
        raise ValueError(f'Leaf area/macros fail reconciliation: mapped {all_area:.6f}, DC {expected_area:.6f}, SRAM count {sram_count}')
    if not sum(item['cells'] for item in buckets['SA-only'].values()):
        raise ValueError('Missing u_array leaf scope')
    if sum(item['cells'] for item in buckets['Backend'].values()) <= sum(item['cells'] for item in buckets['SA-only'].values()):
        raise ValueError('Missing u_dequant or backend leaves')
    if not frontend['cells']:
        raise ValueError('Missing non-SRAM u_frontend leaf scope')
    for item in [frontend, *(item for categories in buckets.values() for item in categories.values())]:
        item['area_per_pe'] = item['area'] / 256
        item['known_pj_per_mac'] = item['known_mw'] * duration / macs
    return {'scopes': buckets, 'frontend_non_sram': frontend, 'sram_macros_excluded': sram_count,
            'whole_leaf_area': all_area, 'sram_area': sram_area,
            'whole_known_leaf_mw': all_power, 'whole_missing_power_cells': missing_whole,
            'negative_internal_leaf_cells': negative_internal, 'negative_total_leaf_cells': negative_total,
            'min_internal_leaf_mw': min_internal_mw,
            'pt_minus_known_leaf_mw': power - all_power}


def svg_figure(records, field, unit, title):
    width, height = 1140, 510
    main, grid = '#172B39', '#DBE2E7'
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} {height}" width="{width}" height="{height}">',
           '<rect width="100%" height="100%" fill="white"/>']
    def label(x, y, value, size=15, align='start', bold=False):
        weight = 'bold' if bold else 'normal'
        out.append(f'<text x="{x:g}" y="{y:g}" text-anchor="{align}" font-family="Arial, sans-serif" font-size="{size}" font-weight="{weight}" fill="{main}">{escape(str(value))}</text>')
    def rect(x, y, w, h, col):
        out.append(f'<rect x="{x:g}" y="{y:g}" width="{w:g}" height="{h:g}" fill="{col}"/>')
    label(35, 35, title, 24, bold=True)
    label(35, 58, unit + '   |   DUAL-S3 16 x 16   |   SVT, TT, 25 C, 1 GHz', 14)
    for i, scope in enumerate(SCOPES):
        left = 90 + 555 * i
        bottom, top_y, plot_width = 366, 127, 450
        label(left - 36, 96, f'({"ab"[i]}) {scope}', 20, bold=True)
        parts = [[case['scopes'][scope][role][field] for role in ROLES] for case in records]
        totals = [sum(values) for values in parts]
        highest = max(sum(max(v, 0) for v in values) for values in parts)
        lowest = min(sum(min(v, 0) for v in values) for values in parts)
        largest = max(highest, -lowest)
        step_guess = largest / 4 if largest else 1
        decade = 10 ** math.floor(math.log10(step_guess))
        step = next((v*decade for v in (1, 2, 2.5, 5, 10) if v*decade >= step_guess), 10*decade)
        top = max(4, math.ceil(highest / step * 1.10)) * step
        min_tick = -math.ceil(-lowest / step) if lowest < -(step * 1e-6) else 0
        low = min_tick * step
        factor = (bottom - top_y) / (top - low)
        zero_y = bottom + low * factor
        for tick in range(min_tick, round(top/step) + 1):
            value = tick * step
            y = zero_y - value * factor
            rect(left, y, plot_width, 1, grid if tick else main)
            label(left-9, y+4, f'{value:g}', 13, 'end')
        for j, case in enumerate(records):
            x = left + (j + .5) * plot_width / len(records)
            bw = min(95, plot_width / len(records) * .55)
            high_y = low_y = zero_y
            for value, color in zip(parts[j], COLORS):
                h = value * factor
                if h > 0:
                    high_y -= h
                    rect(x-bw/2, high_y, bw, h, color)
                elif h < 0 and min_tick < 0:
                    rect(x-bw/2, low_y, bw, -h, color)
                    low_y -= h
            count = sum(item['missing_power'] for item in case['scopes'][scope].values())
            suffix = '*' if field == 'known_pj_per_mac' and count else ''
            label(x, high_y-9, f'{totals[j]:.4g}{suffix}', 15, 'middle', True)
            label(x, bottom+23, case['label'] + (' †' if not case['timing_pass'] else ''), 15, 'middle')
    x = 88
    for name, col, space in zip(ROLES, COLORS, (132, 100, 125, 154, 260)):
        rect(x, 420, 13, 13, col)
        label(x+20, 432, name, 14)
        x += space
    label(35, 467, 'Backend = array, Dequant/CAcc/output and identified top adapters. SRAM and front-end are outside both scopes.', 13)
    caveats = []
    if field == 'known_pj_per_mac':
        caveats.append('* Known contribution only when leaf power is missing.')
    if any(not case['timing_pass'] for case in records):
        caveats.append('† Fails setup at 1 GHz.')
    if caveats:
        label(35, 487, ' '.join(caveats), 13)
    out.append('</svg>')
    return '\n'.join(out) + '\n'


def write_figures(records, output):
    output.mkdir(parents=True, exist_ok=True)
    (output / 'area_breakdown.svg').write_text(svg_figure(records, 'area_per_pe',
        'Library area units / physical PE', 'Area breakdown'))
    (output / 'energy_breakdown.svg').write_text(svg_figure(records, 'known_pj_per_mac',
        'pJ / logical MAC', 'Energy breakdown'))
    with (output / 'breakdown.csv').open('w', newline='') as f:
        writer = csv.writer(f)
        writer.writerow(['case', 'scope', 'category', 'cells', 'area_library_units', 'area_per_pe',
                         'known_power_mw', 'known_pj_per_mac', 'missing_power_cells'])
        for case in records:
            for scope in SCOPES:
                for role in ROLES:
                    m = case['scopes'][scope][role]
                    writer.writerow([case['label'], scope, role, m['cells'], m['area'], m['area_per_pe'],
                                     m['known_mw'], m['known_pj_per_mac'], m['missing_power']])

    # Older result JSONs can still drive the existing scope plots.
    if all('frontend_non_sram' in case for case in records):
        with (output / 'frontend_non_sram.csv').open('w', newline='') as f:
            writer = csv.writer(f)
            writer.writerow(['case', 'category', 'cells', 'area_library_units', 'area_per_pe',
                             'known_power_mw', 'known_pj_per_mac', 'missing_power_cells', 'sram_macros_excluded'])
            for case in records:
                m = case['frontend_non_sram']
                writer.writerow([case['label'], 'Encoder + frontend logic', m['cells'], m['area'],
                                 m['area_per_pe'], m['known_mw'], m['known_pj_per_mac'],
                                 m['missing_power'], case['sram_macros_excluded']])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('results', nargs='+', type=Path)
    args = parser.parse_args()
    records = [json.loads(path.read_text()) for path in args.results]
    first = records[0]
    if any((r['window_ns'], r['input_sha256'], r['sdc_sha256']) !=
           (first['window_ns'], first['input_sha256'], first['sdc_sha256']) for r in records):
        parser.error('Use matching workload windows, input vectors, and constraints')
    if len(records) > 4 or len({r['label'] for r in records}) != len(records):
        parser.error('Supply up to four distinct DUAL-S3 cases')
    write_figures(records, args.out)
