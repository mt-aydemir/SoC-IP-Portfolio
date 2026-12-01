//=============================================================================
// Module      : tfa_fp_mul
// Category    : ml
// Description : fp32 x bf16 -> fp32 under the tfa float rules, with one
//               rounding (to nearest even). When the fp32 operand is itself a
//               bf16 value the 8 x 8-bit significand product fits in 24 bits
//               and the result is exact - that is how the vector unit squares
//               and multiplies bf16 data without loss.
//
// The significand product is 24 x 8 bits: the reason this format pairing was
// chosen over fp32 x fp32, which would need a 24 x 24 multiplier per lane.
//
// Stage 1 canonicalises and multiplies. Stage 2 normalises (the product of
// two significands in [1, 2) lies in [1, 4), so at most one bit) and rounds.
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   in_valid, a, b       a: fp32, b: bf16; one operation per cycle
//   out_valid, y         fp32 result, LATENCY cycles later
//
// Latency     : 2 clock cycles, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_fp_mul (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [31:0] a,
    input  wire  [15:0] b,

    output logic        out_valid,
    output logic [31:0] y
);

  //---------------------------------------------------------------------------
  // Stage 1: canonicalise and multiply
  //---------------------------------------------------------------------------
  logic        a_zero, b_zero;
  logic [7:0]  ea, eb;
  logic [23:0] ma;
  logic [7:0]  mb;

  always_comb begin
    a_zero = (a[30:23] == 8'd0);
    b_zero = (b[14:7] == 8'd0);
    ea = (a[30:23] == 8'hFF) ? 8'd254 : a[30:23];
    eb = (b[14:7] == 8'hFF) ? 8'd254 : b[14:7];
    ma = (a[30:23] == 8'hFF) ? 24'hFF_FFFF : {1'b1, a[22:0]};
    mb = (b[14:7] == 8'hFF) ? 8'hFF : {1'b1, b[6:0]};
  end

  logic        v1;
  logic        sign_q;
  logic        zero_q;
  logic signed [10:0] exp_q;
  logic [31:0] prod_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v1 <= 1'b0;
    end else begin
      v1 <= in_valid;
    end
  end

  always_ff @(posedge clk) begin
    sign_q <= a[31] ^ b[15];
    zero_q <= a_zero || b_zero;
    exp_q  <= $signed({3'd0, ea}) + $signed({3'd0, eb}) - 11'sd127;
    prod_q <= 32'(ma * mb); // assignment-like context: exact, 24 x 8 array
  end

  //---------------------------------------------------------------------------
  // Stage 2: normalise by at most one bit and round
  //---------------------------------------------------------------------------
  logic [31:0] norm;
  logic signed [10:0] exp2;
  logic [31:0] packed_y;

  always_comb begin
    if (prod_q[31]) begin
      norm = prod_q;
      exp2 = exp_q + 11'sd1;
    end else begin
      norm = {prod_q[30:0], 1'b0};
      exp2 = exp_q;
    end
  end

  tfa_fp_round #(.W(32), .PREC(24)) u_round (
    .sign (sign_q),
    .zero (zero_q),
    .exp  (exp2),
    .mant (norm),
    .y    (packed_y)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      out_valid <= 1'b0;
    end else begin
      out_valid <= v1;
    end
  end

  always_ff @(posedge clk) begin
    y <= packed_y;
  end

endmodule

`default_nettype wire
