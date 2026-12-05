"""Cocotb regression for tfa_fp.

Every expected value comes from the tfm_accel C golden model through
``tfaref`` - the same code the model's self-test checks against the host FPU
and the driver will run on the board - so a pass here means the RTL and the
specification agree bit for bit. Every check is an equality.

Coverage
    directed   reset state, the three-cycle latency, and the special-case rules
               of spec section 6: -0 + -0, exact cancellation, Inf and NaN
               inputs, subnormal inputs and results, overflow, ties in every
               rounding (F2BF, I2F, F2I8), INT32_MIN, max(-0, +0), the
               reserved opcodes
    randomised per operation, corner-biased operands: exponents at the
               ends of the range and near each other (alignment and
               cancellation in ADD), products at the underflow and overflow
               boundaries (MUL), tie patterns in the discarded bits
    regression a mixed stream with a random operation every cycle and random
               idle cycles, checking that results come out in order and
               attributed to the right unit
"""
from __future__ import annotations

import struct

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe, sample

CLK_PERIOD_NS = 5.0
LATENCY = 3

OP_ADD, OP_MUL, OP_F2BF, OP_I2F, OP_F2I8, OP_MAX = range(6)
OP_NAMES = ["ADD", "MUL", "F2BF", "I2F", "F2I8", "MAX", "RSV6", "RSV7"]

RANDOM_PER_OP = 12000
MIXED_OPS = 20000

F32_MAX = 0x7F7FFFFF


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def expected(op: int, a: int, b: int) -> int:
    """The specified result of one operation."""
    if op == OP_ADD:
        return tfaref.f32_add(a, b)
    if op == OP_MUL:
        return tfaref.f32_mul_bf16(a, b >> 16)
    if op == OP_F2BF:
        return tfaref.f32_to_bf16(a) << 16
    if op == OP_I2F:
        return tfaref.i32_to_f32(a)
    if op == OP_F2I8:
        zp = (b & 0xFF) - 256 if b & 0x80 else b & 0xFF
        return tfaref.f32_quant8(a, zp) & 0xFFFFFFFF
    if op == OP_MAX:
        return tfaref.f32_max(a, b)
    return 0


# ---------------------------------------------------------------------------
# Stimulus
# ---------------------------------------------------------------------------
CORNER_EXPS = [0, 1, 2, 3, 23, 24, 100, 125, 126, 127, 128, 129, 150, 200,
               252, 253, 254, 255]


def rand_mant(rng: RandomStream) -> int:
    pick = rng.between(0, 9)
    if pick == 0:
        return 0
    if pick == 1:
        return 0x7FFFFF
    if pick == 2:  # a bf16 tie: discarded half exactly 0x8000
        return (rng.uint(7) << 16) | 0x8000
    if pick == 3:  # just either side of a bf16 tie
        return (rng.uint(7) << 16) | rng.choice([0x7FFF, 0x8001])
    if pick == 4:  # bf16-representable
        return rng.uint(7) << 16
    return rng.uint(23)


def rand_f32(rng: RandomStream, exp: int | None = None) -> int:
    if exp is None:
        exp = rng.choice(CORNER_EXPS) if rng.boolean(0.3) else rng.between(0, 255)
    exp = max(0, min(255, exp))
    return (rng.uint(1) << 31) | (exp << 23) | rand_mant(rng)


def exp_of(x: int) -> int:
    return (x >> 23) & 0xFF


def gen_add(rng: RandomStream) -> tuple[int, int]:
    a = rand_f32(rng)
    pick = rng.between(0, 9)
    if pick < 5:  # alignment: a nearby exponent
        b = rand_f32(rng, exp_of(a) + rng.between(-30, 30))
    elif pick < 7:  # cancellation: same or adjacent exponent, opposite sign
        b = rand_f32(rng, exp_of(a) + rng.between(-1, 1)) | ((~a) & 0x80000000)
    elif pick == 7:  # exact negation, or one ulp away
        b = (a ^ 0x80000000) + rng.between(-1, 1)
        b &= 0xFFFFFFFF
    else:
        b = rand_f32(rng)
    return (a, b) if rng.boolean() else (b, a)


def gen_mul(rng: RandomStream) -> tuple[int, int]:
    a = rand_f32(rng)
    if rng.boolean(0.4):  # aim at the underflow or overflow boundary
        target = rng.choice([1, 254]) + rng.between(-3, 3)
        eb = target + 127 - exp_of(a)
        b16 = rand_f32(rng, eb) >> 16
    else:
        b16 = rand_f32(rng) >> 16
    return a, b16 << 16


def gen_i2f(rng: RandomStream) -> tuple[int, int]:
    pick = rng.between(0, 7)
    if pick == 0:
        v = rng.sint(32)
    elif pick == 1:
        v = rng.sint(rng.between(1, 26))
    elif pick == 2:
        k = rng.between(0, 31)
        v = (1 << k) + rng.between(-1, 1)
    elif pick == 3:  # ties at 24 bits: 2^24 + 1, shifted
        k = rng.between(0, 6)
        v = ((1 << 24) + rng.choice([1, 3, 5])) << k
    elif pick == 4:
        v = rng.choice([0, -1, 1, -(1 << 31), (1 << 31) - 1, 16777217, -16777217])
    else:
        v = rng.sint(rng.between(20, 32))
    if not rng.boolean() and pick != 4:
        v = -v
    return v & 0xFFFFFFFF, 0


