"""Cocotb regression for tfa_softmax.

Every expected output comes from the C golden model
(``sw/tfm_accel/model/tfa_softmax.c``) through ``tfaref``; every check is an
equality on the output bits, the echoed keep bits and the position of
``m_last``.

Coverage
    directed    one-beat rows, a row of exactly MAX_LEN, an all-masked row,
                equal elements, Inf/NaN/huge and -Inf inputs, a row whose
                maximum grows at every beat (the rescale path) and one
                whose maximum comes first
    randomised  rows of random length, score spread and offset, with no
                mask, a random mask or a causal-style prefix mask; random
                gaps on s_valid and back-pressure on m_ready
    overflow    a row longer than MAX_LEN: the first MAX_LEN elements come
                out, the rest are dropped, `overflow` is set and stays set
    throughput  back-to-back rows of 96 beats with m_ready held high: the
                input must take a beat every cycle once the pipeline is full
"""
from __future__ import annotations

import struct
from collections import deque

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

import tfaref
from socip import ClockDomain, RandomStream, assert_eq, describe, get_param

CLK_PERIOD_NS = 5.0
LANES = get_param("LANES", 8)
MAX_LEN = get_param("MAX_LEN", 1024)
DEPTH = MAX_LEN // LANES
RANDOM_ROWS = 120
# Inf, NaN, max, huge, -Inf, the clamp edge, below the clamp, zero
SPECIALS = [0x7F80, 0x7FC0, 0x7F7F, 0x7149, 0xFF80, 0x42B0, 0xC2C8, 0x0000]


def bf16(x: float) -> int:
    return tfaref.f32_to_bf16(struct.unpack("<I", struct.pack("<f", x))[0])


class Row:
    """A row as beats: elements (bf16), keep bits, and the expected output."""

    def __init__(self, x: list[int], keep: list[int]) -> None:
        assert len(x) % LANES == 0 and len(x) == len(keep)
        self.x, self.keep = x, keep
        stored = x[:MAX_LEN], keep[:MAX_LEN]
        self.p = tfaref.softmax_row(stored[0], stored[1], LANES)
        self.beats = len(x) // LANES

    def beat(self, i: int) -> tuple[int, int]:
        data = keep = 0
        for l in range(LANES):
            data |= self.x[i * LANES + l] << (16 * l)
            keep |= self.keep[i * LANES + l] << l
        return data, keep

    def expected(self) -> list[tuple[int, int, int]]:
        out = []
        n = min(self.beats, DEPTH)
        for i in range(n):
            data = keep = 0
            for l in range(LANES):
                data |= self.p[i * LANES + l] << (16 * l)
                keep |= self.keep[i * LANES + l] << l
            out.append((data, keep, int(i == n - 1)))
        return out


class Bench:
    def __init__(self, dut, rng: RandomStream, gap: float = 0.0, ready: float = 1.0) -> None:
        self.dut, self.rng, self.gap, self.ready = dut, rng, gap, ready
        self.expect: deque[tuple[int, int, int]] = deque()
        self.got = 0
        self.accepted = 0          # input beats taken
        self.cycles_offered = 0    # cycles with s_valid high

    async def start(self) -> None:
        dut = self.dut
        ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS).start()
        dut.s_valid.value = 0
        dut.s_data.value = 0
        dut.s_keep.value = 0
        dut.s_last.value = 0
        dut.m_ready.value = 0
        await ClockDomain(dut.clk, dut.rst_n, CLK_PERIOD_NS).reset()
        cocotb.start_soon(self._sink())

    async def send(self, rows: list[Row]) -> None:
        dut = self.dut
        for row in rows:
            self.expect.extend(row.expected())
            for i in range(row.beats):
                while self.gap and self.rng.uint(16) < self.gap * 65536:
                    dut.s_valid.value = 0
                    await RisingEdge(dut.clk)
                data, keep = row.beat(i)
                dut.s_data.value = data
                dut.s_keep.value = keep
                dut.s_last.value = int(i == row.beats - 1)
                dut.s_valid.value = 1
                while True:
                    await ReadOnly()
                    taken = int(dut.s_ready.value)
                    await RisingEdge(dut.clk)
                    self.cycles_offered += 1
                    if taken:
                        self.accepted += 1
                        break
            dut.s_valid.value = 0

    async def _sink(self) -> None:
        dut = self.dut
        while True:
            dut.m_ready.value = int(self.ready >= 1.0 or self.rng.uint(16) < self.ready * 65536)
            await ReadOnly()
            if int(dut.m_valid.value) and int(dut.m_ready.value):
                got = (int(dut.m_data.value), int(dut.m_keep.value), int(dut.m_last.value))
                assert self.expect, f"output beat {self.got} with nothing expected"
                want = self.expect.popleft()
                if got != want:
                    for l in range(LANES):
                        g, w = (got[0] >> 16 * l) & 0xFFFF, (want[0] >> 16 * l) & 0xFFFF
                        if g != w:
                            dut._log.error("beat %d lane %d: got %04x, want %04x", self.got, l, g, w)
                assert got == want, (f"output beat {self.got}: got (data, keep, last) "
                                     f"({got[0]:#x}, {got[1]:#x}, {got[2]}), want "
                                     f"({want[0]:#x}, {want[1]:#x}, {want[2]})")
                self.got += 1
            await RisingEdge(dut.clk)

    async def drain(self, limit: int = 200000) -> None:
        for _ in range(limit):
            if not self.expect:
                return
            await RisingEdge(self.dut.clk)
        raise AssertionError(f"{len(self.expect)} output beats never came")


