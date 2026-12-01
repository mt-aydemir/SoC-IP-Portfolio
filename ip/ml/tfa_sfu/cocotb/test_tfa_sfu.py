"""Cocotb regression for tfa_sfu.

Every expected value comes from the tfm_accel C golden model through
``tfaref``; every check is an equality on the result bits and the domain
flag.

Coverage
    directed    reset state, the common latency of all four functions, and
                the literal special cases: EXP(0) = 1, RECIP of powers of two
                and of +-0, a reciprocal that flushes, RSQRT of 4, of 2 (an
                odd exponent), of zero, -0 and negatives (domain), GELU(0)
    exhaustive  EXP and GELU over every one of the 65 536 bf16 inputs - Inf,
                NaN and subnormal patterns included - with GELU's operand
                carrying random low bits that must be ignored
    segments    RECIP and RSQRT at every table segment, at the interpolation
                points that matter (r = 0, 1, 511, 512, 1023, ...), across the
                exponent range and both signs
    randomised  random fp32 operands for EXP, RECIP and RSQRT
    regression  a mixed stream, a random function every cycle, idle gaps
"""
from __future__ import annotations

import struct

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe, sample

CLK_PERIOD_NS = 5.0
LATENCY = 11

F_EXP, F_RECIP, F_RSQRT, F_GELU = range(4)
F_NAMES = ["EXP", "RECIP", "RSQRT", "GELU"]

RANDOM_PER_FUNC = 15000
MIXED_OPS = 30000
F32_MAX = 0x7F7FFFFF


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def expected(func: int, x: int) -> tuple[int, int]:
    """The specified (result, domain) of one operation."""
    if func == F_EXP:
        return tfaref.sfu_exp(x), 0
    if func == F_RECIP:
        return tfaref.sfu_recip(x), 0
    if func == F_RSQRT:
        y, dom = tfaref.sfu_rsqrt(x)
        return y, int(dom)
    return tfaref.sfu_gelu(x >> 16), 0


# ---------------------------------------------------------------------------
# Driving
# ---------------------------------------------------------------------------
async def bring_up(dut) -> ClockDomain:
    dut._log.info("tfa_sfu: %s", describe())
    domain = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    dut.in_valid.value = 0
    dut.func.value = 0
    dut.x.value = 0
    await domain.reset()
    return domain


async def run_ops(dut, ops: list[tuple[int, int] | None]) -> list[tuple[int, int]]:
    """Drive *ops* one per cycle (None is an idle cycle); collect results."""
    results: list[tuple[int, int]] = []
    for index in range(len(ops) + LATENCY + 1):
        await RisingEdge(dut.clk)
        job = ops[index] if index < len(ops) else None
        if job is None:
            dut.in_valid.value = 0
        else:
            dut.in_valid.value = 1
            dut.func.value = job[0]
            dut.x.value = job[1]
        await ReadOnly()
        if int(dut.out_valid.value):
            results.append((int(dut.y.value), int(dut.domain.value)))
    await RisingEdge(dut.clk)
    return results


async def check_ops(dut, ops: list[tuple[int, int] | None]) -> None:
    jobs = [j for j in ops if j is not None]
    results = await run_ops(dut, ops)
    assert_eq(len(results), len(jobs), "number of results")
    for index, ((func, x), got) in enumerate(zip(jobs, results)):
        want = expected(func, x)
        if got != want:
            raise AssertionError(
                f"op {index}: {F_NAMES[func]} x={x:08x}: got y={got[0]:08x} "
                f"domain={got[1]}, want y={want[0]:08x} domain={want[1]}")


# ---------------------------------------------------------------------------
# Stimulus
# ---------------------------------------------------------------------------
INTERP_POINTS = [0, 1, 2, 511, 512, 513, 1021, 1022, 1023]
EXPONENTS = [0, 1, 2, 3, 63, 64, 126, 127, 128, 129, 190, 252, 253, 254, 255]


def segment_sweep(rng: RandomStream) -> list[int]:
    """Operands at every segment's interpolation points, many exponents."""
    out = []
    for idx in range(64):
        for r in INTERP_POINTS:
            for exp in EXPONENTS:
                frac = (idx << 17) | (r << 7) | rng.uint(7)
                out.append((rng.uint(1) << 31) | (exp << 23) | frac)
    return out


def rand_f32(rng: RandomStream) -> int:
    pick = rng.between(0, 3)
    if pick == 0:
        return rng.uint(32)
    if pick == 1:  # the range EXP cares about
        return f32(rng.between(-100_000, 100_000) / 1000.0)
    if pick == 2:
        return (rng.uint(1) << 31) | (rng.between(100, 140) << 23) | rng.uint(23)
    return f32(rng.between(-30_000, 30_000) / 1000.0)


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_reset_state(dut) -> None:
    """Directed: no result is claimed after reset."""
    await bring_up(dut)
    (out_valid,) = await sample(dut.out_valid)
    assert_eq(out_valid, 0, "out_valid after reset")


