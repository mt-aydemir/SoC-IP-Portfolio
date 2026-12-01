"""Cocotb regression for tfa_csr.

Drives the register request port directly (the AXI4-Lite side is the
portfolio's axi4_lite_slave, verified on its own) and checks every register
of the specification's section 5.1 and its side effects against the
specification's wording.

Coverage
    directed    identification registers; ENABLE and the resume pulse only
                on 0 -> 1; SOFT_RESET's pulse and what it clears; IRQ events,
                W1C, the irq output under IRQ_EN, an event racing a W1C;
                ring base alignment and the BUSY write lock; CMDQ_SIZE range;
                TAIL masking and the doorbell; byte strobes; the five
                performance counters and PERF_CLEAR (0x070); SREG read-back;
                unmapped offsets
"""
from __future__ import annotations

import cocotb
from cocotb.triggers import NextTimeStep, ReadOnly, RisingEdge

from socip import ClockDomain, assert_eq, describe

CLK_PERIOD_NS = 5.0


async def bring_up(dut) -> ClockDomain:
    dut._log.info("tfa_csr: %s", describe())
    clock = ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS, "clk").start()
    for sig in ("reg_valid", "reg_write", "reg_addr", "reg_wdata", "reg_strb", "busy",
                "halted", "err_code", "err_info", "cmdq_head", "ev_cmd_irq", "ev_error",
                "domain", "perf_gemm", "perf_vu", "perf_rd_bytes", "perf_wr_bytes"):
        getattr(dut, sig).value = 0
    dut.sreg.value = 0
    await clock.reset()
    return clock


async def write(dut, addr: int, data: int, strb: int = 0xF) -> dict[str, int]:
    """One write; returns the pulses seen on the following cycle."""
    await RisingEdge(dut.clk)
    dut.reg_valid.value = 1
    dut.reg_write.value = 1
    dut.reg_addr.value = addr
    dut.reg_wdata.value = data & 0xFFFFFFFF
    dut.reg_strb.value = strb
    await RisingEdge(dut.clk)
    dut.reg_valid.value = 0
    dut.reg_write.value = 0
    await ReadOnly()
    pulses = {k: int(getattr(dut, k).value) for k in ("soft_reset", "resume", "doorbell")}
    await NextTimeStep()   # leave ReadOnly, so the caller may drive again
    return pulses


async def read(dut, addr: int) -> int:
    await RisingEdge(dut.clk)
    dut.reg_valid.value = 1
    dut.reg_write.value = 0
    dut.reg_addr.value = addr
    await ReadOnly()
    value = int(dut.reg_rdata.value)
    await RisingEdge(dut.clk)
    dut.reg_valid.value = 0
    return value


@cocotb.test()
async def test_identification(dut) -> None:
    """ID, GEOMETRY, MEMSIZE, and an unmapped offset."""
    await bring_up(dut)
    assert_eq(await read(dut, 0x000), 0x7FA00100, "ID")
    assert_eq(await read(dut, 0x004), (8 << 16) | (8 << 8) | 16, "GEOMETRY")
    assert_eq(await read(dut, 0x008), (64 << 16) | (64 << 8) | 64, "MEMSIZE")
    assert_eq(await read(dut, 0x0F0), 0, "unmapped reads 0")
    await write(dut, 0x0F0, 0xFFFFFFFF)
    assert_eq(await read(dut, 0x0F0), 0, "unmapped ignores writes")


@cocotb.test()
async def test_ctrl(dut) -> None:
    """ENABLE, resume only on 0 -> 1, SOFT_RESET pulse and what it clears."""
    await bring_up(dut)
    p = await write(dut, 0x010, 1)
    assert p["resume"] == 1 and p["soft_reset"] == 0, f"enable 0 -> 1 resumes: {p}"
    assert_eq(int(dut.enable.value), 1, "enable")
    p = await write(dut, 0x010, 1)
    assert_eq(p["resume"], 0, "enable 1 -> 1 does not resume")
    await write(dut, 0x02C, 5)
    dut.ev_cmd_irq.value = 1
    await RisingEdge(dut.clk)
    dut.ev_cmd_irq.value = 0
    assert_eq(await read(dut, 0x01C), 1, "irq_stat set")
    p = await write(dut, 0x010, 3)
    assert p["soft_reset"] == 1 and p["resume"] == 0, f"soft reset pulse: {p}"
    assert_eq(await read(dut, 0x010), 1, "SOFT_RESET reads back as 0")
    assert_eq(await read(dut, 0x02C), 0, "soft reset clears TAIL")
    assert_eq(await read(dut, 0x01C), 0, "soft reset clears IRQ_STAT")
    await write(dut, 0x010, 0)
    assert_eq(int(dut.enable.value), 0, "disable")


