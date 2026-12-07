"""tfaref - the tfm_accel golden model, callable from cocotb.

The C model in ``sw/tfm_accel/model`` is the executable specification of
tfm_accel. Rather than re-implementing its arithmetic in Python - a second
model that could agree with the RTL and disagree with the first - every
testbench calls the C code itself through ctypes.

The shared library is compiled on first use with the system C compiler into
a private temporary directory, so parallel test runs never race and nothing
lands in the source tree. The model is portable C11; ``cc`` is all it needs.

Values are raw bit patterns: fp32 as int in [0, 2**32), bf16 in [0, 2**16).
"""
from __future__ import annotations

import atexit
import ctypes
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

_ROOT = Path(os.path.abspath(__file__)).parents[3]
MODEL_DIR = _ROOT / "sw" / "tfm_accel" / "model"
_SOURCES = ("tfa_fp.c", "tfa_sfu.c", "tfa_softmax.c", "tfa_model.c", "tfa_ffi.c")

_lib: ctypes.CDLL | None = None


def _build() -> ctypes.CDLL:
    cc = os.environ.get("CC", "cc")
    out_dir = Path(tempfile.mkdtemp(prefix="tfaref-"))
    atexit.register(shutil.rmtree, out_dir, True)
    lib_path = out_dir / "libtfaref.so"
    cmd = [cc, "-std=c11", "-O2", "-fPIC", "-shared", f"-I{MODEL_DIR}",
           *[str(MODEL_DIR / s) for s in _SOURCES], "-o", str(lib_path), "-lm"]
    subprocess.run(cmd, check=True)
    lib = ctypes.CDLL(str(lib_path))

    u32, u16, i32, i64 = ctypes.c_uint32, ctypes.c_uint16, ctypes.c_int32, ctypes.c_int64
    sigs = {
        "tfa_f32_canon": (u32, [u32]),
        "tfa_f32_add": (u32, [u32, u32]),
        "tfa_f32_mul_bf16": (u32, [u32, u16]),
        "tfa_f32_to_bf16": (u16, [u32]),
        "tfa_f32_max": (u32, [u32, u32]),
        "tfa_i32_to_f32": (u32, [i32]),
        "tfa_f32_to_int": (i32, [u32, i32, i32]),
        "tfa_sfu_exp2_q16": (u32, [i64]),
        "tfa_sfu_exp": (u32, [u32]),
        "tfa_sfu_recip": (u32, [u32]),
        "tfa_sfu_rsqrt": (u32, [u32, ctypes.POINTER(ctypes.c_int)]),
        "tfa_sfu_gelu": (u32, [u16]),
        "tfa_softmax_row": (ctypes.c_int, [ctypes.POINTER(u16), ctypes.POINTER(ctypes.c_uint8),
                                           ctypes.c_uint, ctypes.c_uint,
                                           ctypes.POINTER(u16), ctypes.c_void_p]),
        "tfa_ffi_new": (ctypes.c_void_p, [ctypes.c_uint]),
        "tfa_ffi_free": (None, [ctypes.c_void_p]),
        "tfa_ffi_exec": (ctypes.c_int, [ctypes.c_void_p, ctypes.c_char_p]),
        "tfa_ffi_region": (ctypes.POINTER(ctypes.c_uint8),
                           [ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_size_t)]),
        "tfa_ffi_sreg": (ctypes.POINTER(ctypes.c_uint32), [ctypes.c_void_p]),
        "tfa_ffi_domain": (u32, [ctypes.c_void_p]),
        "tfa_ffi_acc": (ctypes.POINTER(ctypes.c_int32),
                        [ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t)]),
        "tfa_ffi_new_system": (ctypes.c_void_p,
                               [ctypes.c_uint, ctypes.c_void_p, ctypes.c_uint64]),
        "tfa_ffi_error_window": (None, [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_uint64]),
        "tfa_ffi_csr_read": (u32, [ctypes.c_void_p, u32]),
        "tfa_ffi_csr_write": (None, [ctypes.c_void_p, u32, u32]),
        "tfa_ffi_irq": (ctypes.c_int, [ctypes.c_void_p]),
    }
    for name, (res, args) in sigs.items():
        fn = getattr(lib, name)
        fn.restype = res
        fn.argtypes = args
    return lib


def lib() -> ctypes.CDLL:
    """The loaded model library, built on first call."""
    global _lib
    if _lib is None:
        _lib = _build()
    return _lib


def _s32(v: int) -> int:
    v &= 0xFFFFFFFF
    return v - (1 << 32) if v & 0x80000000 else v


# -- tfa float primitives (spec section 6) ----------------------------------
def f32_add(a: int, b: int) -> int:
    return lib().tfa_f32_add(a, b)


def f32_mul_bf16(a: int, b: int) -> int:
    return lib().tfa_f32_mul_bf16(a, b)


