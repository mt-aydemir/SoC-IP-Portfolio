//=============================================================================
// Module      : tfa_sfu_exp
// Category    : ml
// Description : e^x, or the 2^(-1.702 log2(e) x) term of GELU, in the fixed
//               point of the tfm_accel specification (section 6.2).
//
//   gelu = 0:  y = EXP(x)    = EXP2(x * log2(e))
//   gelu = 1:  y = 2^(-1.702 * log2(e) * x)
//
// Stages 0-2  tfa_sfu_exparg: x clamped to [-87, 88], to Q8.16, times the
//             Q2.24 constant (+log2(e), or -1.702 log2(e)).
// Stage 3     the product rounded back to Q8.16 (tfa_sfu_exparg, comb.),
//             clamped to [-126, 127] and split (tfa_sfu_exp2, registered).
// Stages 4-5  tfa_sfu_exp2: table lookup, interpolation, packing.
//
// The two halves are separate modules so that the online softmax
// (tfa_softmax) can work on the argument between them.
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   in_valid, x, gelu    one operation per cycle, never stalls
//   out_valid, y         fp32 result, LATENCY cycles later
//
// Latency     : 6 clock cycles, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_sfu_exp (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [31:0] x,
    input  wire         gelu,

    output logic        out_valid,
    output logic [31:0] y
);

  logic               t_valid;
  logic signed [27:0] t;

  tfa_sfu_exparg u_arg (
    .clk      (clk),
    .rst_n    (rst_n),
    .in_valid (in_valid),
    .x        (x),
    .gelu     (gelu),
    .t_valid  (t_valid),
    .t        (t)
  );

  tfa_sfu_exp2 u_exp2 (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (t_valid),
    .t         (t),
    .out_valid (out_valid),
    .y         (y)
  );

endmodule

`default_nettype wire
