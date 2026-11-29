"""Finite-only FP4 codebooks used by DualFP-MixShift-SA."""

from __future__ import annotations

from enum import IntEnum


class ActMode(IntEnum):
    E1M2 = 0
    E2M1 = 1


E2M1_BASIS = (0, 1, 2, 3, 4, 6, 8, 12)


def split_code(code: int) -> tuple[int, int]:
    if not 0 <= code < 16:
        raise ValueError(f"FP4 code must be in [0, 15], got {code}")
    return (code >> 3) & 1, code & 0x7


def decode_activation_basis(code: int, mode: ActMode | int) -> tuple[int, int]:
    """Return (sign, canonical activation basis v_a), q_a=(-1)^sign*v_a/4."""
    sign, mag = split_code(code)
    mode = ActMode(mode)
    if mode == ActMode.E1M2:
        basis = mag
    else:
        basis = 2 * E2M1_BASIS[mag]
    return sign, basis


def decode_weight_basis(code: int) -> tuple[int, int]:
    """Return (sign, E2M1 weight basis b_w), q_w=(-1)^sign*b_w/2."""
    sign, mag = split_code(code)
    return sign, E2M1_BASIS[mag]


def decode_activation_value(code: int, mode: ActMode | int) -> float:
    sign, basis = decode_activation_basis(code, mode)
    return (-1.0 if sign else 1.0) * basis / 4.0


def decode_weight_value(code: int) -> float:
    sign, basis = decode_weight_basis(code)
    return (-1.0 if sign else 1.0) * basis / 2.0
