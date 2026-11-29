"""Generate binary16 SIMD vectors using exact integer arithmetic."""

from argparse import ArgumentParser
from itertools import product
from pathlib import Path
from random import Random

QNAN = 0x7E00
INF = 0x7C00
LANES = 8


def magnitude_q24(code):
    exponent = (code >> 10) & 31
    fraction = code & 1023
    return fraction if exponent == 0 else (1024 + fraction) << (exponent - 1)


def rounded_shift(number, shift):
    if shift <= 0:
        return number << -shift
    integer, residue = divmod(number, 1 << shift)
    halfway = 1 << (shift - 1)
    return integer + (residue > halfway or (residue == halfway and integer % 2 == 1))


def pack_finite(magnitude, scale, sign):
    if magnitude == 0:
        return sign << 15
    msb = magnitude.bit_length() - 1
    unbiased = msb + scale
    if unbiased < -14:
        subnormal = rounded_shift(magnitude, -24 - scale)
        return (sign << 15) | subnormal
    significand = rounded_shift(magnitude, msb - 10)
    if significand == 2048:
        significand = 1024
        unbiased += 1
    if unbiased > 15:
        return (sign << 15) | INF
    return (sign << 15) | ((unbiased + 15) << 10) | (significand - 1024)


def compute(a, b, op):
    if op == 0:
        return a
    if op == 2:
        b ^= 0x8000
    a_abs, b_abs = a & 0x7FFF, b & 0x7FFF
    a_sign, b_sign = a >> 15, b >> 15
    if a_abs > INF or b_abs > INF:
        return QNAN
    if op == 3:
        sign = a_sign ^ b_sign
        if (a_abs == INF and b_abs == 0) or (b_abs == INF and a_abs == 0):
            return QNAN
        if a_abs == INF or b_abs == INF:
            return (sign << 15) | INF
        return pack_finite(magnitude_q24(a) * magnitude_q24(b), -48, sign)

    if a_abs == INF and b_abs == INF and a_sign != b_sign:
        return QNAN
    if a_abs == INF:
        return a
    if b_abs == INF:
        return b
    a_int = magnitude_q24(a) * (-1 if a_sign else 1)
    b_int = magnitude_q24(b) * (-1 if b_sign else 1)
    result = a_int + b_int
    sign = int(result < 0) if result else a_sign & b_sign
    return pack_finite(abs(result), -24, sign)


def hex_bus(lanes):
    return ''.join(f'{code:04x}' for code in reversed(lanes))


def write_vectors(output, random_beats):
    edges = [
        0x0000, 0x8000, 0x0001, 0x8001, 0x0002, 0x0003, 0x03FF,
        0x83FF, 0x0400, 0x8400, 0x0401, 0x0800, 0x1000, 0x1001,
        0x9000, 0x3555, 0x3800, 0x3BFF, 0x3C00, 0xBC00, 0x3C01,
        0xBC01, 0x4000, 0xC000, 0x6800, 0x77FF, 0x7BFE, 0x7BFF,
        0xFBFF, 0x7C00, 0xFC00, 0x7D00, 0x7E00, 0xFEAB,
    ]
    random = Random(20261111)
    with output.open('w', encoding='ascii') as file:
        count = 0

        def write_beat(op, pairs):
            nonlocal count
            aa, bb = map(list, zip(*pairs))
            yy = [compute(a, b, op) for a, b in pairs]
            file.write(f'{op:x} {hex_bus(aa)} {hex_bus(bb)} {hex_bus(yy)}\n')
            count += 1

        for op in range(4):
            directed = list(product(edges, repeat=2))
            directed += [(0, 0)] * (-len(directed) % LANES)
            for i in range(0, len(directed), LANES):
                write_beat(op, directed[i:i + LANES])

        for _ in range(random_beats):
            op = random.randrange(4)
            pairs = []
            for lane in range(LANES):
                a, b = random.getrandbits(16), random.getrandbits(16)
                if lane == 0:
                    b = (a ^ 0x8000) + random.randint(-2, 2)
                    b &= 0xFFFF
                elif lane == 1:
                    a = random.choice(edges)
                elif lane == 2:
                    b = random.choice(edges)
                pairs.append((a, b))
            write_beat(op, pairs)
    print(f'vectors={count} lanes={count * LANES}')


if __name__ == '__main__':
    parser = ArgumentParser()
    parser.add_argument('output', type=Path)
    parser.add_argument('--random-beats', type=int, default=25000)
    args = parser.parse_args()
    write_vectors(args.output, args.random_beats)