def f32_to_bf16(a: int) -> int:
    return lib().tfa_f32_to_bf16(a)


def f32_max(a: int, b: int) -> int:
    return lib().tfa_f32_max(a, b)


def i32_to_f32(v: int) -> int:
    return lib().tfa_i32_to_f32(_s32(v))


def f32_to_int(a: int, lo: int, hi: int) -> int:
    return lib().tfa_f32_to_int(a, lo, hi)


def f32_quant8(a: int, zp: int) -> int:
    """VQUANT's element rule: sat8(rne(a) + zp), with the spec's +-2^20 clamp."""
    q = f32_to_int(a, -(1 << 20), 1 << 20) + zp
    return max(-128, min(127, q))


# -- special functions (spec section 6.2) -----------------------------------
def sfu_exp(x: int) -> int:
    return lib().tfa_sfu_exp(x)


def sfu_recip(x: int) -> int:
    return lib().tfa_sfu_recip(x)


def sfu_rsqrt(x: int) -> tuple[int, bool]:
    dom = ctypes.c_int(0)
    y = lib().tfa_sfu_rsqrt(x, ctypes.byref(dom))
    return y, bool(dom.value)


def sfu_gelu(x16: int) -> int:
    return lib().tfa_sfu_gelu(x16)


# -- the online softmax unit (tfa_softmax_spec) -------------------------------
def softmax_row(x: list[int], keep: list[int] | None, lanes: int) -> list[int]:
    """tfa_softmax's output (bf16 bits) for one row of bf16 inputs; keep[i] = 0
    masks element i (None keeps all). len(x) must be a multiple of lanes."""
    n = len(x)
    xs = (ctypes.c_uint16 * n)(*x)
    ks = (ctypes.c_uint8 * n)(*keep) if keep is not None else None
    ps = (ctypes.c_uint16 * n)()
    if lib().tfa_softmax_row(xs, ks, n, lanes, ps, None) != 0:
        raise ValueError(f"tfa_softmax_row rejected len {n}, lanes {lanes}")
    return list(ps)


# -- the machine (spec sections 4-9) ----------------------------------------
ASPM, WSPM, VSPM, PARAM = 0, 1, 2, 3

OPCODES = {
    "NOP": 0x00, "HALT": 0x01, "LOAD": 0x10, "STORE": 0x11, "GEMM": 0x20,
    "DRAINQ": 0x30, "DRAINF": 0x31,
    "VADD": 0x40, "VSUB": 0x41, "VMUL": 0x42, "VADDS": 0x43, "VMULS": 0x44,
    "VEXP": 0x45, "VGELU": 0x46, "VMAXR": 0x47, "VSUMR": 0x48, "VSSQR": 0x49,
    "VQUANT": 0x4A, "VDEQ": 0x4B,
    "SMOV": 0x50, "SADD": 0x51, "SMUL": 0x52, "SRECIP": 0x53, "SRSQRT": 0x54,
}


def _pack(fields: list[tuple[int, int, int]]) -> bytes:
    word = 0
    for lo, width, value in fields:
        word |= (value & ((1 << width) - 1)) << lo
    return word.to_bytes(16, "little")


def cmd_vec(op: str, d: int = 0, a: int = 0, b: int = 0, length: int = 8,
            sk: int = 0, sj: int = 0, zp: int = 0, region: int = 0,
            irq: bool = False) -> bytes:
    """A vector command (opcodes 0x40-0x4B), spec section 7.5."""
    return _pack([(0, 8, OPCODES[op]), (8, 1, int(irq)), (16, 16, d), (32, 16, a),
                  (48, 16, b), (64, 16, length), (80, 3, sk), (84, 3, sj),
                  (88, 8, zp), (96, 3, region)])


def cmd_scalar(op: str, sk: int = 0, sj: int = 0, sm: int = 0, imm: int = 0,
               irq: bool = False) -> bytes:
    """A scalar command (opcodes 0x50-0x54), spec section 7.5."""
    return _pack([(0, 8, OPCODES[op]), (8, 1, int(irq)), (16, 3, sk), (20, 3, sj),
                  (24, 3, sm), (32, 32, imm)])


def cmd_gemm(w_row: int, a_row: int, acc_row: int, count: int,
             accumulate: bool = False) -> bytes:
    """GEMM (0x20), spec section 7.3."""
    return _pack([(0, 8, 0x20), (16, 16, w_row), (32, 16, a_row), (48, 16, acc_row),
                  (64, 16, count), (80, 1, int(accumulate))])


def cmd_drainq(acc_row: int, region: int, dst_row: int, count: int, p_row: int,
               transpose: bool = False, relu: bool = False) -> bytes:
    """DRAINQ (0x30), spec section 7.4."""
    return _pack([(0, 8, 0x30), (16, 16, acc_row), (32, 3, region), (48, 16, dst_row),
                  (64, 16, count), (80, 16, p_row), (96, 1, int(transpose)),
                  (97, 1, int(relu))])