@cocotb.test()
async def test_latency(dut) -> None:
    """Directed: every function's result appears exactly LATENCY cycles later."""
    domain = await bring_up(dut)
    for func in range(4):
        await domain.edge()
        dut.in_valid.value = 1
        dut.func.value = func
        dut.x.value = f32(1.5)
        await domain.edge()
        dut.in_valid.value = 0
        for cycle in range(1, LATENCY + 4):
            (valid,) = await sample(dut.out_valid)
            if valid:
                assert_eq(cycle, LATENCY, f"latency of {F_NAMES[func]}")
                break
            await domain.edge()
        else:
            raise AssertionError(f"{F_NAMES[func]}: no result")


@cocotb.test()
async def test_special_cases(dut) -> None:
    """Directed: literal answers, checked against both the model and the RTL."""
    await bring_up(dut)
    literal = [
        (F_EXP, 0x00000000, f32(1.0), 0),
        (F_EXP, 0x80000000, f32(1.0), 0),
        (F_EXP, 0x00000001, f32(1.0), 0),                # subnormal reads as 0
        (F_RECIP, f32(4.0), f32(0.25), 0),
        (F_RECIP, f32(-0.5), f32(-2.0), 0),
        (F_RECIP, 0x00000000, F32_MAX, 0),
        (F_RECIP, 0x80000000, 0x80000000 | F32_MAX, 0),
        (F_RECIP, f32(2.0 ** 127), 0x00000000, 0),      # 2^-127 flushes
        (F_RECIP, f32(-(2.0 ** 126)), 0x80800000, 0),   # 2^-126 survives
        (F_RSQRT, f32(4.0), f32(0.5), 0),
        (F_RSQRT, f32(2.0), 0x3F350500, 0),             # Q1[0] = 46341 / 2^16
        (F_RSQRT, f32(-1.0), F32_MAX, 1),
        (F_RSQRT, 0x00000000, F32_MAX, 1),
        (F_RSQRT, 0x80000000, F32_MAX, 1),
        (F_RSQRT, 0x7F800000, None, 0),                  # Inf reads as max
        (F_GELU, 0x00000000, 0x00000000, 0),
        (F_GELU, 0x0000FFFF, 0x00000000, 0),             # low half ignored
    ]
    ops = [(func, x) for func, x, _, _ in literal]
    results = await run_ops(dut, ops)
    assert_eq(len(results), len(ops), "number of results")
    for (func, x, want_y, want_d), got in zip(literal, results):
        model = expected(func, x)
        if want_y is not None and model != (want_y, want_d):
            raise AssertionError(f"model: {F_NAMES[func]} x={x:08x}: {model[0]:08x}/"
                                 f"{model[1]}, want {want_y:08x}/{want_d}")
        if got != model:
            raise AssertionError(f"RTL: {F_NAMES[func]} x={x:08x}: {got[0]:08x}/"
                                 f"{got[1]}, want {model[0]:08x}/{model[1]}")


@cocotb.test()
async def test_exp_all_bf16(dut) -> None:
    """Exhaustive: EXP of every bf16 value."""
    await bring_up(dut)
    await check_ops(dut, [(F_EXP, b << 16) for b in range(1 << 16)])


@cocotb.test()
async def test_gelu_all_bf16(dut) -> None:
    """Exhaustive: GELU of every bf16 value, with random low bits."""
    await bring_up(dut)
    rng = RandomStream("tfa_sfu.gelu")
    dut._log.info("%r", rng)
    await check_ops(dut, [(F_GELU, (b << 16) | rng.uint(16)) for b in range(1 << 16)])


@cocotb.test()
async def test_recip_segments(dut) -> None:
    """Segments: RECIP at every segment's interpolation points."""
    await bring_up(dut)
    rng = RandomStream("tfa_sfu.recip_seg")
    await check_ops(dut, [(F_RECIP, x) for x in segment_sweep(rng)])


@cocotb.test()
async def test_rsqrt_segments(dut) -> None:
    """Segments: RSQRT at every segment's interpolation points, both parities."""
    await bring_up(dut)
    rng = RandomStream("tfa_sfu.rsqrt_seg")
    await check_ops(dut, [(F_RSQRT, x) for x in segment_sweep(rng)])


@cocotb.test()
async def test_random(dut) -> None:
    """Randomised: EXP, RECIP and RSQRT on random fp32 operands."""
    await bring_up(dut)
    rng = RandomStream("tfa_sfu.random")
    dut._log.info("%d per function, %r", RANDOM_PER_FUNC, rng)
    ops = [(f, rand_f32(rng)) for f in (F_EXP, F_RECIP, F_RSQRT)
           for _ in range(RANDOM_PER_FUNC)]
    await check_ops(dut, rng.shuffled(ops))


@cocotb.test()
async def test_mixed_stream(dut) -> None:
    """Regression: a random function every cycle, with idle gaps."""
    await bring_up(dut)
    rng = RandomStream("tfa_sfu.mixed")
    dut._log.info("mixed stream, %d operations, %r", MIXED_OPS, rng)
    ops: list[tuple[int, int] | None] = []
    for _ in range(MIXED_OPS):
        if rng.boolean(0.1):
            ops.append(None)
        else:
            ops.append((rng.between(0, 3), rand_f32(rng)))
    await check_ops(dut, ops)