def gen_f2i8(rng: RandomStream) -> tuple[int, int]:
    pick = rng.between(0, 5)
    if pick <= 2:
        x = rng.between(-300, 300) + rng.choice([0.0, 0.25, 0.5, 0.75])
        a = f32(x)
    elif pick == 3:
        a = f32(rng.between(-1 << 22, 1 << 22) / 1024.0)
    elif pick == 4:
        a = rand_f32(rng, rng.between(120, 140))
    else:
        a = rand_f32(rng)
    return a, rng.uint(8)


def gen_max(rng: RandomStream) -> tuple[int, int]:
    a = rand_f32(rng)
    pick = rng.between(0, 4)
    if pick == 0:
        b = a
    elif pick == 1:
        b = a ^ 0x80000000
    elif pick == 2:
        b = (a + rng.between(-2, 2)) & 0xFFFFFFFF
    else:
        b = rand_f32(rng)
    return a, b


GENERATORS = {OP_ADD: gen_add, OP_MUL: gen_mul, OP_I2F: gen_i2f,
              OP_F2I8: gen_f2i8, OP_MAX: gen_max,
              OP_F2BF: lambda rng: (rand_f32(rng), 0)}


# ---------------------------------------------------------------------------
# Driving
# ---------------------------------------------------------------------------
async def bring_up(dut) -> ClockDomain:
    dut._log.info("tfa_fp: %s", describe())
    domain = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    dut.in_valid.value = 0
    dut.op.value = 0
    dut.a.value = 0
    dut.b.value = 0
    await domain.reset()
    return domain


async def run_ops(dut, ops: list[tuple[int, int, int] | None]) -> list[int]:
    """Drive *ops* one per cycle (None is an idle cycle); collect results."""
    results: list[int] = []
    for index in range(len(ops) + LATENCY + 1):
        await RisingEdge(dut.clk)
        job = ops[index] if index < len(ops) else None
        if job is None:
            dut.in_valid.value = 0
        else:
            op, a, b = job
            dut.in_valid.value = 1
            dut.op.value = op
            dut.a.value = a
            dut.b.value = b
        await ReadOnly()
        if int(dut.out_valid.value):
            results.append(int(dut.y.value))
    await RisingEdge(dut.clk)
    return results


async def check_ops(dut, ops: list[tuple[int, int, int] | None]) -> None:
    jobs = [j for j in ops if j is not None]
    results = await run_ops(dut, ops)
    assert_eq(len(results), len(jobs), "number of results")
    for index, ((op, a, b), got) in enumerate(zip(jobs, results)):
        want = expected(op, a, b)
        if got != want:
            raise AssertionError(
                f"op {index}: {OP_NAMES[op]} a={a:08x} b={b:08x}: "
                f"got {got:08x}, want {want:08x}")


# ---------------------------------------------------------------------------
# Directed tests
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_reset_state(dut) -> None:
    """Directed: no result is claimed after reset."""
    await bring_up(dut)
    (out_valid,) = await sample(dut.out_valid)
    assert_eq(out_valid, 0, "out_valid after reset")


@cocotb.test()
async def test_latency(dut) -> None:
    """Directed: every operation's result appears exactly LATENCY cycles later."""
    domain = await bring_up(dut)
    for op in range(8):
        await domain.edge()
        dut.in_valid.value = 1
        dut.op.value = op
        dut.a.value = f32(1.5)
        dut.b.value = f32(2.0)
        await domain.edge()
        dut.in_valid.value = 0
        for cycle in range(1, LATENCY + 4):
            (valid,) = await sample(dut.out_valid)
            if valid:
                assert_eq(cycle, LATENCY, f"latency of {OP_NAMES[op]}")
                break
            await domain.edge()
        else:
            raise AssertionError(f"{OP_NAMES[op]}: no result")