def cmd_drainf(acc_row: int, dst_row: int, count: int, scale: int) -> bytes:
    """DRAINF (0x31), spec section 7.4; scale is fp32 bits."""
    return _pack([(0, 8, 0x31), (16, 16, acc_row), (48, 16, dst_row), (64, 16, count),
                  (96, 32, scale)])


def cmd_dma(store: bool, ddr: int, region: int, row: int, rows: int, stride: int = 0,
            irq: bool = False) -> bytes:
    """LOAD (0x10) or STORE (0x11), spec section 7.2."""
    return _pack([(0, 8, 0x11 if store else 0x10), (8, 1, int(irq)), (16, 40, ddr),
                  (64, 3, region), (80, 16, row), (96, 16, rows), (112, 16, stride)])


def cmd_ctrl(halt: bool = False, irq: bool = False) -> bytes:
    """NOP (0x00) or HALT (0x01), spec section 7.1."""
    return _pack([(0, 8, int(halt)), (8, 1, int(irq))])


class Machine:
    """One golden-model instance without DRAM: local memories, scalar
    registers and command execution."""

    def __init__(self, array_n: int = 16) -> None:
        self._m = lib().tfa_ffi_new(array_n)
        if not self._m:
            raise RuntimeError("tfa_ffi_new failed")
        self.array_n = array_n

    def __del__(self) -> None:
        if getattr(self, "_m", None):
            lib().tfa_ffi_free(self._m)
            self._m = None

    def exec(self, cmd: bytes) -> int:
        """Execute one command; returns the spec's error code (0 = OK)."""
        return lib().tfa_ffi_exec(self._m, cmd)

    def region(self, region: int) -> memoryview:
        """A writable view of a local memory."""
        size = ctypes.c_size_t(0)
        ptr = lib().tfa_ffi_region(self._m, region, ctypes.byref(size))
        arr = (ctypes.c_uint8 * size.value).from_address(ctypes.addressof(ptr.contents))
        return memoryview(arr).cast("B")

    @property
    def sreg(self) -> list[int]:
        p = lib().tfa_ffi_sreg(self._m)
        return [p[i] for i in range(8)]

    def set_sreg(self, index: int, value: int) -> None:
        lib().tfa_ffi_sreg(self._m)[index] = value & 0xFFFFFFFF

    def acc(self) -> memoryview:
        """A writable view of the accumulator buffer, int32 row-major."""
        n = ctypes.c_size_t(0)
        ptr = lib().tfa_ffi_acc(self._m, ctypes.byref(n))
        arr = (ctypes.c_int32 * n.value).from_address(ctypes.addressof(ptr.contents))
        return memoryview(arr).cast("B")

    @property
    def domain(self) -> int:
        return lib().tfa_ffi_domain(self._m)


class System(Machine):
    """A golden-model machine with DRAM, driven through its CSRs: a TAIL
    write runs the ring to completion at once (the model has no time)."""

    def __init__(self, array_n: int, dram_bytes: int) -> None:
        self._dram = (ctypes.c_uint8 * dram_bytes)()
        self._m = lib().tfa_ffi_new_system(array_n, ctypes.addressof(self._dram), dram_bytes)
        if not self._m:
            raise RuntimeError("tfa_ffi_new_system failed")
        self.array_n = array_n

    @property
    def dram(self) -> memoryview:
        """A writable view of DRAM."""
        return memoryview(self._dram).cast("B")

    def error_window(self, lo: int, hi: int) -> None:
        """Accesses touching [lo, hi) fail like an AXI SLVERR; lo = hi = 0 clears."""
        lib().tfa_ffi_error_window(self._m, lo, hi)

    def csr_read(self, off: int) -> int:
        return lib().tfa_ffi_csr_read(self._m, off)

    def csr_write(self, off: int, val: int) -> None:
        lib().tfa_ffi_csr_write(self._m, off, val & 0xFFFFFFFF)

    @property
    def irq(self) -> int:
        return lib().tfa_ffi_irq(self._m)


__all__ = [
    "ASPM", "WSPM", "VSPM", "PARAM", "OPCODES", "cmd_vec", "cmd_scalar", "cmd_gemm",
    "cmd_drainq", "cmd_drainf", "cmd_dma", "cmd_ctrl", "Machine", "System",
    "MODEL_DIR", "lib", "f32_add", "f32_mul_bf16", "f32_to_bf16", "f32_max",
    "i32_to_f32", "f32_to_int", "f32_quant8", "sfu_exp", "sfu_recip",
    "sfu_rsqrt", "sfu_gelu",
]
