"""Cocotb regression for tfa_vu_lane.

The lane is the per-element arithmetic of every vector and scalar command.
Each expected value is the golden model's own composition of tfa float
primitives, called through ``tfaref`` in the order the model's command
executor (sw/tfm_accel/model/tfa_model.c) applies them - so this checks that
the lane chains the units exactly as the specification says, bit for bit.

Coverage
    directed    the common latency of every operation; RSQRT's domain flag
    randomised  every one of the fifteen lane operations, several commands
                each with fresh scalars and zero points, corner-biased bf16
                and int8 elements (zeros, subnormals, Inf, NaN, extremes,
                values around the quantiser's ties)
"""
from __future__ import annotations

import struct

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe, sample

CLK_PERIOD_NS = 5.0
LATENCY = 19

OPS = ["ADD", "SUB", "MUL", "ADDS", "MULS", "EXP", "GELU", "PASS", "SSQ",
       "QUANT", "DEQ", "SADD", "SMUL", "SRECIP", "SRSQRT"]
SCALAR_OPS = {"SADD", "SMUL", "SRECIP", "SRSQRT"}
COMMANDS_PER_OP = 6
ELEMENTS = 600
SCALAR_COMMANDS = 150


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def s8(v: int) -> int:
    v &= 0xFF
    return v - 256 if v & 0x80 else v


def bf(x: int) -> int:
    return tfaref.f32_to_bf16(x)


def expected(op: str, a: int, b: int, a8: int, sk: int, sj: int,
             zp: int) -> tuple[int, int]:
    """The model's result for one element: (y, domain)."""
    fa = a << 16
    if op == "ADD":
        return bf(tfaref.f32_add(fa, b << 16)) << 16, 0
    if op == "SUB":
        return bf(tfaref.f32_add(fa, (b ^ 0x8000) << 16)) << 16, 0
    if op == "MUL":
        return bf(tfaref.f32_mul_bf16(fa, b)) << 16, 0
    if op == "ADDS":
        return bf(tfaref.f32_add(fa, sk)) << 16, 0
    if op == "MULS":
        return bf(tfaref.f32_mul_bf16(sk, a)) << 16, 0
    if op == "EXP":
        return bf(tfaref.sfu_exp(tfaref.f32_add(fa, sk ^ 0x80000000))) << 16, 0
    if op == "GELU":
        return bf(tfaref.sfu_gelu(a)) << 16, 0
    if op == "PASS":
        return fa, 0
    if op == "SSQ":
        t = bf(tfaref.f32_add(fa, sj ^ 0x80000000))
        return tfaref.f32_mul_bf16(t << 16, t), 0
    if op == "QUANT":
        return tfaref.f32_quant8(tfaref.f32_mul_bf16(sk, a), s8(zp)) & 0xFFFFFFFF, 0
    if op == "DEQ":
        v16 = bf(tfaref.i32_to_f32(s8(a8) - s8(zp)))
        return bf(tfaref.f32_mul_bf16(sk, v16)) << 16, 0
    if op == "SADD":
        return tfaref.f32_add(sk, sj), 0
    if op == "SMUL":
        return tfaref.f32_mul_bf16(sk, bf(sj)), 0
    if op == "SRECIP":
        return tfaref.sfu_recip(sk), 0
    y, dom = tfaref.sfu_rsqrt(sk)
    return y, int(dom)


# ---------------------------------------------------------------------------
# Stimulus
# ---------------------------------------------------------------------------
def rand_bf16(rng: RandomStream) -> int:
    pick = rng.between(0, 9)
    if pick == 0:
        return rng.choice([0x0000, 0x8000, 0x0001, 0x807F, 0x7F80, 0xFF80,
                           0x7FC0, 0x7F7F, 0xFF7F, 0x0080, 0x3F80, 0xBF80])
    if pick <= 4:  # moderate magnitudes, where most arithmetic happens
        return bf(f32(rng.between(-20000, 20000) / 997.0))
    if pick <= 6:
        return (rng.uint(1) << 15) | (rng.between(110, 140) << 7) | rng.uint(7)
    return rng.uint(16)


def rand_scalar(rng: RandomStream) -> int:
    pick = rng.between(0, 5)
    if pick == 0:
        return rng.choice([0, 0x80000000, f32(1.0), f32(-1.0), 0x7F800000,
                           0x00000001, f32(1e-5), f32(64.0), f32(1 / 64)])
    if pick <= 3:
        return f32(rng.between(-100000, 100000) / 1013.0)
    return rng.uint(32)


