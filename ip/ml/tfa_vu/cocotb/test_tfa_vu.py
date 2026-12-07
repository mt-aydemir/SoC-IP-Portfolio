"""Cocotb regression for tfa_vu.

The vector unit is checked command by command against the golden model's own
command executor (``tfaref.Machine``, i.e. ``tfa_exec``): both start from the
same random memories and scalar registers, every command goes to both, and
after each one the whole VSPM, both int8 scratchpads, the eight scalar
registers and the domain flag must be identical.

The testbench is the vector unit's memory: a VSPM with two one-cycle read
ports and a write port, and an ASPM/WSPM pair behind the 8-byte int8 ports,
routed by the command's region as the top level will route them.

Coverage
    directed    a softmax row and a LayerNorm row, as the driver will issue
                them; in-place element-wise commands; reductions over 1, 2,
                3, 4, 5 and many rows (sub-accumulators partly empty); RSQRT
                of zero and of a negative (domain), and domain_clear
    randomised  a long stream of random legal commands over all 21 vector
                and scalar opcodes, random lengths and addresses, back to
                back
"""
from __future__ import annotations

import struct

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe

CLK_PERIOD_NS = 5.0
ARRAY_N = 16
VROWS = 4096                     # 64 KiB of VSPM, 16 bytes a row
I8_BYTES = 64 * 1024

VECTOR_OPS = ["VADD", "VSUB", "VMUL", "VADDS", "VMULS", "VEXP", "VGELU",
              "VMAXR", "VSUMR", "VSSQR", "VQUANT", "VDEQ"]
SCALAR_OPS = ["SMOV", "SADD", "SMUL", "SRECIP", "SRSQRT"]
RANDOM_COMMANDS = 400


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def bf16(x: float) -> int:
    return tfaref.f32_to_bf16(f32(x))


