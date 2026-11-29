#!/usr/bin/env python3
"""Independent integer reference and deterministic SystemVerilog test vectors."""
import math
from pathlib import Path
import random
import struct

E1 = (0, 1, 2, 3, 4, 5, 6, 7)   # FP4 code units of 1/4
E2 = (0, 2, 4, 6, 8, 12, 16, 24)
ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build'


def fp16_bits(value):
    try:
        return int.from_bytes(struct.pack('>e', value), 'big')
    except OverflowError:
        return 0x7c00 | (0x8000 if value < 0 else 0)


def fp16_q24(bits):
    exponent = (bits >> 10) & 31
    if exponent == 31:
        return 2047 << 29
    fraction = bits & 1023
    return (1024 + fraction) << (exponent - 1) if exponent else fraction


def scale_bits(max_q24, mode):
    if not max_q24:
        return 0x3c00
    return max(1, fp16_bits(math.ldexp(max_q24, -24) / (6 if mode else 1.75)))


def quantize(value, scale_q24, mode):
    codebook = E2 if mode else E1
    measure = fp16_q24(value) * 8
    code = 0
    for index, (a, b) in enumerate(zip(codebook, codebook[1:]), 1):
        threshold = scale_q24 * (a + b)
        if measure > threshold or (measure == threshold and index % 2 == 0):
            code = index
    return code | (8 if code and value & 0x8000 else 0)


def int_group(product, shift):
    if shift >= 0:
        exact = product << shift
        lost = False
    else:
        exact = product >> -shift
        lost = (exact << -shift) != product
    value = max(-32768, min(32767, exact))
    return value, lost, value != exact


def pack(values, width):
    raw = 0
    for index, value in enumerate(values):
        raw |= (value & ((1 << width)-1)) << (index*width)
    return raw


def unit_vectors():
    with (BUILD / 'scale.hex').open('w') as out:
        for maximum in range(0x7c00):
            for mode in (0, 1):
                out.write(f'{scale_bits(fp16_q24(maximum), mode):04x}\n')

    rng = random.Random(27)
    with (BUILD / 'quant.txt').open('w') as out:
        count = 0
        for scale in (0x0001, 0x0003, 0x03ff, 0x0400, 0x080d, 0x34cd,
                      0x3c00, 0x3c03, 0x7bff):
            for code in range(0x8000):
                value = code ^ (0x8000 if (code & 1) else 0)
                for mode in (0, 1):
                    expected = quantize(value, fp16_q24(scale), mode)
                    out.write(f'{value:04x} {scale:04x} {mode} {expected:x}\n')
                    count += 1
        for _ in range(16000):
            value = rng.randrange(65536)
            scale = rng.randrange(1, 0x7c00)
            mode = rng.randrange(2)
            expected = quantize(value, fp16_q24(scale), mode)
            out.write(f'{value:04x} {scale:04x} {mode} {expected:x}\n')
            count += 1
    print(f'Generated {0x7c00*2} scale and {count} quant vectors')

    with (BUILD / 'align.txt').open('w') as out:
        products = [-2**26, -32769, -32768, -32767, -3, -2, -1, 0,
                    1, 2, 3, 32766, 32767, 32768, 2**26-1]
        pairs = [(value, shift) for value in products for shift in range(-290, 270)]
        pairs.extend((rng.randrange(-2**26, 2**26), rng.randrange(-45, 45))
                     for _ in range(16000))
        for product, shift in pairs:
            value, lost, saturated = int_group(product, shift)
            out.write(f'{product & ((1<<27)-1):07x} {shift & 1023:03x} '
                      f'{value & 65535:04x} {int(lost)} {int(saturated)}\n')


def e2e_vectors():
    rng = random.Random(4608)
    cumulative = [0]*256
    results, aligned_stream = [], []
    final_flags = [False, False]
    with (BUILD / 'input.hex').open('w') as inputs, \
         (BUILD / 'quantized.hex').open('w') as quantized, \
         (BUILD / 'group.hex').open('w') as groups:
        for group in range(147):
            final = group in (143, 146)
            threshold = group % 8
            lsb = -8 if group < 144 else -15
            weight_exp = [rng.randint(-2, 0) for _ in range(16)]
            if group >= 144:
                weight_exp = [3 if col % 2 else -5 for col in range(16)]
            weights = [[rng.randrange(1, 16) for _ in range(16)] for _ in range(32)]
            data = [[fp16_bits(rng.randrange(-64, 65)/64) for _ in range(32)]
                    for _ in range(16)]
            data[0] = [0]*32
            data[1] = [fp16_bits(2)]*29 + [0, 0, fp16_bits(-6)]
            data[2] = [0]*31 + [0x8001]
            data[3] = [fp16_bits(-1)]*32
            mags = [[fp16_q24(value) for value in row] for row in data]
            modes = [int(32*max(row) > threshold*sum(row)) for row in mags]
            scales = [scale_bits(max(row), mode) for row, mode in zip(mags, modes)]
            chosen = [[quantize(v, fp16_q24(scale), mode) for v in row]
                      for row, scale, mode in zip(data, scales, modes)]
            raw = [0]*256
            for beat in range(32):
                acts = [row[beat] for row in data]
                codes = [row[beat] for row in chosen]
                # Change control ports after beat one to test first-beat capture.
                t = threshold if beat == 0 else (threshold+5) % 8
                f = lsb if (beat == 0 and group in (0, 144)) else lsb+2
                contents = pack(acts, 16) | pack(weights[beat], 4) << 256
                contents |= pack(weight_exp if beat == 0 else [7]*16, 8) << 320
                contents |= final << 448 | t << 449 | (f & 255) << 452
                inputs.write(f'{contents:0115x}\n')
                quant = pack(codes, 4) | pack(modes, 1) << 64 | pack(scales, 16) << 80
                quantized.write(f'{quant:084x}\n')
                for row, a in enumerate(codes):
                    ac = (E2 if modes[row] else E1)[a & 7] * (-1 if a & 8 else 1)
                    for col, w in enumerate(weights[beat]):
                        wc = E2[w & 7] * (-1 if w & 8 else 1)
                        raw[row*16+col] += ac*wc
            # FP4 codebooks above use units of 1/4, giving raw product units
            # of 1/16. The array normalizes every group into units of 1/8.
            assert all(value % 2 == 0 for value in raw)
            group_values = [value//2 for value in raw]
            groups.write(f'{pack(group_values, 16):01024x}\n')
            aligned_values = []
            for index, value in enumerate(group_values):
                product = value * fp16_q24(scales[index//16])
                aligned, lost, saturated = int_group(product, weight_exp[index%16]-27-lsb)
                aligned_values.append(aligned)
                cumulative[index] += aligned
                final_flags[0] |= lost
                final_flags[1] |= saturated
            for start in range(0, 256, 8):
                aligned_stream.append(pack(aligned_values[start:start+8], 16))
            if final:
                results.extend(fp16_bits(math.ldexp(value, lsb)) for value in cumulative)
                cumulative[:] = [0]*256
    assert all(final_flags)
    (BUILD / 'aligned.hex').write_text(''.join(f'{word:032x}\n' for word in aligned_stream))
    (BUILD / 'output.hex').write_text(''.join(f'{value:04x}\n' for value in results))
    print('Generated two E2E tiles (K=4608 and K=96), quant/group/DeQuant/FP16 goldens')


if __name__ == '__main__':
    BUILD.mkdir(exist_ok=True)
    unit_vectors()
    e2e_vectors()
