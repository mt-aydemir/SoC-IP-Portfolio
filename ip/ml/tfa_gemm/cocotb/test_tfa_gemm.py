"""Cocotb regression for tfa_gemm.

Every command runs on the RTL and on the golden model's command executor
(``tfaref.Machine``); both start from the same random memories, and after
each command ASPM, WSPM, VSPM and the accumulator buffer must be identical.
The testbench is the block's memory: one-cycle reads, and the DRAINQ output
routed to ASPM or WSPM by the command's region as the top level will.

Runs at the RTL's ARRAY_N (16, or 8 with --param ARRAY_N=8).

Coverage
    directed    an identity tile; a K > N reduction accumulated over tiles;
                accumulation wrapping at 2^31; DRAINQ with a unit scale, with
                ReLU, with shifts of 0, 57, 58 and 63, and transposed over
                several blocks; DRAINF with an exact scale and with a scale
                that bf16 must round
    randomised  random legal GEMM / DRAINQ / DRAINF sequences, random
                parameters, counts, addresses and flags
"""
from __future__ import annotations

import struct

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe, get_param

CLK_PERIOD_NS = 5.0
N = get_param("ARRAY_N", 16)
RANDOM_COMMANDS = 60


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def param_row(bias: int, mult: int, shift: int, zp: int, lo: int, hi: int) -> bytes:
    return (struct.pack("<i", bias) + (mult & 0xFFFFFF).to_bytes(3, "little") + b"\0"
            + bytes([shift & 0x3F, zp & 0xFF, lo & 0xFF, hi & 0xFF]) + b"\0" * 4)


class Bench:
    def __init__(self, dut, rng: RandomStream) -> None:
        self.dut = dut
        self.rng = rng
        self.m = tfaref.Machine(N)
        self.mem = {}
        for r in (tfaref.ASPM, tfaref.WSPM, tfaref.VSPM, tfaref.PARAM):
            view = self.m.region(r)
            buf = bytearray(rng.uint(8) for _ in range(len(view)))
            view[:] = buf
            self.mem[r] = buf
        acc = self.m.acc()
        self.acc = bytearray(rng.uint(8) for _ in range(len(acc)))
        acc[:] = self.acc
        self.region = tfaref.ASPM
        self.acc_rows = len(self.acc) // (4 * N)

    def set_params(self, row: int, rows: list[bytes]) -> None:
        blob = b"".join(rows)
        self.mem[tfaref.PARAM][16 * row:16 * row + len(blob)] = blob
        self.m.region(tfaref.PARAM)[16 * row:16 * row + len(blob)] = blob

    async def serve(self) -> None:
        d = self.dut
        rb = N            # bytes in an ASPM/WSPM row
        while True:
            await ReadOnly()
            reads = [(int(d.wsp_rd_en.value), int(d.wsp_rd_addr.value)),
                     (int(d.asp_rd_en.value), int(d.asp_rd_addr.value)),
                     (int(d.par_rd_en.value), int(d.par_rd_addr.value)),
                     (int(d.acc_rd_en.value), int(d.acc_rd_addr.value))]
            writes = [(int(d.acc_wr_en.value), int(d.acc_wr_addr.value), int(d.acc_wr_data.value)),
                      (int(d.q_wr_en.value), int(d.q_wr_addr.value), int(d.q_wr_data.value)),
                      (int(d.v_wr_en.value), int(d.v_wr_addr.value), int(d.v_wr_data.value))]
            await RisingEdge(d.clk)
            en, a, v = writes[0]
            if en:
                self.acc[4 * N * a:4 * N * (a + 1)] = v.to_bytes(4 * N, "little")
            en, a, v = writes[1]
            if en:
                self.mem[self.region][rb * a:rb * (a + 1)] = v.to_bytes(rb, "little")
            en, a, v = writes[2]
            if en:
                self.mem[tfaref.VSPM][16 * a:16 * (a + 1)] = v.to_bytes(16, "little")
            (we, wa), (ae, aa), (pe, pa), (ce, ca) = reads
            if we:
                d.wsp_rd_data.value = int.from_bytes(self.mem[tfaref.WSPM][rb * wa:rb * (wa + 1)], "little")
            if ae:
                d.asp_rd_data.value = int.from_bytes(self.mem[tfaref.ASPM][rb * aa:rb * (aa + 1)], "little")
            if pe:
                d.par_rd_data.value = int.from_bytes(self.mem[tfaref.PARAM][16 * pa:16 * (pa + 1)], "little")
            if ce:
                d.acc_rd_data.value = int.from_bytes(self.acc[4 * N * ca:4 * N * (ca + 1)], "little")

    async def run(self, cmd: bytes) -> None:
        err = self.m.exec(cmd)
        assert_eq(err, 0, f"model rejected {cmd.hex()}")
        w = int.from_bytes(cmd, "little")

        def f(lo: int, width: int) -> int:
            return (w >> lo) & ((1 << width) - 1)

        d = self.dut
        op = f(0, 8)
        fields = dict(op=op, w_row=0, a_row=0, acc_row=0, count=f(64, 16), accumulate=0,
                      dst_row=0, p_row=0, transpose=0, relu=0, scale=0)
        if op == 0x20:
            fields.update(w_row=f(16, 16), a_row=f(32, 16), acc_row=f(48, 16), accumulate=f(80, 1))
        elif op == 0x30:
            fields.update(acc_row=f(16, 16), dst_row=f(48, 16), p_row=f(80, 16),
                          transpose=f(96, 1), relu=f(97, 1))
            self.region = f(32, 3)
        else:
            fields.update(acc_row=f(16, 16), dst_row=f(48, 16), scale=f(96, 32))
        await RisingEdge(d.clk)
        while not int(d.cmd_ready.value):
            await RisingEdge(d.clk)
        d.cmd_valid.value = 1
        for k, v in fields.items():
            getattr(d, f"cmd_{k}").value = v
        await RisingEdge(d.clk)
        d.cmd_valid.value = 0
        for _ in range(200000):
            await RisingEdge(d.clk)
            await ReadOnly()
            if int(d.done.value):
                break
        else:
            raise AssertionError(f"{cmd.hex()} never completed")
        await RisingEdge(d.clk)
        self.compare(cmd)

    def compare(self, cmd: bytes) -> None:
        for r, name in ((tfaref.ASPM, "ASPM"), (tfaref.WSPM, "WSPM"), (tfaref.VSPM, "VSPM")):
            mv = bytes(self.m.region(r))
            if mv != bytes(self.mem[r]):
                i = next(k for k in range(len(mv)) if mv[k] != self.mem[r][k])
                raise AssertionError(f"{name} differs after {cmd.hex()} at byte {i}: "
                                     f"RTL {self.mem[r][i]:02x} model {mv[i]:02x}")
        ma = bytes(self.m.acc())
        if ma != bytes(self.acc):
            i = next(k for k in range(len(ma)) if ma[k] != self.acc[k]) // 4
            got = struct.unpack_from("<i", self.acc, 4 * i)[0]
            want = struct.unpack_from("<i", ma, 4 * i)[0]
            raise AssertionError(f"ACC differs after {cmd.hex()}: row {i // N} col {i % N}: "
                                 f"RTL {got} model {want}")


