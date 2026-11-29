"""DUAL rotation contract. Standard library only; exact integer butterfly.

Row-vector convention: Q=D*H/sqrt(N), X'=X*Q, W'=Q.T*W.
Only static linear-layer weights are covered by the offline helper.
"""
from __future__ import annotations
from decimal import Decimal, localcontext
from fractions import Fraction
import math, struct

INV_SQRT2_Q48 = 199032864766430

def fht(values):
    y = list(values)
    n = len(y)
    if n < 1 or n & (n - 1):
        raise ValueError('FHT length must be a positive power of two')
    d = 1
    while d < n:
        for b in range(0, n, 2*d):
            for j in range(d):
                a, c = y[b+j], y[b+j+d]
                y[b+j], y[b+j+d] = a+c, a-c
        d *= 2
    return y

def bank(i):
    v = 0
    while i:
        v ^= i & 7
        i >>= 3
    return v

def batches(n, p):
    ln = n.bit_length()-1
    if n < 8:
        return [[list(range(n))]]
    d, r = 1 << (3*p), ln-3*p
    if r >= 3:
        return [[[b+t+m*d for m in range(8)]]
                for b in range(0,n,8*d) for t in range(d)]
    radix = 1 << r
    return [[[((j//radix)<<3)+(j%radix)+g*radix+m*d
              for m in range(radix)] for g in range(8//radix)]
            for j in range(n//8)]

def check_schedule(n):
    assert len({(bank(i),i//8) for i in range(n)}) == n
    for p in range((n.bit_length()+1)//3):
        seen = []
        for groups in batches(n,p):
            ids = [i for g in groups for i in g]
            assert len(set(map(bank,ids))) == len(ids)
            seen.extend(ids)
        assert sorted(seen) == list(range(n))

def fp16_to_q24(bits):
    e, f = (bits >> 10) & 31, bits & 1023
    special = e == 31
    mag = 2047 << 29 if special else f if e == 0 else (1024+f) << (e-1)
    return (-mag if bits & 0x8000 else mag), special

def round_right_even(m, shift):
    if shift <= 0:
        return m << -shift
    q, r = divmod(m, 1 << shift)
    half = 1 << (shift-1)
    return q + (r > half or (r == half and q & 1))

def integer_pow2_to_fp16(v, scale):
    if not v:
        return 0
    sign, mag = (0x8000 if v < 0 else 0), abs(v)
    msb = mag.bit_length()-1
    e = msb+scale
    if e < -14:
        rounded = round_right_even(mag, -(scale+24))
        return sign | (0x400 if rounded >= 1024 else rounded) if rounded else 0
    rounded = round_right_even(mag, msb-10)
    if rounded >= 2048:
        rounded >>= 1
        e += 1
    if e > 15:
        return sign | 0x7c00
    return sign | ((e+15)<<10) | (rounded & 1023)

def normalized_fp16(v, logn):
    scale = -24 - logn//2
    if logn & 1:
        v *= INV_SQRT2_Q48
        scale -= 48
    return integer_pow2_to_fp16(v, scale)

def rotate_fp16_row(bits, flips=None):
    n = len(bits)
    flips = [False]*n if flips is None else flips
    if len(flips) != n:
        raise ValueError('sign mask length mismatch')
    fixed = [fp16_to_q24(b ^ (0x8000 if f else 0))[0]
             for b,f in zip(bits,flips)]
    return [normalized_fp16(v,n.bit_length()-1) for v in fht(fixed)]

def rotate_weights(weights, flips=None):
    """W'=H*D*W/sqrt(N), input/output lists shaped K x O, BEFORE FP4."""
    n = len(weights)
    if not n or n & (n-1):
        raise ValueError('Weight K must be a positive power of two')
    cols = len(weights[0])
    if any(len(r) != cols for r in weights):
        raise ValueError('Ragged weight matrix')
    flips = [False]*n if flips is None else flips
    if len(flips) != n:
        raise ValueError('sign mask length mismatch')
    out = [[0.0]*cols for _ in range(n)]
    for c in range(cols):
        v = fht([(-1 if flips[k] else 1)*weights[k][c] for k in range(n)])
        for k in range(n):
            out[k][c] = v[k]/math.sqrt(n)
    return out

def verify_linear_identity(x,w,flips):
    n = len(x)
    xr = [v/math.sqrt(n) for v in fht([(-a if f else a) for a,f in zip(x,flips)])]
    wr = rotate_weights(w,flips)
    a = [sum(x[k]*w[k][c] for k in range(n)) for c in range(len(w[0]))]
    b = [sum(xr[k]*wr[k][c] for k in range(n)) for c in range(len(w[0]))]
    return max(abs(u-v) for u,v in zip(a,b))
