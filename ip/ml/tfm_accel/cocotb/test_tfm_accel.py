"""System regression for tfm_accel.

The accelerator runs whole command streams from a ring in DRAM, exactly as a
driver would use it: commands are written to the ring, TAIL is written over
AXI4-Lite, and the testbench waits until the machine is idle. The golden
model (``tfaref.System``) receives the same DRAM and the same register
writes; its TAIL write runs the ring at once. After every batch the
registers (STATUS, IRQ_STAT, HEAD, ERR_INFO, SREG0..7), the interrupt line
and all of DRAM must match. At the end of each test every local memory is
stored to DRAM and compared too, so a wrong scratchpad write is caught even
if no later command reads it.

The DRAM side is an AXI4 memory with random READY and response latency and
an error window that answers SLVERR, mirrored in the model.

Runs at ARRAY_N = 8 with the model's small configuration (8 KiB
scratchpads, 64 ACC and PARAM rows); ARRAY_N = 16 uses the default one.

Coverage
    layer       one attention head end to end: Q, K, V projections tiled over
                K = 2N with accumulation, K transposed into WSPM, the scores,
                softmax (VMAXR, VEXP, VSUMR, SRECIP, VMULS), requantised
                probabilities, P x V, LayerNorm statistics, results stored
                with a stride; IRQ bits; HALT and resume
    errors      every error code: reserved bits, opcode, range, length,
                overlap, ring fetch, LOAD and STORE responses, alignment;
                recovery by SOFT_RESET; ENABLE off and on
    random      long random streams of legal commands with ring wrap-around,
                and occasional illegal commands
"""
from __future__ import annotations

import struct

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe, get_param

CLK_PERIOD_NS = 5.0
N = get_param("ARRAY_N", 8)
SMALL = N == 8
SPM_BYTES = (8 if SMALL else 64) * 1024
ACC_ROWS = 64 if SMALL else 256
PARAM_ROWS = 64 if SMALL else 256
SPM_ROWS = SPM_BYTES // N               # int8 rows of ASPM / WSPM
VSPM_ROWS = SPM_BYTES // 16
DRAM_BYTES = 1 << 20
RING = 0x0000                           # command ring
DATA = 0x10000                          # tensors
DUMP = 0x80000                          # end-of-test memory dump
RING_LOG2 = 5
RANDOM_BATCHES = 12

ASPM, WSPM, VSPM, PARAM = tfaref.ASPM, tfaref.WSPM, tfaref.VSPM, tfaref.PARAM
CTRL, STATUS, IRQ_EN, IRQ_STAT = 0x010, 0x014, 0x018, 0x01C
BASE_LO, BASE_HI, SIZE, TAIL, HEAD, ERR_INFO = 0x020, 0x024, 0x028, 0x02C, 0x030, 0x034


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def bf16_bytes(rng: RandomStream, count: int, scale: float = 4.0) -> bytes:
    out = bytearray()
    for _ in range(count):
        x = (rng.uint(16) / 65536.0 - 0.5) * 2.0 * scale
        out += (f32(x) >> 16).to_bytes(2, "little")
    return bytes(out)


def param_row(rng: RandomStream) -> bytes:
    bias = rng.between(-5000, 5000)
    mult = rng.between(1 << 20, (1 << 24) - 1)
    shift = rng.choice([20, 24, 28, 31, 35, 58, 63])
    zp = rng.between(-20, 20)
    return (struct.pack("<i", bias) + mult.to_bytes(3, "little") + b"\0"
            + bytes([shift, zp & 0xFF, 0x80, 0x7F]) + bytes(4))


