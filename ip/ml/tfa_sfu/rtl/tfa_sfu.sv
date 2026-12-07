//=============================================================================
// Module      : tfa_sfu
// Category    : ml
// Description : Special-function unit of the tfm_accel vector unit: one
//               lane's EXP, RECIP, RSQRT and GELU, bit-exact to the
//               fixed-point definitions of the specification (section 6.2).
//
//   func  name    y
//   0     EXP     e^x                           x: fp32
//   1     RECIP   1/x                           x: fp32
//   2     RSQRT   1/sqrt(x), domain if x <= 0   x: fp32
//   3     GELU    x * sigmoid(1.702 x)          x: bf16 in x[31:16]
//
// GELU is a chain through the other units:
//
//   g = 2^(-1.702 log2(e) x)    tfa_sfu_exp, GELU constant    cycles 1-6
//   d = 1 + g                    tfa_fp_add                    cycles 7-9
//   r = RECIP(d)                 tfa_sfu_recip                 cycles 10-11
//   y = r * x                    tfa_fp_mul (fp32 x bf16)      cycles 12-13
//
// Every function has the same latency, LATENCY = 13, so a lane can issue any
// mix of functions back to back and results come out in order. RECIP and
// RSQRT do not get a reciprocal unit of their own: an operation issued in
// cycle t reaches the reciprocal stage in cycle t + 9 whatever its function,
// so at most one operation is ever in that stage and GELU and RECIP/RSQRT
// share it. Their operand waits nine cycles for its slot; an EXP result
// waits seven cycles for the output.
//
// Interfaces
//   clk / rst_n              single clock, active-low asynchronous reset
//   in_valid, func, x        one operation per cycle, never stalls
//   out_valid, y, domain     result, LATENCY cycles later; domain is set only
//                            by an RSQRT of zero or a negative value
//
// Latency     : 13 clock cycles for every function, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_sfu (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [1:0]  func,
    input  wire  [31:0] x,

    output logic        out_valid,
    output logic [31:0] y,
    output logic        domain
);

  localparam int unsigned LATENCY = 13;

  localparam logic [1:0] F_EXP   = 2'd0;
  localparam logic [1:0] F_RSQRT = 2'd2;
  localparam logic [1:0] F_GELU  = 2'd3;

  //---------------------------------------------------------------------------
  // Operation pipeline: valid, function and operand, cycle by cycle
  //---------------------------------------------------------------------------
  // Index k is the operation issued k cycles ago (k >= 1); the issuing
  // cycle itself is the ports.
  logic [LATENCY:1] v;
  logic [1:0]       f_d [1:LATENCY];
  logic [31:0]      x_d [1:11];   // operand, up to the multiplier stage

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[LATENCY-1:1], in_valid};
    end
  end

  always_ff @(posedge clk) begin
    f_d[1] <= func;
    x_d[1] <= x;
    for (int k = 2; k <= LATENCY; k++) begin
      f_d[k] <= f_d[k-1];
    end
    for (int k = 2; k <= 11; k++) begin
      x_d[k] <= x_d[k-1];
    end
  end

  assign out_valid = v[LATENCY];

  //---------------------------------------------------------------------------
  // Cycles 1-6: the exponential (EXP, and the first step of GELU)
  //---------------------------------------------------------------------------
  logic        exp_v;
  logic [31:0] exp_y;

  tfa_sfu_exp u_exp (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (in_valid && (func == F_EXP || func == F_GELU)),
    // GELU's operand is a bf16: its low half is not part of it
    .x         ((func == F_GELU) ? {x[31:16], 16'h0} : x),
    .gelu      (func == F_GELU),
    .out_valid (exp_v),
    .y         (exp_y)
  );

  //---------------------------------------------------------------------------
  // Cycles 7-9: d = 1 + g
  //---------------------------------------------------------------------------
  logic        add_v;
  logic [31:0] add_y;

  tfa_fp_add u_add (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (exp_v && f_d[6] == F_GELU),
    .a         (32'h3F80_0000),
    .b         (exp_y),
    .out_valid (add_v),
    .y         (add_y)
  );

  //---------------------------------------------------------------------------
  // Cycles 10-11: the reciprocal stage, shared by GELU, RECIP and RSQRT
  //---------------------------------------------------------------------------
  logic        rcp_in_v, rcp_v, rcp_domain;
  logic [31:0] rcp_y;

  assign rcp_in_v = v[9] && f_d[9] != F_EXP;

  tfa_sfu_recip u_recip (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (rcp_in_v),
    .x         ((f_d[9] == F_GELU) ? add_y : x_d[9]),
    .rsqrt     (f_d[9] == F_RSQRT),
    .out_valid (rcp_v),
    .y         (rcp_y),
    .domain    (rcp_domain)
  );

  //---------------------------------------------------------------------------
  // Cycles 12-13: y = r * x for GELU; the other results wait alongside
  //---------------------------------------------------------------------------
  logic        mul_v;
  logic [31:0] mul_y;

  tfa_fp_mul u_mul (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (rcp_v && f_d[11] == F_GELU),
    .a         (rcp_y),
    .b         (x_d[11][31:16]),
    .out_valid (mul_v),
    .y         (mul_y)
  );

  logic [31:0] exp_hold [7];      // EXP result, cycles 7..13
  logic [31:0] rcp_hold [2];      // RECIP / RSQRT result, cycles 12..13
  logic [1:0]  dom_hold;

  always_ff @(posedge clk) begin
    exp_hold[0] <= exp_y;
    for (int k = 1; k < 7; k++) begin
      exp_hold[k] <= exp_hold[k-1];
    end
    rcp_hold[0] <= rcp_y;
    rcp_hold[1] <= rcp_hold[0];
    dom_hold    <= {dom_hold[0], rcp_domain && f_d[11] == F_RSQRT};
  end

  always_comb begin
    case (f_d[LATENCY])
      F_EXP:   y = exp_hold[6];
      F_GELU:  y = mul_y;
      default: y = rcp_hold[1];
    endcase
    domain = dom_hold[1];
  end

  // The sub-blocks' valids are implied by v and f_d; they are observed here
  // only by the assertions below.
  logic unused_valids;
  assign unused_valids = add_v ^ mul_v;

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      assert (exp_v == (v[6] && (f_d[6] == F_EXP || f_d[6] == F_GELU)))
        else $error("tfa_sfu: exponential valid out of step");
      assert (rcp_v == (v[11] && f_d[11] != F_EXP))
        else $error("tfa_sfu: reciprocal valid out of step");
      assert (mul_v == (v[13] && f_d[13] == F_GELU))
        else $error("tfa_sfu: multiplier valid out of step");
    end
  end
`endif

endmodule

`default_nettype wire