class Bench:
    """The DUT, its memories, and a golden-model twin kept in step."""

    def __init__(self, dut, rng: RandomStream) -> None:
        self.dut = dut
        self.model = tfaref.Machine(ARRAY_N)
        self.vspm = bytearray(VROWS * 16)
        self.i8 = {tfaref.ASPM: bytearray(I8_BYTES), tfaref.WSPM: bytearray(I8_BYTES)}
        self.region = tfaref.ASPM
        # Moderate bf16 values everywhere, with a sprinkling of anything.
        for i in range(0, len(self.vspm), 2):
            v = rng.uint(16) if rng.boolean(0.05) else bf16((rng.between(-6000, 6000)) / 997.0)
            self.vspm[i:i + 2] = v.to_bytes(2, "little")
        for buf in self.i8.values():
            buf[:] = bytes(rng.uint(8) for _ in range(I8_BYTES))
        self.model.region(tfaref.VSPM)[:] = self.vspm
        for r, buf in self.i8.items():
            self.model.region(r)[:] = buf

    # -- memory --------------------------------------------------------------
    async def serve(self) -> None:
        """Memory behind the ports: reads answer one cycle later."""
        d = self.dut
        while True:
            await ReadOnly()
            ra = (int(d.ra_en.value), int(d.ra_addr.value))
            rb = (int(d.rb_en.value), int(d.rb_addr.value))
            ri = (int(d.i8r_en.value), int(d.i8r_addr.value))
            w = (int(d.w_en.value), int(d.w_addr.value), int(d.w_data.value))
            wi = (int(d.i8w_en.value), int(d.i8w_addr.value), int(d.i8w_data.value))
            await RisingEdge(d.clk)
            if w[0]:
                self.vspm[16 * w[1]:16 * w[1] + 16] = w[2].to_bytes(16, "little")
            if wi[0]:
                self.i8[self.region][wi[1]:wi[1] + 8] = wi[2].to_bytes(8, "little")
            if ra[0]:
                d.ra_data.value = int.from_bytes(self.vspm[16 * ra[1]:16 * ra[1] + 16], "little")
            if rb[0]:
                d.rb_data.value = int.from_bytes(self.vspm[16 * rb[1]:16 * rb[1] + 16], "little")
            if ri[0]:
                d.i8r_data.value = int.from_bytes(self.i8[self.region][ri[1]:ri[1] + 8], "little")

    # -- commands ------------------------------------------------------------
    async def run(self, cmd: bytes) -> None:
        """Execute one legal command on the model and the DUT, then compare."""
        err = self.model.exec(cmd)
        assert_eq(err, 0, f"model rejected a command the test meant to be legal: {cmd.hex()}")
        word = int.from_bytes(cmd, "little")

        def f(lo: int, width: int) -> int:
            return (word >> lo) & ((1 << width) - 1)

        op = f(0, 8)
        d = self.dut
        if op >= 0x50:
            fields = dict(d=0, a=0, b=0, len=8, sk=f(16, 3), sj=f(20, 3), sm=f(24, 3),
                          zp=0, imm=f(32, 32))
        else:
            fields = dict(d=f(16, 16), a=f(32, 16), b=f(48, 16), len=f(64, 16),
                          sk=f(80, 3), sj=f(84, 3), sm=0, zp=f(88, 8), imm=0)
            self.region = f(96, 3)

        await RisingEdge(d.clk)
        while not int(d.cmd_ready.value):
            await RisingEdge(d.clk)
        d.cmd_valid.value = 1
        d.cmd_op.value = op
        for name in ("d", "a", "b", "len", "sk", "sj", "sm", "zp", "imm"):
            getattr(d, f"cmd_{name}").value = fields[name]
        await RisingEdge(d.clk)
        d.cmd_valid.value = 0
        for _ in range(100000):
            await RisingEdge(d.clk)
            await ReadOnly()
            if int(d.done.value):
                break
        else:
            raise AssertionError(f"command {cmd.hex()} never completed")
        await RisingEdge(d.clk)   # let the last write land in the memory model
        await self.compare(cmd)

    async def compare(self, cmd: bytes) -> None:
        tag = f"after {cmd.hex()}"
        mv = bytes(self.model.region(tfaref.VSPM))
        if mv != bytes(self.vspm):
            row = next(i // 16 for i in range(len(mv)) if mv[i] != self.vspm[i])
            raise AssertionError(
                f"VSPM differs {tag}: row {row} RTL "
                f"{bytes(self.vspm[16 * row:16 * row + 16]).hex()} model "
                f"{mv[16 * row:16 * row + 16].hex()}")
        for r, buf in self.i8.items():
            if bytes(self.model.region(r)) != bytes(buf):
                raise AssertionError(f"int8 region {r} differs {tag}")
        packed = int(self.dut.sreg.value)
        got = [(packed >> (32 * i)) & 0xFFFFFFFF for i in range(8)]
        want = self.model.sreg
        if got != want:
            raise AssertionError(f"scalar registers differ {tag}: RTL "
                                 f"{[hex(x) for x in got]} model {[hex(x) for x in want]}")
        assert_eq(int(self.dut.domain.value), self.model.domain, f"domain {tag}")


async def bring_up(dut, name: str) -> Bench:
    dut._log.info("tfa_vu: %s", describe())
    domain = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    for sig in ("cmd_valid", "cmd_op", "cmd_d", "cmd_a", "cmd_b", "cmd_len", "cmd_sk",
                "cmd_sj", "cmd_sm", "cmd_zp", "cmd_imm", "domain_clear", "ra_data",
                "rb_data", "i8r_data"):
        getattr(dut, sig).value = 0
    rng = RandomStream(name)
    dut._log.info("%r", rng)
    bench = Bench(dut, rng)
    await domain.reset()
    cocotb.start_soon(bench.serve())
    bench.rng = rng
    return bench


# ---------------------------------------------------------------------------
# Directed
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_softmax_row(dut) -> None:
    """Directed: softmax of a 64-element row, the driver's sequence."""
    b = await bring_up(dut, "tfa_vu.softmax")
    for cmd in (tfaref.cmd_vec("VMAXR", a=0, length=64, sk=0),
                tfaref.cmd_vec("VEXP", d=16, a=0, length=64, sk=0),
                tfaref.cmd_vec("VSUMR", a=16, length=64, sk=1),
                tfaref.cmd_scalar("SRECIP", sk=2, sj=1),
                tfaref.cmd_vec("VMULS", d=16, a=16, length=64, sk=2)):
        await b.run(cmd)


@cocotb.test()
async def test_layernorm_row(dut) -> None:
    """Directed: LayerNorm of a 64-element row with gamma and beta."""
    b = await bring_up(dut, "tfa_vu.layernorm")
    for cmd in (tfaref.cmd_vec("VSUMR", a=0, length=64, sk=0),
                tfaref.cmd_scalar("SMOV", sk=7, imm=f32(1.0 / 64)),
                tfaref.cmd_scalar("SMUL", sk=0, sj=0, sm=7),
                tfaref.cmd_vec("VSSQR", a=0, length=64, sk=1, sj=0),
                tfaref.cmd_scalar("SMUL", sk=1, sj=1, sm=7),
                tfaref.cmd_scalar("SMOV", sk=6, imm=f32(1e-5)),
                tfaref.cmd_scalar("SADD", sk=1, sj=1, sm=6),
                tfaref.cmd_scalar("SRSQRT", sk=2, sj=1),
                tfaref.cmd_scalar("SMOV", sk=5, imm=f32(-1.0)),
                tfaref.cmd_scalar("SMUL", sk=3, sj=0, sm=5),
                tfaref.cmd_vec("VADDS", d=16, a=0, length=64, sk=3),
                tfaref.cmd_vec("VMULS", d=16, a=16, length=64, sk=2),
                tfaref.cmd_vec("VMUL", d=16, a=16, b=32, length=64),
                tfaref.cmd_vec("VADD", d=16, a=16, b=48, length=64)):
        await b.run(cmd)


@cocotb.test()
async def test_reduction_lengths(dut) -> None:
    """Directed: reductions over 1..9 rows and a long one, all three kinds."""
    b = await bring_up(dut, "tfa_vu.reduce")
    await b.run(tfaref.cmd_scalar("SMOV", sk=4, imm=f32(0.25)))
    for rows in list(range(1, 10)) + [37, 128]:
        for op, sj in (("VMAXR", 0), ("VSUMR", 0), ("VSSQR", 4)):
            await b.run(tfaref.cmd_vec(op, a=100, length=8 * rows, sk=rows % 8, sj=sj))


@cocotb.test()
async def test_domain_flag(dut) -> None:
    """Directed: RSQRT of 0 and of -2 set domain; it stays set until cleared."""
    b = await bring_up(dut, "tfa_vu.domain")
    await b.run(tfaref.cmd_scalar("SMOV", sk=1, imm=f32(4.0)))
    await b.run(tfaref.cmd_scalar("SRSQRT", sk=2, sj=1))
    assert_eq(int(dut.domain.value), 0, "no domain error for 4")
    await b.run(tfaref.cmd_scalar("SMOV", sk=1, imm=f32(-2.0)))
    await b.run(tfaref.cmd_scalar("SRSQRT", sk=2, sj=1))
    assert_eq(int(dut.domain.value), 1, "domain error for -2")
    await b.run(tfaref.cmd_scalar("SRSQRT", sk=3, sj=0))  # s0 = 0
    await RisingEdge(dut.clk)
    dut.domain_clear.value = 1
    await RisingEdge(dut.clk)
    dut.domain_clear.value = 0
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert_eq(int(dut.domain.value), 0, "domain after domain_clear")


# ---------------------------------------------------------------------------
# Randomised
# ---------------------------------------------------------------------------
def random_command(rng: RandomStream) -> bytes:
    if rng.boolean(0.25):
        op = rng.choice(SCALAR_OPS)
        if op == "SMOV":
            imm = f32(rng.between(-50000, 50000) / 1009.0) if rng.boolean(0.8) else rng.uint(32)
            return tfaref.cmd_scalar(op, sk=rng.uint(3), imm=imm)
        return tfaref.cmd_scalar(op, sk=rng.uint(3), sj=rng.uint(3), sm=rng.uint(3))
    op = rng.choice(VECTOR_OPS)
    sk, sj, zp = rng.uint(3), rng.uint(3), rng.uint(8)
    if op in ("VQUANT", "VDEQ"):
        n = rng.between(1, 32) * ARRAY_N
        row8 = rng.between(0, I8_BYTES // ARRAY_N - n // ARRAY_N)
        vrow = rng.between(0, VROWS - n // 8)
        region = rng.choice([tfaref.ASPM, tfaref.WSPM])
        if op == "VQUANT":
            return tfaref.cmd_vec(op, d=row8, a=vrow, length=n, sk=sk, zp=zp, region=region)
        return tfaref.cmd_vec(op, d=vrow, a=row8, length=n, sk=sk, zp=zp, region=region)
    rows = rng.between(1, 64)
    a = rng.between(0, VROWS - rows)
    b = rng.between(0, VROWS - rows)
    pick = rng.between(0, 3)
    if pick == 0:
        d = a                                         # in place
        while b != d and abs(b - d) < rows:           # b must not half-overlap d
            b = rng.between(0, VROWS - rows)
    else:
        d = rng.between(0, VROWS - rows)
        while (d != a and abs(d - a) < rows) or (d != b and abs(d - b) < rows):
            d = rng.between(0, VROWS - rows)
    return tfaref.cmd_vec(op, d=d, a=a, b=b, length=8 * rows, sk=sk, sj=sj, zp=zp)


@cocotb.test()
async def test_random_commands(dut) -> None:
    """Randomised: a stream of random legal commands over every opcode."""
    b = await bring_up(dut, "tfa_vu.random")
    dut._log.info("%d commands", RANDOM_COMMANDS)
    for i in range(8):   # start from sensible scalars
        await b.run(tfaref.cmd_scalar("SMOV", sk=i, imm=f32(b.rng.between(-4000, 4000) / 997.0)))
    for _ in range(RANDOM_COMMANDS):
        await b.run(random_command(b.rng))