async def bring_up(dut, name: str) -> Bench:
    dut._log.info("tfa_gemm: %s", describe())
    clock = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    for sig in ("cmd_valid", "cmd_op", "cmd_w_row", "cmd_a_row", "cmd_acc_row", "cmd_count",
                "cmd_accumulate", "cmd_dst_row", "cmd_p_row", "cmd_transpose", "cmd_relu",
                "cmd_scale", "wsp_rd_data", "asp_rd_data", "par_rd_data", "acc_rd_data"):
        getattr(dut, sig).value = 0
    rng = RandomStream(name)
    dut._log.info("ARRAY_N=%d %r", N, rng)
    bench = Bench(dut, rng)
    await clock.reset()
    cocotb.start_soon(bench.serve())
    return bench


def legal_params(rng: RandomStream, shift: int | None = None) -> list[bytes]:
    rows = []
    for _ in range(N):
        zp = rng.between(-20, 20)
        lo = rng.between(-128, zp)
        hi = rng.between(max(zp, lo), 127)
        sh = shift if shift is not None else rng.choice(
            [rng.between(0, 30), rng.between(14, 24), rng.between(0, 63)])
        rows.append(param_row(rng.between(-30000, 30000), rng.uint(24), sh, zp, lo, hi))
    return rows


# ---------------------------------------------------------------------------
# Directed
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_identity_and_accumulate(dut) -> None:
    """Directed: identity tile, then a K = 3N product accumulated over tiles."""
    b = await bring_up(dut, "tfa_gemm.identity")
    ident = bytearray(N * N)
    for k in range(N):
        ident[k * N + k] = 1
    b.mem[tfaref.WSPM][0:N * N] = ident
    b.m.region(tfaref.WSPM)[0:N * N] = ident
    await b.run(tfaref.cmd_gemm(0, 0, 0, 5))
    await b.run(tfaref.cmd_gemm(N, 10, 20, 3 * N))
    await b.run(tfaref.cmd_gemm(2 * N, 10 + 3 * N, 20, 3 * N, accumulate=True))
    await b.run(tfaref.cmd_gemm(3 * N, 10 + 6 * N, 20, 3 * N, accumulate=True))


