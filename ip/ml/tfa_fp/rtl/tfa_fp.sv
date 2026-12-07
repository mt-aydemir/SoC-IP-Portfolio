//=============================================================================
// Module      : tfa_fp
// Category    : ml
// Description : "tfa float" arithmetic of the tfm_accel vector unit: one
//               opcode-selected unit over the adder, the multiplier and the
//               conversion block, with a common three-cycle latency.
//
//   op  name   operation
//   0   ADD    y = a + b                       fp32 + fp32 -> fp32
//   1   MUL    y = a x b[31:16]                fp32 x bf16 -> fp32
//   2   F2BF   y = {bf16(a), 16'h0}
//   3   I2F    y = fp32(int32 a)
//   4   F2I8   y = sext(sat8(rne(a) + b[7:0]))
//   5   MAX    y = b > a ? b : a
//   6, 7       reserved: y = 0
//
// The rules (tfm_accel specification, section 6): round to nearest even;
// subnormals are flushed to signed zero on input and, judged after rounding,
// on output; exponent 255 reads as +-max finite and overflow saturates to
// it, so no Inf or NaN is ever produced; an exact zero sum is +0 unless both
// operands are -0.
//
// The vector-unit lanes instantiate tfa_fp_add, tfa_fp_mul and tfa_fp_cvt
// directly, since a lane uses several of them at once; this wrapper is the
// block's verification and synthesis top.
//
// Interfaces
//   clk / rst_n              single clock, active-low asynchronous reset
//   in_valid, op, a, b       one operation per cycle, never stalls
//   out_valid, y             result, LATENCY cycles later
//
// Latency     : 3 clock cycles for every operation, fully pipelined: the
//               adder's three, and one register after the two-cycle
//               multiplier and converter
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_fp (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [2:0]  op,
    input  wire  [31:0] a,
    input  wire  [31:0] b,

    output logic        out_valid,
    output logic [31:0] y
);

  localparam logic [2:0] OP_ADD = 3'd0;
  localparam logic [2:0] OP_MUL = 3'd1;

  logic        add_v, mul_v, cvt_v;
  logic [31:0] add_y, mul_y, cvt_y;
  logic [2:0]  op_d1, op_d2, op_d3;
  logic        v_d1, v_d2;
  logic [31:0] mul_y_d, cvt_y_d;
  logic        mul_v_d, cvt_v_d;

  tfa_fp_add u_add (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (in_valid && op == OP_ADD),
    .a         (a),
    .b         (b),
    .out_valid (add_v),
    .y         (add_y)
  );

  tfa_fp_mul u_mul (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (in_valid && op == OP_MUL),
    .a         (a),
    .b         (b[31:16]),
    .out_valid (mul_v),
    .y         (mul_y)
  );

  // Conversions: op 2..5 map onto the block's 0..3
  logic [1:0] cvt_op;
  assign cvt_op = op[1:0] - 2'd2;   // 2,3,4,5 -> 0,1,2,3

  tfa_fp_cvt u_cvt (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (in_valid && op >= 3'd2 && op <= 3'd5),
    .op        (cvt_op),
    .a         (a),
    .b         (b),
    .out_valid (cvt_v),
    .y         (cvt_y)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v_d1      <= 1'b0;
      v_d2      <= 1'b0;
      mul_v_d   <= 1'b0;
      cvt_v_d   <= 1'b0;
      out_valid <= 1'b0;
    end else begin
      v_d1      <= in_valid;
      v_d2      <= v_d1;
      mul_v_d   <= mul_v;
      cvt_v_d   <= cvt_v;
      out_valid <= v_d2;
    end
  end

  always_ff @(posedge clk) begin
    op_d1   <= op;
    op_d2   <= op_d1;
    op_d3   <= op_d2;
    mul_y_d <= mul_y;
    cvt_y_d <= cvt_y;
  end

  always_comb begin
    case (op_d3)
      OP_ADD:                    y = add_y;
      OP_MUL:                    y = mul_y_d;
      3'd2, 3'd3, 3'd4, 3'd5:    y = cvt_y_d;
      default:                   y = 32'd0;
    endcase
  end

  // The unit valids are implied by out_valid and op_d3; they are kept as
  // outputs of the sub-blocks for the lanes, and observed here only by the
  // assertions below.
  logic unused_valids;
  assign unused_valids = add_v ^ mul_v_d ^ cvt_v_d;

`ifndef SYNTHESIS
  // Exactly the selected unit produces a result.
  always_ff @(posedge clk) begin
    if (rst_n && out_valid) begin
      assert (add_v == (op_d3 == OP_ADD))
        else $error("tfa_fp: adder valid out of step");
      assert (mul_v_d == (op_d3 == OP_MUL))
        else $error("tfa_fp: multiplier valid out of step");
      assert (cvt_v_d == (op_d3 >= 3'd2 && op_d3 <= 3'd5))
        else $error("tfa_fp: converter valid out of step");
    end
  end
`endif

endmodule

`default_nettype wire
