.. _ip-tfa_fp:

======
tfa_fp
======

The floating-point arithmetic of the ``tfm_accel`` vector unit: fp32 add,
fp32 x bf16 multiply and the conversions between fp32, bf16 and integers.

Functional description
======================

One opcode-selected unit with a three-cycle latency for every operation:

===  ========  =============================================================
op   name      result
===  ========  =============================================================
0    ADD       ``a + b``, fp32
1    MUL       ``a x b[31:16]``, fp32 x bf16 -> fp32
2    F2BF      ``{bf16(a), 16'h0}``
3    I2F       ``fp32(a)``, ``a`` read as int32
4    F2I8      ``sext(sat8(rne(a) + b[7:0]))``
5    MAX       ``b`` if ``b > a`` numerically, else ``a``
6-7  reserved  0
===  ========  =============================================================

Number rules
------------

The rules are IEEE 754 binary32 with three simplifications:

* every rounding is to nearest, ties to even;
* subnormals are flushed to a signed zero on input and on output, and
  underflow is judged after rounding;
* there is no Inf or NaN: an exponent of 255 reads as plus or minus the
  largest finite value, and an overflow saturates to it.

They make the hardware smaller and give the golden model one unambiguous
answer for every input, which is what lets every test be an equality.

Why fp32 x bf16
---------------

Vector data is stored as bf16 and accumulated in fp32. A bf16 x bf16 product
has eight significand bits on each side and is always exact in fp32, and an
fp32 scale times a bf16 element needs a 24 x 8 multiplier per lane instead of
the 24 x 24 of a full fp32 multiply.

Structure
=========

``tfa_fp_round``
   The single rounding point: a normalised significand of any width is
   rounded to 24 or 8 bits, then flushed or saturated.

``tfa_fp_add``
   Stage 1 canonicalises, swaps, aligns with three guard bits and a sticky
   bit, and adds. Stage 2 finds the leading one, normalises and rounds.

``tfa_fp_mul``
   Stage 1 multiplies the significands, stage 2 normalises by at most one bit
   and rounds.

``tfa_fp_cvt``
   F2BF, I2F, F2I8 and MAX.

The vector-unit lanes instantiate the sub-blocks directly; ``tfa_fp`` is the
verification and synthesis top.

Verification
============

The cocotb regression compares every result with the C golden model of
``sw/tfm_accel/model`` through ``verification/lib/tfaref``. The SV
testbench uses the simulator's IEEE arithmetic instead, so the two
references are independent. A SymbiYosys proof covers the properties that
must hold for every input: no Inf, NaN or subnormal float result, the result
shapes of F2BF and F2I8, MAX returning an operand, the zero and sign rules,
the reserved opcodes and the latency.
