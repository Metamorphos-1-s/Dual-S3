"""End-to-end FP16 -> dual-FP4 -> RowTriple -> FP16 reference model.

The model follows the existing RTL arithmetic contract exactly:

* E1M2 activation: q_a = signed(magnitude) / 4
* E2M1 activation: q_a = signed(E2M1_BASIS[magnitude]) / 2
* E2M1 weight:     q_w = signed(E2M1_BASIS[magnitude]) / 2

Consequently the RowTriple integer accumulator is eight times the unscaled
FP4 dot product.  With power-of-two group scales the dequantization exponent
is therefore ``act_scale_exp + weight_scale_exp - 3``.
"""

from __future__ import annotations

from dataclasses import dataclass
from fractions import Fraction
import math
import struct
from typing import Iterable, Sequence

from fp4_formats import ActMode, E2M1_BASIS, decode_activation_basis, decode_weight_basis


FP16_MAX_FINITE_BITS = 0x7BFF
FP16_POS_INF_BITS = 0x7C00

E1M2_LEVELS = tuple(Fraction(i, 4) for i in range(8))
E2M1_LEVELS = tuple(Fraction(i, 2) for i in E2M1_BASIS)


@dataclass(frozen=True)
class QuantizedGroup:
    codes: tuple[int, ...]
    mode: ActMode
    scale_exp: int
    max_abs_fixed_q24: int
    sum_abs_fixed_q24: int


@dataclass(frozen=True)
class CAccStatus:
    precision_lost: bool
    saturated: bool


def fp16_bits_to_float(bits: int) -> float:
    return struct.unpack(">e", int(bits & 0xFFFF).to_bytes(2, "big"))[0]


def float_to_fp16_bits(value: float) -> int:
    if math.isnan(value):
        return 0x7E00
    try:
        return int.from_bytes(struct.pack(">e", value), "big")
    except OverflowError:
        return FP16_POS_INF_BITS | (0x8000 if value < 0 else 0)


def sanitize_fp16_abs_bits(bits: int) -> int:
    """Return a finite positive FP16 magnitude; NaN/Inf saturate to max."""

    magnitude = bits & 0x7FFF
    if (magnitude >> 10) == 0x1F:
        return FP16_MAX_FINITE_BITS
    return magnitude


def fp16_abs_to_fixed_q24(bits: int) -> int:
    """Convert |FP16| exactly to an unsigned integer in units of 2^-24."""

    magnitude = sanitize_fp16_abs_bits(bits)
    exponent = (magnitude >> 10) & 0x1F
    fraction = magnitude & 0x3FF
    if exponent == 0:
        return fraction
    significand = 0x400 | fraction
    return significand << (exponent - 1)


def fp16_bits_to_fraction(bits: int) -> Fraction:
    magnitude_q24 = fp16_abs_to_fixed_q24(bits)
    value = Fraction(magnitude_q24, 1 << 24)
    return -value if (bits & 0x8000) and magnitude_q24 else value


def choose_activation_mode(
    values: Sequence[int], ratio_num: int = 2, ratio_den: int = 1
) -> ActMode:
    """Select E2M1 when max/mean_abs is greater than ratio_num/ratio_den."""

    if not values:
        raise ValueError("an activation group must not be empty")
    if ratio_num <= 0 or ratio_den <= 0:
        raise ValueError("selector ratio must be positive")
    magnitudes = [fp16_abs_to_fixed_q24(value) for value in values]
    maximum = max(magnitudes)
    total = sum(magnitudes)
    if maximum == 0:
        return ActMode.E1M2
    lhs = len(values) * maximum * ratio_den
    rhs = total * ratio_num
    return ActMode.E2M1 if lhs > rhs else ActMode.E1M2


def pow2_scale_exp(max_abs_bits: int, mode: ActMode | int) -> int:
    """Smallest integer e for which max_abs <= qmax(mode) * 2**e."""

    maximum = Fraction(fp16_abs_to_fixed_q24(max_abs_bits), 1 << 24)
    if maximum == 0:
        return 0
    qmax = E1M2_LEVELS[-1] if ActMode(mode) == ActMode.E1M2 else E2M1_LEVELS[-1]
    exponent = maximum.numerator.bit_length() - maximum.denominator.bit_length()
    while maximum > qmax * _pow2_fraction(exponent):
        exponent += 1
    while maximum <= qmax * _pow2_fraction(exponent - 1):
        exponent -= 1
    return exponent