@cocotb.test()
async def test_irq(dut) -> None:
    """Events, IRQ_EN masking, W1C, and an event in the cycle of its W1C."""
    await bring_up(dut)
    dut.ev_error.value = 1
    await RisingEdge(dut.clk)
    dut.ev_error.value = 0
    await ReadOnly()
    assert_eq(int(dut.irq.value), 0, "masked")
    await write(dut, 0x018, 2)
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert_eq(int(dut.irq.value), 1, "error irq enabled")
    await write(dut, 0x01C, 1)           # clears CMD_IRQ only: error stays
    assert_eq(await read(dut, 0x01C), 2, "W1C of the other bit")
    await write(dut, 0x01C, 2)
    assert_eq(await read(dut, 0x01C), 0, "W1C")
    # an event in the very cycle of the clearing write survives
    await RisingEdge(dut.clk)
    dut.reg_valid.value = 1
    dut.reg_write.value = 1
    dut.reg_addr.value = 0x01C
    dut.reg_wdata.value = 3
    dut.reg_strb.value = 0xF
    dut.ev_cmd_irq.value = 1
    await RisingEdge(dut.clk)
    dut.reg_valid.value = 0
    dut.ev_cmd_irq.value = 0
    assert_eq(await read(dut, 0x01C), 1, "racing event kept")


@cocotb.test()
async def test_ring(dut) -> None:
    """Base alignment, BUSY lock, SIZE range, TAIL mask and doorbell, HEAD."""
    await bring_up(dut)
    await write(dut, 0x020, 0x12345678)
    assert_eq(await read(dut, 0x020), 0x12345670, "base aligned")
    await write(dut, 0x024, 0xFFFFFFFF)
    assert_eq(await read(dut, 0x024), 0xFF, "base high bits: ADDR_W - 32")
    dut.busy.value = 1
    await write(dut, 0x020, 0xAAAA0000)
    await write(dut, 0x028, 8)
    assert_eq(await read(dut, 0x020), 0x12345670, "base locked while busy")
    assert_eq(await read(dut, 0x028), 4, "size locked while busy")
    dut.busy.value = 0
    for value, want in ((3, 4), (17, 4), (6, 6), (16, 16)):
        await write(dut, 0x028, value)
        assert_eq(await read(dut, 0x028), want, f"size write {value}")
    await write(dut, 0x028, 4)
    p = await write(dut, 0x02C, 0x55)
    assert_eq(p["doorbell"], 1, "doorbell")
    assert_eq(await read(dut, 0x02C), 0x55 & 31, "tail modulo 2 * 16")
    dut.busy.value = 1
    p = await write(dut, 0x02C, 7)
    assert_eq(p["doorbell"], 1, "doorbell while busy")
    assert_eq(await read(dut, 0x02C), 7, "tail writable while busy")
    dut.busy.value = 0
    dut.cmdq_head.value = 6
    dut.err_info.value = 3
    assert_eq(await read(dut, 0x030), 6, "HEAD")
    assert_eq(await read(dut, 0x034), 3, "ERR_INFO")


@cocotb.test()
async def test_status_strobes_sreg(dut) -> None:
    """STATUS fields, byte strobes, SREG read-back."""
    await bring_up(dut)
    dut.busy.value = 1
    dut.halted.value = 1
    dut.err_code.value = 0x06
    dut.domain.value = 1
    assert_eq(await read(dut, 0x014), (1 << 16) | (6 << 8) | 3, "STATUS")
    dut.busy.value = 0
    await write(dut, 0x020, 0xFFFFFFF0)
    await write(dut, 0x020, 0x00000000, strb=0b0100)
    assert_eq(await read(dut, 0x020), 0xFF00FFF0, "byte strobe")
    dut.sreg.value = sum((0x11111111 * (i + 1)) << (32 * i) for i in range(8))
    for i in range(8):
        assert_eq(await read(dut, 0x080 + 4 * i), 0x11111111 * (i + 1), f"SREG{i}")


@cocotb.test()
async def test_perf(dut) -> None:
    """The five counters, their high words, and PERF_CLEAR."""
    await bring_up(dut)
    dut.busy.value = 1
    dut.perf_gemm.value = 1
    dut.perf_rd_bytes.value = 16
    dut.perf_wr_bytes.value = 4
    for _ in range(10):
        await RisingEdge(dut.clk)
    dut.busy.value = 0
    dut.perf_gemm.value = 0
    dut.perf_rd_bytes.value = 0
    dut.perf_wr_bytes.value = 0
    dut.perf_vu.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.perf_vu.value = 0
    got = [await read(dut, 0x040 + 8 * k) for k in range(5)]
    assert got == [10, 10, 3, 160, 40], f"counters {got}"
    assert_eq(await read(dut, 0x044), 0, "high word")
    await write(dut, 0x070, 0)
    got = [await read(dut, 0x040 + 8 * k) for k in range(5)]
    assert got == [0] * 5, f"PERF_CLEAR {got}"
