//=============================================================================
// Module      : tfa_fp_add
// Category    : ml
// Description : fp32 + fp32 -> fp32 under the tfa float rules: round to
//               nearest even, subnormals flushed to signed zero on input and
//               output, no Inf/NaN (exponent 255 reads as +-max finite,
//               overflow saturates), and an exact zero sum is +0 unless both
//               operands are -0.
//
// Stage 1 canonicalises the operands and swaps them so that the first has
// the larger exponent. Stage 2 aligns the second and adds or subtracts.
// Stage 3 finds the leading one, normalises and rounds. In two stages (all
// of the first two in one) the first was a 6.5 ns path on the K26, which
// kept the vector unit from 200 MHz.
//
// Why three guard bits and a sticky bit are exact: the significands enter
// as {1.m, 000}. An exponent gap of up to 3 shifts nothing out, so the sum
// is exact. A larger gap ORs everything shifted out into bit 0, which makes
// the computed sum an odd integer within one unit of the true sum. The
// result then has at least 25 significant bits, so rounding drops two or
// more of them and every rounding boundary - midpoint or representable
// value - is an even integer. The computed and the true sum lie strictly
// between the same two even integers and round alike.
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   in_valid, a, b       operands; one operation per cycle, never stalls
//   out_valid, y         result, LATENCY cycles later
//
// Latency     : 3 clock cycles, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_fp_add (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [31:0] a,
    input  wire  [31:0] b,

    output logic        out_valid,
    output logic [31:0] y
);

  //---------------------------------------------------------------------------
  // Stage 1: canonicalise and swap
  //---------------------------------------------------------------------------
  logic [7:0]  ea, eb;
  logic [23:0] ma, mb;
  logic        a_zero, b_zero;

  always_comb begin
    a_zero = (a[30:23] == 8'd0);
    b_zero = (b[30:23] == 8'd0);
    ea = a_zero ? 8'd0 : ((a[30:23] == 8'hFF) ? 8'd254 : a[30:23]);
    eb = b_zero ? 8'd0 : ((b[30:23] == 8'hFF) ? 8'd254 : b[30:23]);
    ma = a_zero ? 24'd0 : ((a[30:23] == 8'hFF) ? 24'hFF_FFFF : {1'b1, a[22:0]});
    mb = b_zero ? 24'd0 : ((b[30:23] == 8'hFF) ? 24'hFF_FFFF : {1'b1, b[22:0]});
  end

  logic        swap;
  logic [7:0]  gap;

  always_comb begin
    swap = (eb > ea);
    gap  = swap ? (eb - ea) : (ea - eb);
  end

  logic        v1;
  logic        s_big1, s_small1, negz1;
  logic [7:0]  e_big1;
  logic [23:0] m_big1, m_small1;
  logic [4:0]  shamt1;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v1 <= 1'b0;
    end else begin
      v1 <= in_valid;
    end
  end

  always_ff @(posedge clk) begin
    s_big1   <= swap ? b[31] : a[31];
    s_small1 <= swap ? a[31] : b[31];
    e_big1   <= swap ? eb : ea;
    m_big1   <= swap ? mb : ma;
    m_small1 <= swap ? ma : mb;
    // Gaps of 27 and more leave nothing but the sticky bit.
    shamt1   <= (gap > 8'd27) ? 5'd27 : gap[4:0];
    // -0 only for (-0) + (-0); an exact cancellation is +0.
    negz1    <= a_zero && b_zero && a[31] && b[31];
  end

  //---------------------------------------------------------------------------
  // Stage 2: align, add or subtract
  //---------------------------------------------------------------------------
  logic [53:0] shifted;
  logic [26:0] aligned;
  logic [27:0] op_big, op_small, diff, sum1;
  logic        sign1;

  always_comb begin
    shifted = {m_small1, 3'b000, 27'd0} >> shamt1;
    aligned = {shifted[53:28], shifted[27] | (|shifted[26:0])};

    op_big   = {1'b0, m_big1, 3'b000};
    op_small = {1'b0, aligned};
    diff     = op_big - op_small;
    if (s_big1 == s_small1) begin
      sum1  = op_big + op_small;
      sign1 = s_big1;
    end else if (diff[27]) begin
      // Equal exponents and a larger second significand.
      sum1  = op_small - op_big;
      sign1 = s_small1;
    end else begin
      sum1  = diff;
      sign1 = s_big1;
    end
  end

  logic        v2;
  logic        sign2, negz2;
  logic [7:0]  exp_q;
  logic [27:0] mag_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v2 <= 1'b0;
    end else begin
      v2 <= v1;
    end
  end

  always_ff @(posedge clk) begin
    exp_q <= e_big1;
    mag_q <= sum1;
    sign2 <= sign1;
    negz2 <= negz1;
  end

  // The sign of a zero sum is decided here, from the registered sum
  logic zero_q, sign_q;
  assign zero_q = (mag_q == 28'd0);
  assign sign_q = zero_q ? negz2 : sign2;

  //---------------------------------------------------------------------------
  // Stage 3: normalise and round
  //---------------------------------------------------------------------------
  logic [4:0]  lead;
  logic [27:0] norm;
  logic signed [10:0] exp2;
  logic [31:0] packed_y;

  always_comb begin
    lead = 5'd0;
    for (int i = 0; i < 28; i++) begin
      if (mag_q[i]) begin
        lead = 5'(i);
      end
    end
    norm = mag_q << (5'd27 - lead);
    // {1.m, 000} has its leading one at bit 26: that is the exponent e_big.
    exp2 = $signed({3'd0, exp_q}) + $signed({6'd0, lead}) - 11'sd26;
  end

  tfa_fp_round #(.W(28), .PREC(24)) u_round (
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
      out_valid <= v2;
    end
  end

  always_ff @(posedge clk) begin
    y <= packed_y;
  end

endmodule

`default_nettype wire