class Bench:
    def __init__(self, dut, rng: RandomStream) -> None:
        self.dut = dut
        self.rng = rng
        self.model = tfaref.System(N, DRAM_BYTES)
        self.dram = bytearray(DRAM_BYTES)
        self.err_lo = self.err_hi = 0
        self.tail = 0
        self.size_log2 = RING_LOG2

    # -- DRAM ------------------------------------------------------------------
    def poke(self, addr: int, data: bytes) -> None:
        self.dram[addr:addr + len(data)] = data
        self.model.dram[addr:addr + len(data)] = data

    def error_window(self, lo: int = 0, hi: int = 0) -> None:
        self.err_lo, self.err_hi = lo, hi
        self.model.error_window(lo, hi)

    def faulty(self, addr: int) -> bool:
        return self.err_lo <= addr < self.err_hi

    def check_burst(self, addr: int, length: int, size: int, burst: int) -> None:
        assert_eq(burst, 1, "INCR burst")
        assert_eq(size, 4, "16-byte beats")
        assert length <= 16, f"burst of {length} beats"
        assert addr // 4096 == (addr + 16 * length - 1) // 4096, \
            f"burst at {addr:#x} of {length} beats crosses 4 KiB"

    async def read_slave(self) -> None:
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            d.m_axi_arready.value = 1 if self.rng.boolean(0.6) else 0
            await ReadOnly()
            if not (int(d.m_axi_arvalid.value) and int(d.m_axi_arready.value)):
                continue
            addr, length = int(d.m_axi_araddr.value), int(d.m_axi_arlen.value) + 1
            self.check_burst(addr, length, int(d.m_axi_arsize.value),
                             int(d.m_axi_arburst.value))
            await RisingEdge(d.clk)
            d.m_axi_arready.value = 0
            for beat in range(length):
                while self.rng.boolean(0.25):
                    d.m_axi_rvalid.value = 0
                    await RisingEdge(d.clk)
                a = addr + 16 * beat
                d.m_axi_rvalid.value = 1
                d.m_axi_rdata.value = int.from_bytes(self.dram[a:a + 16], "little")
                d.m_axi_rresp.value = 2 if self.faulty(a) else 0
                d.m_axi_rlast.value = int(beat == length - 1)
                while True:
                    await ReadOnly()
                    taken = int(d.m_axi_rready.value)
                    await RisingEdge(d.clk)
                    if taken:
                        break
            d.m_axi_rvalid.value = 0
            d.m_axi_rlast.value = 0

    async def write_slave(self) -> None:
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            d.m_axi_awready.value = 1 if self.rng.boolean(0.6) else 0
            await ReadOnly()
            if not (int(d.m_axi_awvalid.value) and int(d.m_axi_awready.value)):
                continue
            addr, length = int(d.m_axi_awaddr.value), int(d.m_axi_awlen.value) + 1
            self.check_burst(addr, length, int(d.m_axi_awsize.value),
                             int(d.m_axi_awburst.value))
            err = False
            beat = 0
            while beat < length:
                await RisingEdge(d.clk)
                d.m_axi_awready.value = 0
                d.m_axi_wready.value = 1 if self.rng.boolean(0.7) else 0
                await ReadOnly()
                if int(d.m_axi_wvalid.value) and int(d.m_axi_wready.value):
                    assert_eq(int(d.m_axi_wlast.value), int(beat == length - 1), "WLAST")
                    a = addr + 16 * beat
                    if self.faulty(a):
                        err = True
                    else:
                        self.dram[a:a + 16] = int(d.m_axi_wdata.value).to_bytes(16, "little")
                    beat += 1
            await RisingEdge(d.clk)
            d.m_axi_wready.value = 0
            while self.rng.boolean(0.3):
                await RisingEdge(d.clk)
            d.m_axi_bvalid.value = 1
            d.m_axi_bresp.value = 2 if err else 0
            while True:
                await ReadOnly()
                taken = int(d.m_axi_bready.value)
                await RisingEdge(d.clk)
                if taken:
                    break
            d.m_axi_bvalid.value = 0

    # -- registers -------------------------------------------------------------
    async def rtl_write(self, addr: int, data: int) -> None:
        d = self.dut
        await RisingEdge(d.clk)
        d.s_axil_awvalid.value = 1
        d.s_axil_awaddr.value = addr
        d.s_axil_wvalid.value = 1
        d.s_axil_wdata.value = data & 0xFFFFFFFF
        d.s_axil_wstrb.value = 0xF
        aw = w = False
        while not (aw and w):
            await ReadOnly()
            aw_now = int(d.s_axil_awvalid.value) and int(d.s_axil_awready.value)
            w_now = int(d.s_axil_wvalid.value) and int(d.s_axil_wready.value)
            await RisingEdge(d.clk)
            if aw_now:
                aw = True
                d.s_axil_awvalid.value = 0
            if w_now:
                w = True
                d.s_axil_wvalid.value = 0
        d.s_axil_bready.value = 1
        while True:
            await ReadOnly()
            got = int(d.s_axil_bvalid.value)
            await RisingEdge(d.clk)
            if got:
                break
        d.s_axil_bready.value = 0

    async def rtl_read(self, addr: int) -> int:
        d = self.dut
        await RisingEdge(d.clk)
        d.s_axil_arvalid.value = 1
        d.s_axil_araddr.value = addr
        while True:
            await ReadOnly()
            took = int(d.s_axil_arready.value)
            await RisingEdge(d.clk)
            if took:
                break
        d.s_axil_arvalid.value = 0
        d.s_axil_rready.value = 1
        while True:
            await ReadOnly()
            got = int(d.s_axil_rvalid.value)
            data = int(d.s_axil_rdata.value) if got else 0
            await RisingEdge(d.clk)
            if got:
                break
        d.s_axil_rready.value = 0
        return data

    async def write(self, addr: int, data: int) -> None:
        """A register write to both machines."""
        await self.rtl_write(addr, data)
        self.model.csr_write(addr, data)

    async def idle(self) -> None:
        for _ in range(20000):
            if not (await self.rtl_read(STATUS)) & 1:
                return
            for _ in range(20):
                await RisingEdge(self.dut.clk)
        raise AssertionError("accelerator never went idle")

    async def compare(self, what: str) -> None:
        for name, off in (("STATUS", STATUS), ("IRQ_STAT", IRQ_STAT), ("HEAD", HEAD),
                          ("TAIL", TAIL), ("ERR_INFO", ERR_INFO)):
            assert_eq(await self.rtl_read(off), self.model.csr_read(off), f"{what}: {name}")
        for i in range(8):
            assert_eq(await self.rtl_read(0x080 + 4 * i), self.model.csr_read(0x080 + 4 * i),
                      f"{what}: SREG{i}")
        await ReadOnly()
        assert_eq(int(self.dut.irq.value), self.model.irq, f"{what}: irq")
        if self.dram != bytes(self.model.dram):
            first = next(i for i in range(DRAM_BYTES) if self.dram[i] != self.model.dram[i])
            raise AssertionError(f"{what}: DRAM differs first at {first:#x}")

    # -- commands --------------------------------------------------------------
    async def run(self, cmds: list[bytes], what: str) -> None:
        """Queue commands (at most a ring's worth), ring the doorbell, wait."""
        size = 1 << self.size_log2
        for i in range(0, len(cmds), size):
            for c in cmds[i:i + size]:
                slot = self.tail & (size - 1)
                self.poke(RING + 16 * slot, c)
                self.tail = (self.tail + 1) & (2 * size - 1)
            await self.write(TAIL, self.tail)
            await self.idle()
            await self.compare(what)

    async def recover(self) -> None:
        """SOFT_RESET with ENABLE kept on: ring indices back to zero."""
        await self.write(CTRL, 3)
        self.tail = 0
        await self.idle()

    async def dump(self, what: str) -> None:
        """Store every local memory to DRAM and compare."""
        rows16 = SPM_BYTES // 16
        cmds = [tfaref.cmd_dma(True, DUMP + 0x00000, ASPM, 0, rows16),
                tfaref.cmd_dma(True, DUMP + 0x10000, WSPM, 0, rows16),
                tfaref.cmd_dma(True, DUMP + 0x20000, VSPM, 0, VSPM_ROWS),
                tfaref.cmd_dma(True, DUMP + 0x30000, PARAM, 0, PARAM_ROWS)]
        # the accumulators, through DRAINF into VSPM, then stored
        for acc in range(0, ACC_ROWS, VSPM_ROWS // (N // 8)):
            count = min(ACC_ROWS - acc, VSPM_ROWS // (N // 8))
            cmds += [tfaref.cmd_drainf(acc, 0, count, f32(1.0 / 256)),
                     tfaref.cmd_dma(True, DUMP + 0x40000 + acc * 2 * N, VSPM, 0,
                                    count * (N // 8))]
        await self.run(cmds, f"{what}: dump")

    async def fill(self) -> None:
        """Random contents for every local memory, through LOAD."""
        rng = self.rng
        spm = bytes(rng.uint(8) for _ in range(2 * SPM_BYTES))
        vspm = bf16_bytes(rng, SPM_BYTES // 2)
        par = b"".join(param_row(rng) for _ in range(PARAM_ROWS))
        self.poke(DATA, spm + vspm + par)
        rows16 = SPM_BYTES // 16
        await self.run([tfaref.cmd_dma(False, DATA, ASPM, 0, rows16),
                        tfaref.cmd_dma(False, DATA + SPM_BYTES, WSPM, 0, rows16),
                        tfaref.cmd_dma(False, DATA + 2 * SPM_BYTES, VSPM, 0, VSPM_ROWS),
                        tfaref.cmd_dma(False, DATA + 3 * SPM_BYTES, PARAM, 0, PARAM_ROWS),
                        tfaref.cmd_gemm(0, 0, 0, ACC_ROWS)], "fill")


async def bring_up(dut, name: str) -> Bench:
    dut._log.info("tfm_accel: %s", describe())
    clock = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    for sig in ("s_axil_awvalid", "s_axil_awaddr", "s_axil_awprot", "s_axil_wvalid",
                "s_axil_wdata", "s_axil_wstrb", "s_axil_bready", "s_axil_arvalid",
                "s_axil_araddr", "s_axil_arprot", "s_axil_rready",
                "m_axi_arready", "m_axi_rvalid", "m_axi_rdata", "m_axi_rresp", "m_axi_rlast",
                "m_axi_awready", "m_axi_wready", "m_axi_bvalid", "m_axi_bresp"):
        getattr(dut, sig).value = 0
    rng = RandomStream(name)
    dut._log.info("%r", rng)
    b = Bench(dut, rng)
    await clock.reset()
    cocotb.start_soon(b.read_slave())
    cocotb.start_soon(b.write_slave())
    assert_eq(await b.rtl_read(0x000), 0x7FA00100, "ID")
    await b.write(BASE_LO, RING)
    await b.write(BASE_HI, 0)
    await b.write(SIZE, RING_LOG2)
    await b.write(IRQ_EN, 3)
    await b.write(CTRL, 1)
    await b.fill()
    return b


@cocotb.test()
async def test_layer(dut) -> None:
    """One attention head end to end, then HALT and resume."""
    b = await bring_up(dut, "tfm_accel.layer")
    rng = b.rng
    seq = 4 * N                       # tokens
    # x (seq x 2N) stored as two K-tiles of seq x N; Q, K and V weights as two
    # N x N tiles each
    x = bytes(rng.between(-8, 8) & 0xFF for _ in range(seq * 2 * N))
    w = bytes(rng.between(-8, 8) & 0xFF for _ in range(3 * 2 * N * N))
    b.poke(DATA, x + w)
    cmds = [tfaref.cmd_dma(False, DATA, ASPM, 512, seq * 2 * N // 16),
            tfaref.cmd_dma(False, DATA + seq * 2 * N, WSPM, 0, 3 * 2 * N * N // 16)]
    for p in range(3):              # Q, K, V into ACC rows p * seq ..
        for t in range(2):
            cmds.append(tfaref.cmd_gemm((p * 2 + t) * N, 512 + t * seq, (p % 2) * seq, seq,
                                        accumulate=bool(t)))
        if p == 0:                  # Q -> ASPM rows 700..
            cmds.append(tfaref.cmd_drainq(0, ASPM, 700, seq, 0))
        elif p == 1:                # K^T -> WSPM rows 800..
            cmds.append(tfaref.cmd_drainq(seq, WSPM, 800, seq, 8, transpose=True))
        else:                       # V -> WSPM rows 900..
            cmds.append(tfaref.cmd_drainq(0, WSPM, 900, seq, 16, relu=True))
    # scores S = Q K^T for the first N keys -> VSPM via DRAINF with 1/sqrt(d)
    cmds += [tfaref.cmd_gemm(800, 700, 2 * seq % ACC_ROWS, seq),
             tfaref.cmd_drainf(2 * seq % ACC_ROWS, 0, seq, f32(0.125))]
    vrows = seq * (N // 8)
    # softmax over the whole score block (one scalar for simplicity)
    cmds += [tfaref.cmd_vec("VMAXR", a=0, length=8 * vrows, sk=0),
             tfaref.cmd_vec("VEXP", d=0, a=0, length=8 * vrows, sk=0),
             tfaref.cmd_vec("VSUMR", a=0, length=8 * vrows, sk=1),
             tfaref.cmd_scalar("SRECIP", sk=2, sj=1),
             tfaref.cmd_vec("VMULS", d=0, a=0, length=8 * vrows, sk=2),
             tfaref.cmd_scalar("SMOV", sk=3, imm=f32(127.0)),
             tfaref.cmd_vec("VQUANT", d=900, a=0, length=8 * vrows, sk=3, zp=0,
                            region=ASPM),
             tfaref.cmd_gemm(900, 900, 0, seq),
             tfaref.cmd_drainf(0, 200, seq, f32(1.0 / 127)),
             # LayerNorm statistics of the head output
             tfaref.cmd_vec("VSUMR", a=200, length=8 * vrows, sk=4),
             tfaref.cmd_scalar("SMOV", sk=5, imm=f32(1.0 / (8 * vrows))),
             tfaref.cmd_scalar("SMUL", sk=4, sj=4, sm=5),
             tfaref.cmd_vec("VSSQR", a=200, length=8 * vrows, sk=6, sj=4),
             tfaref.cmd_scalar("SMUL", sk=6, sj=6, sm=5),
             tfaref.cmd_scalar("SRSQRT", sk=7, sj=6),
             tfaref.cmd_vec("VADDS", d=300, a=200, length=8 * vrows, sk=4),
             tfaref.cmd_vec("VGELU", d=300, a=300, length=8 * vrows),
             tfaref.cmd_vec("VDEQ", d=400, a=900, length=8 * vrows, sk=2, zp=3,
                            region=ASPM),
             tfaref.cmd_dma(True, DATA + 0x8000, VSPM, 200, vrows, 3, irq=True)]
    half = len(cmds) // 2
    await b.run(cmds[:half], "layer part 1")
    await b.run(cmds[half:], "layer part 2")
    # HALT stops the machine; work queued behind it waits for ENABLE 0 -> 1
    await b.run([tfaref.cmd_ctrl(irq=True), tfaref.cmd_ctrl(halt=True),
                 tfaref.cmd_vec("VADD", d=450, a=300, b=400, length=8 * vrows)], "halt")
    assert_eq((await b.rtl_read(STATUS) >> 1) & 1, 1, "halted")
    await b.write(IRQ_STAT, 3)
    await b.write(CTRL, 0)
    await b.write(CTRL, 1)
    await b.idle()
    await b.compare("resumed")
    await b.dump("layer")


@cocotb.test()
async def test_errors(dut) -> None:
    """Every error code, recovery by SOFT_RESET, ENABLE off and on."""
    b = await bring_up(dut, "tfm_accel.errors")
    bad = [
        ("reserved bits", bytes([0x00, 0x02]) + bytes(14)),
        ("opcode", bytes([0x12]) + bytes(15)),
        ("LOAD to ACC", tfaref.cmd_dma(False, DATA, 4, 0, 1)),
        ("LOAD range", tfaref.cmd_dma(False, DATA, VSPM, VSPM_ROWS - 1, 2)),
        ("LOAD zero rows", tfaref.cmd_dma(False, DATA, VSPM, 0, 0)),
        ("LOAD alignment", tfaref.cmd_dma(False, DATA + 8, VSPM, 0, 1)),
        ("GEMM range", tfaref.cmd_gemm(SPM_ROWS - N + 1, 0, 0, 1)),
        ("GEMM ACC range", tfaref.cmd_gemm(0, 0, ACC_ROWS - 1, 2)),
        ("DRAINQ region", tfaref.cmd_drainq(0, VSPM, 0, 1, 0)),
        ("DRAINQ ragged transpose", tfaref.cmd_drainq(0, ASPM, 0, N + 1, 0, transpose=True)),
        ("DRAINQ PARAM range", tfaref.cmd_drainq(0, ASPM, 0, 1, PARAM_ROWS - N + 1)),
        ("DRAINF range", tfaref.cmd_drainf(0, VSPM_ROWS - 1, 2, f32(1.0))),
        ("vector length", tfaref.cmd_vec("VADD", d=0, a=8, b=16, length=12)),
        ("VQUANT ragged", tfaref.cmd_vec("VQUANT", d=0, a=0, length=N + 8, region=ASPM)
         if N == 16 else tfaref.cmd_vec("VQUANT", d=0, a=0, length=0, region=ASPM)),
        ("VDEQ region", tfaref.cmd_vec("VDEQ", d=0, a=0, length=N, region=PARAM)),
        ("vector range", tfaref.cmd_vec("VEXP", d=VSPM_ROWS - 1, a=0, length=16)),
        ("overlap", tfaref.cmd_vec("VADD", d=1, a=0, b=40, length=32)),
        ("overlap b", tfaref.cmd_vec("VMUL", d=50, a=50, b=52, length=32)),
    ]
    for what, cmd in bad:
        await b.run([tfaref.cmd_scalar("SMOV", sk=1, imm=f32(2.0)), cmd,
                     tfaref.cmd_scalar("SMOV", sk=2, imm=f32(3.0))], what)
        assert (await b.rtl_read(STATUS) >> 8) & 0xFF, f"{what}: no error raised"
        await b.recover()
        await b.compare(f"{what}: recovered")
    # AXI error responses: on the ring, on a LOAD's last row, on a STORE's last row
    b.error_window(RING + 16, RING + 32)
    await b.run([tfaref.cmd_ctrl(), tfaref.cmd_ctrl()], "fetch error")
    b.error_window()
    await b.recover()
    b.error_window(DATA + 0x30, DATA + 0x40)
    await b.run([tfaref.cmd_dma(False, DATA, VSPM, 100, 4)], "LOAD error")
    b.error_window()
    await b.recover()
    await b.run([tfaref.cmd_dma(False, DATA, VSPM, 100, 4)], "LOAD again")
    b.error_window(DATA + 0x9030, DATA + 0x9040)
    await b.run([tfaref.cmd_dma(True, DATA + 0x9000, VSPM, 100, 4)], "STORE error")
    b.error_window()
    await b.recover()
    # ENABLE off: TAIL moves but nothing runs until ENABLE comes back
    await b.write(CTRL, 0)
    await b.run([tfaref.cmd_scalar("SMOV", sk=0, imm=f32(5.0))], "disabled")
    assert_eq(await b.rtl_read(HEAD), 0, "nothing ran while disabled")
    await b.write(CTRL, 1)
    await b.idle()
    await b.compare("enabled again")
    await b.dump("errors")


def random_command(b: Bench) -> bytes:
    rng = b.rng
    kind = rng.choice(["gemm", "drainq", "drainf", "vec", "vec", "vec", "scalar", "dma",
                       "dma", "quant"])
    if kind == "gemm":
        count = rng.between(1, 3 * N)
        return tfaref.cmd_gemm(rng.between(0, SPM_ROWS - N), rng.between(0, SPM_ROWS - count),
                               rng.between(0, ACC_ROWS - count), count, rng.boolean())
    if kind == "drainq":
        tr = rng.boolean(0.3)
        count = N * rng.between(1, 2) if tr else rng.between(1, 2 * N)
        return tfaref.cmd_drainq(rng.between(0, ACC_ROWS - count), rng.choice([ASPM, WSPM]),
                                 rng.between(0, SPM_ROWS - count), count,
                                 rng.between(0, PARAM_ROWS - N), tr, rng.boolean(0.3))
    if kind == "drainf":
        count = rng.between(1, 2 * N)
        return tfaref.cmd_drainf(rng.between(0, ACC_ROWS - count),
                                 rng.between(0, VSPM_ROWS - count * (N // 8)), count,
                                 f32(rng.choice([1.0, 0.0123, 2.0 ** -9, 0.3])))
    if kind == "scalar":
        op = rng.choice(["SMOV", "SADD", "SMUL", "SRECIP", "SRSQRT"])
        return tfaref.cmd_scalar(op, rng.between(0, 7), rng.between(0, 7), rng.between(0, 7),
                                 f32((rng.uint(16) / 4096.0) - 4.0), rng.boolean(0.1))
    if kind == "dma":
        store = rng.boolean(0.4)
        # PARAM is only stored: a parameter row must keep out_min <= out_max
        region = rng.choice([ASPM, WSPM, VSPM, PARAM] if store else [ASPM, WSPM, VSPM])
        rows = rng.between(1, 20)
        stride = rng.choice([0, 1, 2, 5])
        row_bytes = N if region <= WSPM else 16
        limit = {ASPM: SPM_BYTES, WSPM: SPM_BYTES, VSPM: SPM_BYTES,
                 PARAM: 16 * PARAM_ROWS}[region]
        row = rng.between(0, (limit - 16 * rows) // row_bytes)
        ddr = DATA + 0x4000 * rng.between(0, 7) + 16 * rng.between(0, 64)
        return tfaref.cmd_dma(store, ddr, region, row, rows, stride)
    if kind == "quant":
        op = rng.choice(["VQUANT", "VDEQ"])
        length = N * rng.between(1, 8)
        r8 = rng.between(0, SPM_ROWS - length // N)
        v = rng.between(0, VSPM_ROWS - length // 8)
        if op == "VQUANT":
            return tfaref.cmd_vec(op, d=r8, a=v, length=length, sk=rng.between(0, 7),
                                  zp=rng.between(-5, 5) & 0xFF, region=rng.choice([ASPM, WSPM]))
        return tfaref.cmd_vec(op, d=v, a=r8, length=length, sk=rng.between(0, 7),
                              zp=rng.between(-5, 5) & 0xFF, region=rng.choice([ASPM, WSPM]))
    op = rng.choice(["VADD", "VSUB", "VMUL", "VADDS", "VMULS", "VEXP", "VGELU", "VMAXR",
                     "VSUMR", "VSSQR"])
    rows = rng.between(1, 12)
    a = rng.between(0, VSPM_ROWS - rows)
    d = a if rng.boolean(0.3) else rng.between(0, VSPM_ROWS - rows)
    bb = rng.between(0, VSPM_ROWS - rows)
    if op in ("VADD", "VSUB", "VMUL", "VADDS", "VMULS", "VEXP", "VGELU"):
        if d != a and abs(d - a) < rows:
            d = a
        if op in ("VADD", "VSUB", "VMUL") and d != bb and abs(d - bb) < rows:
            bb = d
    return tfaref.cmd_vec(op, d=d, a=a, b=bb, length=8 * rows, sk=rng.between(0, 7),
                          sj=rng.between(0, 7), irq=rng.boolean(0.1))


@cocotb.test()
async def test_random(dut) -> None:
    """Random legal streams with ring wrap-around; now and then an illegal one."""
    b = await bring_up(dut, "tfm_accel.random")
    for i in range(8):
        await b.run([tfaref.cmd_scalar("SMOV", sk=i, imm=f32(0.5 + i))], "sregs")
    for batch in range(RANDOM_BATCHES):
        cmds = [random_command(b) for _ in range(b.rng.between(5, 40))]
        if b.rng.boolean(0.25):
            cmds.insert(b.rng.between(0, len(cmds)), bytes([0x60]) + bytes(15))
        await b.run(cmds, f"batch {batch}")
        if (await b.rtl_read(STATUS)) & 2:
            await b.write(IRQ_STAT, 3)
            await b.recover()
            await b.compare(f"batch {batch}: recovered")
    await b.dump("random")
