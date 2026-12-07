.. _ip-tfa_sfu:

=======
tfa_sfu
=======

Special-function unit of the ``tfm_accel`` vector unit: one lane's EXP,
RECIP, RSQRT and GELU, bit-exact to the fixed-point definitions of the
accelerator's specification.

Functional description
======================

=====  ======  ===========================================  ==================
func   name    y                                            operand
=====  ======  ===========================================  ==================
0      EXP     e^x                                          fp32
1      RECIP   1/x                                          fp32
2      RSQRT   1/sqrt(x); ``domain`` for x <= 0             fp32
3      GELU    x * sigmoid(1.702 x)                         bf16 in x[31:16]
=====  ======  ===========================================  ==================

Softmax needs EXP and RECIP, LayerNorm needs RSQRT, the feed-forward layer
needs GELU. Every function is defined in fixed point so that the RTL and the
golden model agree bit for bit.

EXP
---

The operand is clamped to [-87, 88], converted to signed Q8.16, multiplied by
log2(e) held in Q2.24, and rounded back to Q8.16. The integer part becomes
the exponent of the result and the fraction indexes a 64-segment table of
2^f with linear interpolation between the segment ends. The result is always
a normal number and needs no further rounding.

The constant is held to 24 fraction bits because the product scales its
error: with 16 bits, an exponent near 127 would carry a relative error of
4e-4, a tenth of a bf16 ulp.

RECIP and RSQRT
---------------

The top six fraction bits of the operand's significand choose a segment and
the next ten interpolate. RSQRT has a second table, of 1/sqrt(2m), used when
the exponent is odd, so that halving the exponent is always exact.

GELU
----

``x / (1 + 2^(-1.702 log2(e) x))``: the exponential with the GELU constant,
then the ``tfa_fp`` adder, the reciprocal, and the ``tfa_fp`` fp32 x bf16
multiplier.

Pipeline
========

Every function takes thirteen cycles, so a lane can issue any mix of them back
to back and the results come out in order. RECIP and RSQRT share GELU's
reciprocal stage: any operation reaches it exactly nine cycles after issue,
so two operations never meet there, and a second table and reciprocal unit
are saved.

Accuracy
========

Against the mathematics, worst relative error over 40 000 random operands:
EXP 3.9e-5, RECIP 7.9e-5, RSQRT 3.8e-5, GELU 7.9e-5 (GELU against its own
sigmoid form, relative to max(1, \|x\|)).

Generated tables
================

``scripts/gen_sfu_tables.py`` writes both ``rtl/tfa_sfu_tables.sv`` and the
golden model's ``tfa_sfu_tables.h``. Edit the generator, never its output;
``--check`` fails if either file is stale and runs in CI.
