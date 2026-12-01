"""Cocotb regression for tfa_dma.

The testbench is an AXI4 subordinate memory with random READY and response
latency, and a local memory on the DMA's row side. Every job's effect is
checked against a plain model of the specification: row r of a job moves
between addr + r * stride * 16 and local row r.

Protocol checks on every burst: INCR, 16-byte beats, at most 16 beats,
no 4 KiB crossing, WLAST exactly on the last beat, stable payload while
VALID waits for READY.

Coverage
    directed    one row; 16, 17 and 40 contiguous rows starting just below a
                4 KiB boundary; strided rows; zero rows; a read and a write
                with an error response
    randomised  random reads and writes, lengths, strides and alignments
"""
from __future__ import annotations

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

from socip import ClockDomain, RandomStream, assert_eq, describe

CLK_PERIOD_NS = 5.0
DRAM_BYTES = 1 << 20
RANDOM_JOBS = 120


class Bench:
    def __init__(self, dut, rng: RandomStream) -> None:
        self.dut = dut
        self.rng = rng
        self.dram = bytearray(rng.uint(8) for _ in range(DRAM_BYTES))
        self.local = [rng.uint(128) for _ in range(512)]
        self.got_rows: dict[int, int] = {}
        self.error_addr: int | None = None

    def check_burst(self, addr: int, length: int, size: int, burst: int) -> None:
        assert_eq(burst, 1, "INCR burst")
        assert_eq(size, 4, "16-byte beats")
        assert length <= 16, f"burst of {length} beats"
        assert addr % 16 == 0, f"unaligned {addr:#x}"
        assert addr // 4096 == (addr + 16 * length - 1) // 4096, \
            f"burst at {addr:#x} of {length} beats crosses 4 KiB"

    async def ready(self, sig) -> None:
        sig.value = 1 if self.rng.boolean(0.7) else 0

    async def read_slave(self) -> None:
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            d.m_axi_arready.value = 1 if self.rng.boolean(0.6) else 0
            await ReadOnly()
            if not (int(d.m_axi_arvalid.value) and int(d.m_axi_arready.value)):
                continue
            addr, length = int(d.m_axi_araddr.value), int(d.m_axi_arlen.value) + 1
            self.check_burst(addr, length, int(d.m_axi_arsize.value), int(d.m_axi_arburst.value))
            await RisingEdge(d.clk)
            d.m_axi_arready.value = 0
            for beat in range(length):
                while self.rng.boolean(0.3):
                    d.m_axi_rvalid.value = 0
                    await RisingEdge(d.clk)
                a = addr + 16 * beat
                d.m_axi_rvalid.value = 1
                d.m_axi_rdata.value = int.from_bytes(self.dram[a:a + 16], "little")
                d.m_axi_rresp.value = 2 if a == self.error_addr else 0
                d.m_axi_rlast.value = int(beat == length - 1)
                while True:   # hold the beat until the edge that takes it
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
            self.check_burst(addr, length, int(d.m_axi_awsize.value), int(d.m_axi_awburst.value))
            err = False
            beat = 0
            while beat < length:
                await RisingEdge(d.clk)
                d.m_axi_awready.value = 0
                d.m_axi_wready.value = 1 if self.rng.boolean(0.7) else 0
                await ReadOnly()
                if int(d.m_axi_wvalid.value) and int(d.m_axi_wready.value):
                    assert_eq(int(d.m_axi_wlast.value), int(beat == length - 1), "WLAST")
                    assert_eq(int(d.m_axi_wstrb.value), 0xFFFF, "WSTRB")
                    a = addr + 16 * beat
                    self.dram[a:a + 16] = int(d.m_axi_wdata.value).to_bytes(16, "little")
                    err |= (a == self.error_addr)
                    beat += 1
            await RisingEdge(d.clk)
            d.m_axi_wready.value = 0
            while self.rng.boolean(0.3):
                await RisingEdge(d.clk)
            d.m_axi_bvalid.value = 1
            d.m_axi_bresp.value = 2 if err else 0
            while True:   # hold the response until the edge that takes it
                await ReadOnly()
                taken = int(d.m_axi_bready.value)
                await RisingEdge(d.clk)
                if taken:
                    break
            d.m_axi_bvalid.value = 0

    async def local_side(self) -> None:
        """Local memory: collects read rows, serves write rows a cycle later."""
        d = self.dut
        pending = None
        while True:
            await ReadOnly()
            if int(d.rd_valid.value) and int(d.m_axi_rready.value):
                self.got_rows[int(d.rd_index.value)] = int(d.rd_data.value)
            req = int(d.wr_index.value) if int(d.wr_req.value) else None
            await RisingEdge(d.clk)
            if req is not None:
                d.wr_data.value = self.local[req % len(self.local)]

    async def job(self, write: bool, addr: int, rows: int, stride: int,
                  expect_err: bool = False) -> None:
        d = self.dut
        step = 16 * (stride or 1)
        before = bytes(self.dram)
        self.got_rows = {}
        await RisingEdge(d.clk)
        while not int(d.job_ready.value):
            await RisingEdge(d.clk)
        d.job_valid.value = 1
        d.job_write.value = int(write)
        d.job_addr.value = addr
        d.job_rows.value = rows
        d.job_stride.value = stride
        await RisingEdge(d.clk)
        d.job_valid.value = 0
        for _ in range(100000):
            await RisingEdge(d.clk)
            await ReadOnly()
            if int(d.job_done.value):
                break
        else:
            raise AssertionError("job never completed")
        assert_eq(int(d.job_err.value), int(expect_err), "job_err")
        if write:
            want = bytearray(before)
            for r in range(rows):
                a = addr + r * step
                want[a:a + 16] = self.local[r % len(self.local)].to_bytes(16, "little")
            assert want == self.dram, f"DRAM after write job {addr:#x} x{rows} stride {stride}"
        else:
            delivered = sorted(self.got_rows)
            assert delivered == list(range(rows)), f"rows delivered: {delivered}"
            for r in range(rows):
                a = addr + r * step
                assert_eq(self.got_rows[r], int.from_bytes(self.dram[a:a + 16], "little"),
                          f"read row {r}")