# ---------------------------------------------------------------------------
# Driving
# ---------------------------------------------------------------------------
async def bring_up(dut) -> ClockDomain:
    dut._log.info("tfa_vu_lane: %s", describe())
    domain = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    dut.in_valid.value = 0
    dut.op.value = 0
    dut.sk.value = 0
    dut.sj.value = 0
    dut.zp.value = 0
    dut.a.value = 0
    dut.b.value = 0
    dut.a8.value = 0
    await domain.reset()
    return domain


async def run_command(dut, op: str, sk: int, sj: int, zp: int,
                      elems: list[tuple[int, int, int]]) -> None:
    """Hold the command, stream its elements, drain, and check every result."""
    await RisingEdge(dut.clk)
    dut.op.value = OPS.index(op)
    dut.sk.value = sk
    dut.sj.value = sj
    dut.zp.value = zp
    results: list[tuple[int, int]] = []
    for index in range(len(elems) + LATENCY + 1):
        if index > 0:
            await RisingEdge(dut.clk)
        if index < len(elems):
            a, b, a8 = elems[index]
            dut.in_valid.value = 1
            dut.a.value = a
            dut.b.value = b
            dut.a8.value = a8
        else:
            dut.in_valid.value = 0
        await ReadOnly()
        if int(dut.out_valid.value):
            results.append((int(dut.y.value), int(dut.domain.value)))
    await RisingEdge(dut.clk)
    dut.in_valid.value = 0
    assert_eq(len(results), len(elems), f"{op}: number of results")
    for i, ((a, b, a8), got) in enumerate(zip(elems, results)):
        want = expected(op, a, b, a8, sk, sj, zp)
        if got != want:
            raise AssertionError(
                f"{op} sk={sk:08x} sj={sj:08x} zp={zp:02x} element {i} "
                f"a={a:04x} b={b:04x} a8={a8:02x}: got {got[0]:08x}/{got[1]}, "
                f"want {want[0]:08x}/{want[1]}")


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_latency(dut) -> None:
    """Directed: every operation's result appears exactly LATENCY cycles later."""
    domain = await bring_up(dut)
    for op in range(len(OPS)):
        await domain.edge()   # leave the ReadOnly phase of the last sample
        dut.op.value = op
        dut.sk.value = f32(2.0)
        await domain.edge()
        dut.in_valid.value = 1
        dut.a.value = 0x3F80
        await domain.edge()
        dut.in_valid.value = 0
        for cycle in range(1, LATENCY + 4):
            (valid,) = await sample(dut.out_valid)
            if valid:
                assert_eq(cycle, LATENCY, f"latency of {OPS[op]}")
                break
            await domain.edge()
        else:
            raise AssertionError(f"{OPS[op]}: no result")


@cocotb.test()
async def test_rsqrt_domain(dut) -> None:
    """Directed: SRSQRT of -1, +0 and -0 raise domain; of 4 does not."""
    await bring_up(dut)
    for sk in (f32(-1.0), 0x00000000, 0x80000000, f32(4.0)):
        await run_command(dut, "SRSQRT", sk, 0, 0, [(0, 0, 0)])


@cocotb.test()
async def test_vector_ops(dut) -> None:
    """Randomised: every vector operation, fresh scalars per command."""
    await bring_up(dut)
    rng = RandomStream("tfa_vu_lane.vector")
    dut._log.info("%r", rng)
    for op in OPS:
        if op in SCALAR_OPS:
            continue
        for _ in range(COMMANDS_PER_OP):
            sk, sj, zp = rand_scalar(rng), rand_scalar(rng), rng.uint(8)
            if op == "QUANT" and rng.boolean():
                sk = f32(rng.choice([1.0, 8.0, 32.0, 100.0]))   # sensible scales
            elems = [(rand_bf16(rng), rand_bf16(rng), rng.uint(8))
                     for _ in range(ELEMENTS)]
            await run_command(dut, op, sk, sj, zp, elems)


@cocotb.test()
async def test_scalar_ops(dut) -> None:
    """Randomised: the scalar operations on random register values."""
    await bring_up(dut)
    rng = RandomStream("tfa_vu_lane.scalar")
    dut._log.info("%r", rng)
    for op in sorted(SCALAR_OPS):
        for _ in range(SCALAR_COMMANDS):
            await run_command(dut, op, rand_scalar(rng), rand_scalar(rng), 0,
                              [(rand_bf16(rng), 0, 0) for _ in range(3)])
