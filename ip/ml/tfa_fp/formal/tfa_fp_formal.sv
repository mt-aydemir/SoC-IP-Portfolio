//=============================================================================
// Module      : tfa_fp_formal
// Category    : ml
// Description : Formal property wrapper for tfa_fp.
//
// The cocotb suite checks values against the golden model on a few hundred
// thousand operands. This proof covers what sampling cannot: properties that
// must hold for every one of the 2^67 inputs of every operation.
//
//   NO_NAN     no float result (ADD, MUL, F2BF, I2F, MAX) has exponent 255
//   NO_SUB     no float result is subnormal: exponent 0 means a signed zero
//   BF16       an F2BF result has a zero lower half
//   INT8       an F2I8 result is the sign extension of its low byte
//   MAX        a MAX result is one of the two canonicalised operands
//   ZERO       x + 0 = canon(x); (-0) + (-0) = -0; x + (-x) = +0
//   SIGN       a product's sign is the XOR of the operands' signs; I2F keeps
//              the integer's sign
//   RESERVED   opcodes 6 and 7 give 0
//   TIMING     out_valid is in_valid two cycles late
//
// The block is a feed-forward pipeline: its state is a function of the last
// two cycles' inputs, so k-induction closes at a small depth with no probes.
// The wrapper's own two-cycle copies of op, a and b are the reference.
//
// Covers: an ADD that saturates, a MUL that flushes to zero from non-zero
// operands, F2I8 saturating at both ends, an F2BF that rounds up into the
// next binade.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_fp_formal (
    input wire        clk,
    input wire        rst_n,
    input wire        in_valid,
    input wire [2:0]  op,
    input wire [31:0] a,
    input wire [31:0] b
);

  logic        out_valid;
  logic [31:0] y;

  tfa_fp dut (
      .clk(clk), .rst_n(rst_n), .in_valid(in_valid), .op(op), .a(a), .b(b),
      .out_valid(out_valid), .y(y));

  //---------------------------------------------------------------------------
  // Reference: the operation two cycles ago
  //---------------------------------------------------------------------------
  logic        v1, v2;
  logic [2:0]  op1, op2;
  logic [31:0] a1, a2, b1, b2;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v1 <= 1'b0;
      v2 <= 1'b0;
    end else begin
      v1 <= in_valid;
      v2 <= v1;
    end
  end

  always_ff @(posedge clk) begin
    op1 <= op;
    a1  <= a;
    b1  <= b;
    op2 <= op1;
    a2  <= a1;
    b2  <= b1;
  end

  logic [31:0] ca, cb;
  logic        a_zero, b_zero, is_float;

  always_comb begin
    a_zero = (a2[30:23] == 8'd0);
    b_zero = (b2[30:23] == 8'd0);
    ca = a_zero ? {a2[31], 31'd0} :
         ((a2[30:23] == 8'hFF) ? {a2[31], 31'h7F7F_FFFF} : a2);
    cb = b_zero ? {b2[31], 31'd0} :
         ((b2[30:23] == 8'hFF) ? {b2[31], 31'h7F7F_FFFF} : b2);
    is_float = (op2 <= 3'd3) || (op2 == 3'd5);
  end

  //---------------------------------------------------------------------------
  // Properties
  //---------------------------------------------------------------------------
  initial assume (!rst_n);

  always @(*) begin
    if (rst_n) begin
      assert (out_valid == v2);
    end
    if (rst_n && out_valid) begin
      if (is_float) begin
        assert (y[30:23] != 8'hFF);
        if (y[30:23] == 8'd0) assert (y[22:0] == 23'd0);
      end
      if (op2 == 3'd2) assert (y[15:0] == 16'd0);
      if (op2 == 3'd4) assert (y[31:8] == {24{y[7]}});
      if (op2 == 3'd5) assert (y == ca || y == cb);
      if (op2 >= 3'd6) assert (y == 32'd0);
      if (op2 == 3'd0) begin
        if (b_zero && !a_zero) assert (y == ca);
        if (a_zero && b_zero) assert (y == {a2[31] & b2[31], 31'd0});
        if (b2 == (a2 ^ 32'h8000_0000)) assert (y == 32'd0);
      end
      if (op2 == 3'd1) assert (y[31] == (a2[31] ^ b2[31]));
      if (op2 == 3'd3) assert (y[31] == a2[31]);
    end
  end

  always @(*) begin
    if (rst_n && out_valid) begin
      cover (op2 == 3'd0 && y[30:0] == 31'h7F7F_FFFF && a2[30:23] != 8'hFF
             && b2[30:23] != 8'hFF);
      cover (op2 == 3'd1 && y[30:0] == 31'd0 && !a_zero && !b_zero);
      cover (op2 == 3'd4 && y == 32'h0000_007F);
      cover (op2 == 3'd4 && y == 32'hFFFF_FF80);
      cover (op2 == 3'd2 && y[30:23] != a2[30:23] && !a_zero);
    end
  end

endmodule

`default_nettype wire
