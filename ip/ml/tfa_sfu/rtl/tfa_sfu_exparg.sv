//=============================================================================
// Module      : tfa_sfu_exparg
// Category    : ml
// Description : The argument of the exponential, in the fixed point of the
//               tfm_accel specification (section 6.2): x clamped to
//               [-87, 88], converted to Q8.16 by RNE, times a Q2.24
//               constant, rounded back to Q8.16 (RNE).
//
//   gelu = 0:  t = x * log2(e)              (EXP)
//   gelu = 1:  t = -1.702 * log2(e) * x     (GELU's exponential)
//
// Stage 0  x's significand is shifted to Q8.16 and its rounding bit found.
// Stage 1  x (fp32) is clamped to [-87, 88] and converted to signed Q8.16,
//          rounding to nearest even.
// Stage 2  the product with the Q2.24 constant.
// Then     the product is rounded back to Q8.16 combinationally: t is
//          valid in the cycle after the third register and the consumer
//          registers it (tfa_sfu_exp2 does, after its clamp and split).
//
// t lies in [-125.5, 127) * 2^16 for EXP; it is not clamped here.
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   in_valid, x, gelu    one operation per cycle, never stalls
//   t_valid, t           signed Q8.16 argument, three registers later
//
// Latency     : 3 clock cycles to a combinational output
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_sfu_exparg (
    input  wire                clk,
    input  wire                rst_n,

    input  wire                in_valid,
    input  wire  [31:0]        x,
    input  wire                gelu,

    output logic               t_valid,
    output logic signed [27:0] t
);

  logic [2:0] v;   // valid after stage 0..2

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[1:0], in_valid};
    end
  end
  assign t_valid = v[2];

  //---------------------------------------------------------------------------
  // Stage 0: shift to Q8.16, find the rounding bit. The shift and the
  // rounding, clamp and multiplier set-up after it were one 6 ns path on
  // the K26; this register splits it.
  //---------------------------------------------------------------------------
  logic [7:0]  ex;
  logic [23:0] mx;
  logic [4:0]  sh;           // right shift 134 - ex, 1..31
  logic [54:0] shifted;

  always_comb begin
    ex  = (x[30:23] == 8'hFF) ? 8'd254 : x[30:23];
    mx  = (x[30:23] == 8'hFF) ? 24'hFF_FFFF : {1'b1, x[22:0]};
    sh  = 5'(8'd134 - ex);
    shifted = {mx, 31'd0} >> sh;
  end

  logic [23:0] q0, mx0;
  logic        up0, small0, big0, sign0, gelu0;

  always_ff @(posedge clk) begin
    q0     <= shifted[54:31];
    up0    <= shifted[30] && ((|shifted[29:0]) || shifted[31]);
    small0 <= (x[30:23] == 8'd0) || (ex < 8'd103);   // |x| < 2^-24 rounds to 0
    big0   <= (ex >= 8'd134);                        // >= 128: beyond either clamp
    mx0    <= mx;
    sign0  <= x[31];
    gelu0  <= gelu;
  end

  //---------------------------------------------------------------------------
  // Stage 1: round, clamp to [-87, 88]
  //---------------------------------------------------------------------------
  logic [23:0] lim;          // 87 or 88 in Q8.16
  logic [24:0] tmag;         // |t| before the clamp, up to 2^24
  logic [23:0] tclamp;

  always_comb begin
    lim = sign0 ? 24'(87 << 16) : 24'(88 << 16);
    if (small0) begin
      tmag = 25'd0;
    end else if (big0) begin
      tmag = {1'b0, mx0};
    end else begin
      tmag = {1'b0, q0} + {24'd0, up0};
    end
    tclamp = (tmag > {1'b0, lim}) ? lim : tmag[23:0];
  end

  // t_q is |t|; the sign of x goes with the constant into stage 2, which
  // keeps a negation (a carry chain) out of this stage. The product is the
  // same: (-t) * c = t * (-c), exactly.
  logic signed [24:0] t_q;
  logic               gelu1, neg1;

  always_ff @(posedge clk) begin
    t_q   <= $signed({1'b0, tclamp});
    gelu1 <= gelu0;
    neg1  <= sign0 ^ gelu0;
  end

  //---------------------------------------------------------------------------
  // Stage 2: times the Q2.24 constant
  //---------------------------------------------------------------------------
  logic [25:0] log2e_q24, gelu_c_q24;
  logic signed [26:0] c_q24;
  logic signed [51:0] p_q;

  logic signed [26:0] c_pos;
  assign c_pos = gelu1 ? $signed({1'b0, gelu_c_q24}) : $signed({1'b0, log2e_q24});
  assign c_q24 = neg1 ? -c_pos : c_pos;

  always_ff @(posedge clk) begin
    p_q <= 52'(t_q * c_q24);   // both signed: exact in the assignment context
  end

  //---------------------------------------------------------------------------
  // Stage 3 (combinational): round the product to Q8.16, ties to even.
  // The consumer registers t, so this is the same path as the rounding,
  // clamp and split of tfa_sfu_exp's stage 3.
  //---------------------------------------------------------------------------
  logic signed [27:0] p_int;   // floor(p / 2^24)
  logic [23:0]        p_rem;
  logic               p_up;

  always_comb begin
    p_int = p_q[51:24];
    p_rem = p_q[23:0];
    p_up  = (p_rem > 24'h80_0000) || (p_rem == 24'h80_0000 && p_int[0]);
    t     = p_int + $signed({27'd0, p_up});
  end

  // The constants only: the table lookup itself is tfa_sfu_exp2's.
  /* verilator lint_off PINCONNECTEMPTY */
  tfa_sfu_tables u_consts (
    .sel        (2'd0),
    .idx        (6'd0),
    .y0         (),
    .y1         (),
    .log2e_q24  (log2e_q24),
    .gelu_c_q24 (gelu_c_q24)
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule

`default_nettype wire