def _pow2_fraction(exponent: int) -> Fraction:
    return Fraction(1 << exponent, 1) if exponent >= 0 else Fraction(1, 1 << -exponent)


def _nearest_code_index(value: Fraction, levels: Sequence[Fraction]) -> int:
    distances = [abs(value - level) for level in levels]
    best = min(distances)
    candidates = [index for index, distance in enumerate(distances) if distance == best]
    if len(candidates) == 1:
        return candidates[0]
    even = [index for index in candidates if (index & 1) == 0]
    return even[0] if even else candidates[0]


def quantize_fp16_pow2(bits: int, mode: ActMode | int, scale_exp: int) -> int:
    """Quantize one FP16 code with RTNE into the selected finite FP4 codebook."""

    mode = ActMode(mode)
    value = fp16_bits_to_fraction(bits)
    magnitude = abs(value) / _pow2_fraction(scale_exp)
    levels = E1M2_LEVELS if mode == ActMode.E1M2 else E2M1_LEVELS
    magnitude = min(magnitude, levels[-1])
    code_magnitude = _nearest_code_index(magnitude, levels)
    sign = 1 if value < 0 and code_magnitude != 0 else 0
    return (sign << 3) | code_magnitude


def quantize_activation_group(
    values: Sequence[int], ratio_num: int = 2, ratio_den: int = 1
) -> QuantizedGroup:
    mode = choose_activation_mode(values, ratio_num, ratio_den)
    max_abs_bits = max((sanitize_fp16_abs_bits(value) for value in values), default=0)
    scale_exp = pow2_scale_exp(max_abs_bits, mode)
    return QuantizedGroup(
        codes=tuple(quantize_fp16_pow2(value, mode, scale_exp) for value in values),
        mode=mode,
        scale_exp=scale_exp,
        max_abs_fixed_q24=fp16_abs_to_fixed_q24(max_abs_bits),
        sum_abs_fixed_q24=sum(fp16_abs_to_fixed_q24(value) for value in values),
    )


def rowtriple_group_accumulate(
    activation_codes: Sequence[int], activation_mode: ActMode | int, weight_codes: Sequence[int]
) -> int:
    if len(activation_codes) != len(weight_codes):
        raise ValueError("activation and weight groups must have equal length")
    accumulator = 0
    for activation, weight in zip(activation_codes, weight_codes):
        activation_sign, activation_basis = decode_activation_basis(activation, activation_mode)
        weight_sign, weight_basis = decode_weight_basis(weight)
        product = activation_basis * weight_basis
        accumulator += -product if activation_sign ^ weight_sign else product
    return accumulator


def dequantize_acc_to_fp16_bits(
    accumulator: int, activation_scale_exp: int, weight_scale_exp: int
) -> int:
    scale_exp = activation_scale_exp + weight_scale_exp - 3
    return signed_int_pow2_to_fp16_bits(accumulator, scale_exp)


def signed_int_pow2_to_fp16_bits(value: int, scale_exp: int) -> int:
    exact = Fraction(value, 1) * _pow2_fraction(scale_exp)
    bits = float_to_fp16_bits(float(exact))
    return 0 if (bits & 0x7FFF) == 0 else bits


def align_group_acc_to_cacc(
    accumulator: int,
    group_scale_exp: int,
    cacc_lsb_exp: int = -16,
    cacc_width: int = 32,
) -> tuple[int, bool, bool]:
    """Align one signed group sum into CAcc integer units with RTNE/saturation."""

    minimum = -(1 << (cacc_width - 1))
    maximum = (1 << (cacc_width - 1)) - 1
    shift = group_scale_exp - cacc_lsb_exp
    precision_lost = False
    if shift >= 0:
        aligned = accumulator << shift
    else:
        amount = -shift
        magnitude = abs(accumulator)
        kept = magnitude >> amount
        lost = magnitude & ((1 << amount) - 1)
        halfway = 1 << (amount - 1)
        rounded = kept + (lost > halfway or (lost == halfway and (kept & 1)))
        aligned = -rounded if accumulator < 0 else rounded
        precision_lost = lost != 0
    saturated = aligned < minimum or aligned > maximum
    return min(max(aligned, minimum), maximum), precision_lost, saturated


