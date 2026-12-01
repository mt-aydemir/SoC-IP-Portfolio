.. _ip-tfa_gemm:

========
tfa_gemm
========

The matrix path of ``tfm_accel``: GEMM, DRAINQ and DRAINF around a
``systolic_array`` and ``ARRAY_N`` ``requant_int8`` units.

Functional description
======================

GEMM
   Loads the weight tile from WSPM, commits it once the array is idle,
   streams activation vectors from ASPM and writes each result to the
   accumulator buffer, or adds it with int32 wrap-around when
   ``accumulate`` is set.

DRAINQ
   Reads one PARAM row per output column, then requantises ACC rows to int8
   at one row per cycle. With ``transpose`` every ``N x N`` block is written
   out transposed; with ``relu`` the lower clamp is the zero point.

DRAINF
   Converts each ACC element to fp32, multiplies by ``bf16(scale)`` and
   narrows to bf16, eight elements per cycle.

``requant_int8`` requires a shift below 58; for larger shifts the rounded
quotient is always zero, so the column is fed a zero multiplier instead,
which gives the specified result.

Verification
============

Every command is executed on the RTL and on the golden model's command
executor, and the memories and the accumulator buffer are compared after
each one, at ``ARRAY_N`` 8 and 16. The SV testbench uses a tile whose
products are known in closed form.