@cocotb.test()
async def test_special_cases(dut) -> None:
    """Directed: the rules of spec section 6, one by one, against the model
    and, where the value is obvious, against the literal answer too."""
    await bring_up(dut)
    neg0, pinf, ninf, qnan = 0x80000000, 0x7F800000, 0xFF800000, 0x7FC00001
    sub, nsub = 0x00000001, 0x807FFFFF
    one, two = f32(1.0), f32(2.0)
    literal = [
        (OP_ADD, neg0, neg0, neg0),                       # -0 + -0 = -0
        (OP_ADD, 0, neg0, 0),                             # +0 + -0 = +0
        (OP_ADD, one, f32(-1.0), 0),                      # x + -x = +0
        (OP_ADD, pinf, 0, F32_MAX),                       # Inf reads as max
        (OP_ADD, qnan, one, F32_MAX),                     # NaN reads as +max
        (OP_ADD, F32_MAX, F32_MAX, F32_MAX),              # overflow saturates
        (OP_ADD, 0x00800000, 0x80800001, neg0),           # result flushed, sign kept
        (OP_ADD, sub, one, one),                          # subnormal input is 0
        (OP_ADD, one, f32(2.0 ** -24), one),              # tie to even, down
        (OP_ADD, f32(1.0 + 2.0 ** -23), f32(2.0 ** -24), f32(1.0 + 2.0 ** -22)),
        (OP_MUL, one, two >> 0, two),                     # b is bf16 in b[31:16]
        (OP_MUL, f32(2.0 ** -100), f32(2.0 ** -27), 0),   # below 2^-126: +0
        (OP_MUL, f32(2.0 ** 100), f32(2.0 ** 40), F32_MAX),
        (OP_MUL, ninf, one, 0x80000000 | F32_MAX),
        (OP_MUL, nsub, one, neg0),
        (OP_F2BF, 0x3F808000, 0, 0x3F800000),             # tie, even stays
        (OP_F2BF, 0x3F818000, 0, 0x3F820000),             # tie, odd rounds up
        (OP_F2BF, 0x3F808001, 0, 0x3F810000),
        (OP_F2BF, F32_MAX, 0, 0x7F7F0000),                # saturates in bf16
        (OP_F2BF, neg0, 0, neg0),
        (OP_I2F, 0x80000000, 0, f32(-2.0 ** 31)),         # INT32_MIN
        (OP_I2F, 16777217, 0, f32(16777216.0)),           # tie to even
        (OP_I2F, 16777219, 0, f32(16777220.0)),
        (OP_I2F, 0, 0, 0),
        (OP_F2I8, f32(2.5), 0, 2),                        # ties to even
        (OP_F2I8, f32(-3.5), 0, 0xFFFFFFFC),
        (OP_F2I8, f32(0.5), 0, 0),
        (OP_F2I8, f32(126.6), 0x02, 127),                 # 127 + 2 saturates
        (OP_F2I8, f32(-1e30), 0x7F, 0xFFFFFF80),
        (OP_F2I8, f32(100.0), 0x80, 0xFFFFFFE4),          # zp = -128: -28
        (OP_MAX, neg0, 0, neg0),                          # equal: keep a
        (OP_MAX, f32(-2.0), f32(-1.0), f32(-1.0)),
        (OP_MAX, pinf, one, F32_MAX),
        (OP_MAX, sub, nsub, 0),                           # +0 vs -0: keep a
        (6, one, one, 0),
        (7, one, one, 0),
    ]
    jobs = [(op, a, b) for op, a, b, _ in literal]
    results = await run_ops(dut, jobs)
    assert_eq(len(results), len(jobs), "number of results")
    for (op, a, b, want), got in zip(literal, results):
        model = expected(op, a, b)
        assert_eq(model, want, f"model: {OP_NAMES[op]} a={a:08x} b={b:08x}")
        assert_eq(got, want, f"RTL: {OP_NAMES[op]} a={a:08x} b={b:08x}")


# ---------------------------------------------------------------------------
# Randomised tests
# ---------------------------------------------------------------------------
async def random_op(dut, op: int) -> None:
    await bring_up(dut)
    rng = RandomStream(f"tfa_fp.{OP_NAMES[op]}")
    dut._log.info("%s, %d operations, %r", OP_NAMES[op], RANDOM_PER_OP, rng)
    ops = [(op, *GENERATORS[op](rng)) for _ in range(RANDOM_PER_OP)]
    await check_ops(dut, ops)


@cocotb.test()
async def test_random_add(dut) -> None:
    """Randomised: ADD, alignment and cancellation biased."""
    await random_op(dut, OP_ADD)


@cocotb.test()
async def test_random_mul(dut) -> None:
    """Randomised: MUL, products at the range boundaries."""
    await random_op(dut, OP_MUL)


@cocotb.test()
async def test_random_f2bf(dut) -> None:
    """Randomised: F2BF, tie patterns in the discarded half."""
    await random_op(dut, OP_F2BF)


@cocotb.test()
async def test_random_i2f(dut) -> None:
    """Randomised: I2F, powers of two and ties at 24 bits."""
    await random_op(dut, OP_I2F)


@cocotb.test()
async def test_random_f2i8(dut) -> None:
    """Randomised: F2I8, halves and quarters, every zero point."""
    await random_op(dut, OP_F2I8)


@cocotb.test()
async def test_random_max(dut) -> None:
    """Randomised: MAX, equal, negated and adjacent operands."""
    await random_op(dut, OP_MAX)


@cocotb.test()
async def test_mixed_stream(dut) -> None:
    """Regression: a random operation every cycle, with idle gaps."""
    await bring_up(dut)
    rng = RandomStream("tfa_fp.mixed")
    dut._log.info("mixed stream, %d operations, %r", MIXED_OPS, rng)
    ops: list[tuple[int, int, int] | None] = []
    for _ in range(MIXED_OPS):
        if rng.boolean(0.1):
            ops.append(None)
            continue
        op = rng.between(0, 7)
        a, b = GENERATORS[op](rng) if op in GENERATORS else (rng.uint(32), rng.uint(32))
        ops.append((op, a, b))
    await check_ops(dut, ops)