def saturating_cacc_add(lhs: int, rhs: int, cacc_width: int = 32) -> tuple[int, bool]:
    minimum = -(1 << (cacc_width - 1))
    maximum = (1 << (cacc_width - 1)) - 1
    total = lhs + rhs
    saturated = total < minimum or total > maximum
    return min(max(total, minimum), maximum), saturated


def matmul_group_8x8(
    activations_fp16: Sequence[Sequence[int]],
    weights_fp4: Sequence[Sequence[int]],
    weight_scale_exp: Sequence[int],
    ratio_num: int = 2,
    ratio_den: int = 1,
) -> tuple[tuple[int, ...], tuple[QuantizedGroup, ...]]:
    """Compute one ROWS=COLS=8 group and return row-major FP16 results."""

    if len(activations_fp16) != 8 or len(weights_fp4) != 8 or len(weight_scale_exp) != 8:
        raise ValueError("the current end-to-end top is fixed at 8x8")
    groups = tuple(
        quantize_activation_group(row, ratio_num, ratio_den) for row in activations_fp16
    )
    group_size = len(groups[0].codes)
    if any(len(group.codes) != group_size for group in groups):
        raise ValueError("activation rows must use the same group size")
    if any(len(column) != group_size for column in weights_fp4):
        raise ValueError("weight columns must match the activation group size")

    results: list[int] = []
    for row in range(8):
        for column in range(8):
            accumulator = rowtriple_group_accumulate(
                groups[row].codes, groups[row].mode, weights_fp4[column]
            )
            results.append(
                dequantize_acc_to_fp16_bits(
                    accumulator, groups[row].scale_exp, weight_scale_exp[column]
                )
            )
    return tuple(results), groups


def matmul_kgroups_8x8(
    activations_fp16: Sequence[Sequence[Sequence[int]]],
    weights_fp4: Sequence[Sequence[Sequence[int]]],
    weight_scale_exp: Sequence[Sequence[int]],
    ratio_num: int = 2,
    ratio_den: int = 1,
    cacc_lsb_exp: int = -16,
    cacc_width: int = 32,
) -> tuple[tuple[int, ...], CAccStatus]:
    """Accumulate multiple 8x8xGROUP_SIZE tiles and round only once to FP16."""

    if not activations_fp16:
        raise ValueError("at least one K-group is required")
    if not (
        len(activations_fp16) == len(weights_fp4) == len(weight_scale_exp)
    ):
        raise ValueError("activation, weight and scale K-group counts must match")

    cacc = [0] * 64
    precision_lost = False
    saturated = False
    for activation_tile, weight_tile, weight_scales in zip(
        activations_fp16, weights_fp4, weight_scale_exp
    ):
        if len(activation_tile) != 8 or len(weight_tile) != 8 or len(weight_scales) != 8:
            raise ValueError("each K-group must use the fixed 8x8 interface")
        activation_groups = tuple(
            quantize_activation_group(row, ratio_num, ratio_den)
            for row in activation_tile
        )
        group_size = len(activation_groups[0].codes)
        if any(len(group.codes) != group_size for group in activation_groups):
            raise ValueError("activation rows must use the same group size")
        if any(len(column) != group_size for column in weight_tile):
            raise ValueError("weight columns must match the activation group size")

        for row in range(8):
            for column in range(8):
                index = row * 8 + column
                group_acc = rowtriple_group_accumulate(
                    activation_groups[row].codes,
                    activation_groups[row].mode,
                    weight_tile[column],
                )
                group_exp = (
                    activation_groups[row].scale_exp
                    + weight_scales[column]
                    - 3
                )
                increment, inexact, align_sat = align_group_acc_to_cacc(
                    group_acc, group_exp, cacc_lsb_exp, cacc_width
                )
                cacc[index], add_sat = saturating_cacc_add(
                    cacc[index], increment, cacc_width
                )
                precision_lost |= inexact
                saturated |= align_sat or add_sat

    results = tuple(
        signed_int_pow2_to_fp16_bits(value, cacc_lsb_exp) for value in cacc
    )
    return results, CAccStatus(precision_lost=precision_lost, saturated=saturated)


def fp16_codes(values: Iterable[float]) -> tuple[int, ...]:
    return tuple(float_to_fp16_bits(value) for value in values)
