//=============================================================================
// Module      : tfa_fp_round
// Category    : ml
// Description : Round-and-pack stage shared by every tfa float operation:
//               a normalised significand is rounded to PREC bits, ties to
//               even, and packed as an fp32 bit pattern under the tfa float
//               rules (no Inf/NaN, overflow saturates, underflow flushes).
//
// The value presented is   (-1)^sign * mant * 2^(exp - 127 - (W-1))
// with mant[W-1] = 1 (unless zero is set): exp is the biased exponent the
// result would have before rounding. Rounding may carry into a new binade,
// which increments the exponent. Underflow is judged after that, as the
// specification requires: a rounded biased exponent <= 0 gives a signed
// zero, >= 255 gives the largest finite value of the target format with the
// sign kept (fp32 0x7F7FFFFF for PREC = 24, bf16 0x7F7F0000 for PREC = 8).
//
// PREC = 24 produces fp32. PREC = 8 produces bf16 in the upper half of the
// word, lower half zero.
//
// Parameters
//   W     Width of the incoming significand. Must be > PREC + 1.
//   PREC  Precision of the result: 24 (fp32) or 8 (bf16).
//
// Latency     : combinational
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_fp_round #(
    parameter int unsigned W    = 28,
    parameter int unsigned PREC = 24
) (
    input  wire               sign,
    input  wire               zero,   // the value is exactly zero
    input  wire signed [10:0] exp,    // biased, before rounding
    input  wire  [W-1:0]      mant,   // normalised: mant[W-1] = 1
    output logic [31:0]       y
);

  localparam int unsigned DROP = W - PREC;

  logic [PREC-1:0] keep;
  logic            guard;
  logic            sticky;
  logic            round_up;
  logic [PREC:0]   rounded;      // one bit of headroom for the carry
  logic signed [10:0] exp_r;
  logic [22:0]     frac;

  assign keep     = mant[W-1 -: PREC];
  assign guard    = mant[DROP-1];
  assign sticky   = |mant[DROP-2:0];
  assign round_up = guard && (sticky || keep[0]);
  assign rounded  = {1'b0, keep} + {{PREC{1'b0}}, round_up};

  // A carry out of the top makes the significand exactly 2^PREC, which is
  // 1.0 in the next binade: the fraction bits are all zero either way.
  assign exp_r = exp + $signed({10'd0, rounded[PREC]});

  generate
    if (PREC >= 24) begin : g_fp32
      assign frac = rounded[22:0];
    end else begin : g_narrow
      assign frac = {rounded[PREC-2:0], {(24 - PREC){1'b0}}};
    end
  endgenerate

  always_comb begin
    if (zero || exp_r <= 11'sd0) begin
      y = {sign, 31'd0};
    end else if (exp_r >= 11'sd255) begin
      y = (PREC >= 24) ? {sign, 31'h7F7F_FFFF} : {sign, 31'h7F7F_0000};
    end else begin
      y = {sign, exp_r[7:0], frac};
    end
  end

`ifndef SYNTHESIS
  initial begin : parameter_checks
    if (PREC != 24 && PREC != 8) begin
      $fatal(1, "tfa_fp_round: PREC must be 24 or 8 (got %0d)", PREC);
    end
    if (W < PREC + 2) begin
      $fatal(1, "tfa_fp_round: W must be >= PREC + 2 (got %0d)", W);
    end
  end
`endif

endmodule

`default_nettype wire