def random_row(rng: RandomStream, beats: int, centre: float, spread: float, mask: str) -> Row:
    n = beats * LANES
    x = [bf16(centre + spread * (rng.uint(24) / (1 << 24) - 0.5)) for _ in range(n)]
    if mask == "none":
        keep = [1] * n
    elif mask == "random":
        keep = [int(rng.uint(1)) for _ in range(n)]
    else:
        limit = rng.uint(16) % n
        keep = [int(i <= limit) for i in range(n)]
    return Row(x, keep)


@cocotb.test()
async def test_directed(dut):
    """Edge rows, each checked bit for bit."""
    rng = RandomStream("directed")
    dut._log.info("%s, %s", describe(dut), rng)
    b = Bench(dut, rng)
    await b.start()
    ones = [1] * LANES
    rows = [
        Row([bf16(1.5)] * LANES, ones),                                   # one beat, equal
        Row([bf16(float(i)) for i in range(LANES)], ones),               # one beat, ramp
        Row([bf16(2.0)] * LANES, [0] * LANES),                            # all masked
        Row([bf16(0.25 * i) for i in range(4 * LANES)], [1] * 4 * LANES),  # max grows every beat
        Row([bf16(-0.25 * i) for i in range(4 * LANES)], [1] * 4 * LANES), # max comes first
        Row(SPECIALS * max(1, LANES // 8), [1] * len(SPECIALS) * max(1, LANES // 8)),
        random_row(rng, DEPTH, 0.0, 30.0, "none"),                        # exactly MAX_LEN
        random_row(rng, DEPTH, 5.0, 8.0, "prefix"),
    ]
    await b.send(rows)
    await b.drain()
    assert_eq(int(dut.overflow.value), 0, "overflow after rows that fit")
    dut._log.info("%d rows, %d output beats", len(rows), b.got)


@cocotb.test()
async def test_random(dut):
    """Random rows with gaps on the input and back-pressure on the output."""
    rng = RandomStream("random")
    dut._log.info("%s, %s", describe(dut), rng)
    b = Bench(dut, rng, gap=0.2, ready=0.7)
    await b.start()
    shapes = [(0.0, 2.0), (3.0, 16.0), (-10.0, 60.0), (70.0, 8.0), (-80.0, 8.0)]
    rows = []
    for i in range(RANDOM_ROWS):
        beats = 1 + rng.uint(16) % (DEPTH if i % 4 else 4)
        centre, spread = shapes[rng.uint(8) % len(shapes)]
        rows.append(random_row(rng, beats, centre, spread, ["none", "random", "prefix"][i % 3]))
    await b.send(rows)
    await b.drain()
    dut._log.info("%d rows, %d output beats", len(rows), b.got)


@cocotb.test()
async def test_overflow(dut):
    """A row longer than MAX_LEN is cut to MAX_LEN and flags overflow."""
    rng = RandomStream("overflow")
    b = Bench(dut, rng, ready=0.9)
    await b.start()
    assert_eq(int(dut.overflow.value), 0, "overflow out of reset")
    await b.send([random_row(rng, DEPTH + 9, 1.0, 12.0, "none"),
                  random_row(rng, 5, 0.0, 4.0, "random")])
    await b.drain()
    assert_eq(int(dut.overflow.value), 1, "overflow after a row of MAX_LEN + 9 beats")


@cocotb.test()
async def test_throughput(dut):
    """Back-to-back rows of 96 beats: one input beat per cycle in steady state."""
    rng = RandomStream("throughput")
    b = Bench(dut, rng)
    await b.start()
    beats = min(96, DEPTH)
    rows = [random_row(rng, beats, 0.0, 10.0, "none") for _ in range(12)]
    await b.send(rows[:2])                 # fill the pipeline
    a0, c0 = b.accepted, b.cycles_offered
    await b.send(rows[2:])
    rate = (b.accepted - a0) / (b.cycles_offered - c0)
    await b.drain()
    dut._log.info("steady-state input rate %.3f beats/cycle (rows of %d beats)", rate, beats)
    assert rate > 0.97, f"input rate {rate:.3f} beats/cycle"