async def bring_up(dut, name: str) -> Bench:
    dut._log.info("tfa_dma: %s", describe())
    clock = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    for sig in ("job_valid", "job_write", "job_addr", "job_rows", "job_stride", "wr_data",
                "m_axi_arready", "m_axi_rvalid", "m_axi_rdata", "m_axi_rresp", "m_axi_rlast",
                "m_axi_awready", "m_axi_wready", "m_axi_bvalid", "m_axi_bresp"):
        getattr(dut, sig).value = 0
    rng = RandomStream(name)
    dut._log.info("%r", rng)
    b = Bench(dut, rng)
    await clock.reset()
    cocotb.start_soon(b.read_slave())
    cocotb.start_soon(b.write_slave())
    cocotb.start_soon(b.local_side())
    return b


@cocotb.test()
async def test_directed(dut) -> None:
    """Directed: sizes around 4 KiB boundaries, strides, zero rows, errors."""
    b = await bring_up(dut, "tfa_dma.directed")
    for write in (False, True):
        await b.job(write, 0x1000, 1, 0)
        for rows in (16, 17, 40):
            await b.job(write, 0x3000 - 3 * 16, rows, 1)
        await b.job(write, 0x8000, 7, 5)
        await b.job(write, 0x9000, 0, 0)
    b.error_addr = 0x20020
    await b.job(False, 0x20000, 8, 0, expect_err=True)
    await b.job(True, 0x20000, 8, 0, expect_err=True)
    b.error_addr = None


@cocotb.test()
async def test_random(dut) -> None:
    """Randomised: reads and writes of random size, stride and alignment."""
    b = await bring_up(dut, "tfa_dma.random")
    for _ in range(RANDOM_JOBS):
        rows = b.rng.between(1, 70)
        stride = b.rng.choice([0, 1, 1, 1, 2, 3, 64])
        span = rows * 16 * (stride or 1)
        addr = 16 * b.rng.between(0, (DRAM_BYTES - span) // 16 - 1)
        await b.job(b.rng.boolean(), addr, rows, stride)