@cocotb.test()
async def test_accumulate_wraps(dut) -> None:
    """Directed: accumulation wraps at 2^31 like int32."""
    b = await bring_up(dut, "tfa_gemm.wrap")
    big = struct.pack("<i", 2 ** 31 - 100) * N
    for row in range(4):
        b.acc[4 * N * row:4 * N * (row + 1)] = big
        b.m.acc()[4 * N * row:4 * N * (row + 1)] = big
    w = bytes([127] * (N * N))
    a = bytes([127] * (4 * N))
    b.mem[tfaref.WSPM][0:N * N] = w
    b.m.region(tfaref.WSPM)[0:N * N] = w
    b.mem[tfaref.ASPM][0:4 * N] = a
    b.m.region(tfaref.ASPM)[0:4 * N] = a
    await b.run(tfaref.cmd_gemm(0, 0, 0, 4, accumulate=True))


@cocotb.test()
async def test_drainq(dut) -> None:
    """Directed: DRAINQ plain, ReLU, extreme shifts, and transposed blocks."""
    b = await bring_up(dut, "tfa_gemm.drainq")
    unit = [param_row(0, 1 << 20, 20, 0, -128, 127)] * N
    b.set_params(0, unit)
    await b.run(tfaref.cmd_drainq(0, tfaref.ASPM, 100, 12, 0))
    await b.run(tfaref.cmd_drainq(0, tfaref.WSPM, 200, 12, 0, relu=True))
    for sh in (0, 57, 58, 63):
        b.set_params(N, legal_params(b.rng, sh))
        await b.run(tfaref.cmd_drainq(0, tfaref.ASPM, 300, 9, N))
    b.set_params(2 * N, legal_params(b.rng))
    await b.run(tfaref.cmd_drainq(5, tfaref.WSPM, 40, 3 * N, 2 * N, transpose=True))
    await b.run(tfaref.cmd_drainq(5, tfaref.ASPM, 40, N, 2 * N, transpose=True, relu=True))


@cocotb.test()
async def test_drainf(dut) -> None:
    """Directed: DRAINF with an exact scale and with one bf16 must round."""
    b = await bring_up(dut, "tfa_gemm.drainf")
    await b.run(tfaref.cmd_drainf(0, 0, 10, f32(2.0 ** -7)))
    await b.run(tfaref.cmd_drainf(3, 50, 17, f32(0.0123456)))
    await b.run(tfaref.cmd_drainf(9, 300, 1, 0x7F800000))       # Inf scale -> max


# ---------------------------------------------------------------------------
# Randomised
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_random(dut) -> None:
    """Randomised: legal GEMM / DRAINQ / DRAINF sequences."""
    b = await bring_up(dut, "tfa_gemm.random")
    rng = b.rng
    rows8 = len(b.mem[tfaref.ASPM]) // N
    vrows = len(b.mem[tfaref.VSPM]) // 16
    prows = len(b.mem[tfaref.PARAM]) // 16
    for _ in range(RANDOM_COMMANDS):
        kind = rng.choice(["gemm", "gemm", "drainq", "drainf"])
        if kind == "gemm":
            count = rng.between(1, 3 * N)
            cmd = tfaref.cmd_gemm(rng.between(0, rows8 - N), rng.between(0, rows8 - count),
                                  rng.between(0, b.acc_rows - count), count,
                                  accumulate=rng.boolean())
        elif kind == "drainq":
            transpose = rng.boolean(0.3)
            count = N * rng.between(1, 3) if transpose else rng.between(1, 3 * N)
            p_row = rng.between(0, prows - N)
            b.set_params(p_row, legal_params(rng))
            cmd = tfaref.cmd_drainq(rng.between(0, b.acc_rows - count),
                                    rng.choice([tfaref.ASPM, tfaref.WSPM]),
                                    rng.between(0, rows8 - count), count, p_row,
                                    transpose=transpose, relu=rng.boolean(0.3))
        else:
            count = rng.between(1, 2 * N)
            scale = f32(rng.between(1, 100000) / 1e7) if rng.boolean(0.8) else rng.uint(32)
            cmd = tfaref.cmd_drainf(rng.between(0, b.acc_rows - count),
                                    rng.between(0, vrows - count * (N // 8)), count, scale)
        await b.run(cmd)
