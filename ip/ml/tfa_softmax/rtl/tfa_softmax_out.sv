//=============================================================================
// Module      : tfa_softmax_out
// Category    : ml
// Description : Pass 2 of the online softmax (tfa_softmax specification,
//               section 4.4): for every element of a stored row,
//
//   p = bf16(EXP2(t - K * 2^16) x R)     kept elements
//   p = +0                               masked elements
//
// with K and R the row's integer maximum and bf16 reciprocal sum. K and R
// enter with every beat and travel down the pipeline, so beats of two rows
// may follow each other directly. For a beat entering in cycle 0:
//
//   cycles 0-3    tfa_sfu_exparg: t (combinational in cycle 3)
//   cycle  4      t registered; t - K * 2^16 formed
//   cycles 5-7    tfa_sfu_exp2
//   cycles 8-9    tfa_fp_mul: e x R
//   cycles 10-11  tfa_fp_cvt F2BF
//   cycle  12     masked elements zeroed; registered, visible in cycle 13
//
// Interfaces
//   clk / rst_n                     single clock, active-low asynchronous reset
//   in_valid, in_x, in_keep,        a beat of a stored row, its row's K and R
//   in_last, in_k, in_r
//   out_valid, out_data, out_keep,  the beat's probabilities, LATENCY later
//   out_last
//
// Latency     : 13 clock cycles, fully pipelined, never stalls
// Throughput  : one beat per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_softmax_out #(
    parameter int unsigned LANES = 8
) (
    input  wire                     clk,
    input  wire                     rst_n,

    input  wire                     in_valid,
    input  wire  [16*LANES-1:0]     in_x,
    input  wire  [LANES-1:0]        in_keep,
    input  wire                     in_last,
    input  wire  signed [7:0]       in_k,
    input  wire  [15:0]             in_r,

    output logic                    out_valid,
    output logic [16*LANES-1:0]     out_data,
    output logic [LANES-1:0]        out_keep,
    output logic                    out_last
);

  localparam int unsigned LATENCY = 13;

  //---------------------------------------------------------------------------
  // Beat side information: valid, keep, last to cycle 13; K to cycle 4;
  // R to cycle 8
  //---------------------------------------------------------------------------
  logic [LATENCY-1:0] v;
  logic [LANES-1:0]   keep_d [LATENCY];
  logic               last_d [LATENCY];
  logic signed [7:0]  k_d    [4];
  logic [15:0]        r_d    [8];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[LATENCY-2:0], in_valid};
    end
  end

  always_ff @(posedge clk) begin
    keep_d[0] <= in_keep;
    last_d[0] <= in_last;
    for (int unsigned i = 1; i < LATENCY; i++) begin
      keep_d[i] <= keep_d[i-1];
      last_d[i] <= last_d[i-1];
    end
    k_d[0] <= in_k;
    for (int unsigned i = 1; i < 4; i++) begin
      k_d[i] <= k_d[i-1];
    end
    r_d[0] <= in_r;
    for (int unsigned i = 1; i < 8; i++) begin
      r_d[i] <= r_d[i-1];
    end
  end

  assign out_valid = v[LATENCY-1];
  assign out_keep  = keep_d[LATENCY-1];
  assign out_last  = last_d[LATENCY-1];

  //---------------------------------------------------------------------------
  // Lanes
  //---------------------------------------------------------------------------
  for (genvar l = 0; l < LANES; l++) begin : g_lane

    // Cycles 0-3: the argument
    /* verilator lint_off UNUSEDSIGNAL */
    logic               t_valid;    // equals v[2]
    /* verilator lint_on UNUSEDSIGNAL */
    logic signed [27:0] t;

    tfa_sfu_exparg u_arg (
      .clk      (clk),
      .rst_n    (rst_n),
      .in_valid (in_valid),
      .x        ({in_x[16*l +: 16], 16'h0}),
      .gelu     (1'b0),
      .t_valid  (t_valid),
      .t        (t)
    );

    // Cycle 4: t - K * 2^16
    logic signed [27:0] t4, arg5;

    always_ff @(posedge clk) begin
      t4   <= t;
      arg5 <= t4 - $signed({{4{k_d[3][7]}}, k_d[3], 16'h0});
    end

    // Cycles 5-7: EXP2
    logic        e_v;
    logic [31:0] e;

    tfa_sfu_exp2 u_exp2 (
      .clk       (clk),
      .rst_n     (rst_n),
      .in_valid  (v[4]),
      .t         (arg5),
      .out_valid (e_v),
      .y         (e)
    );

    // Cycles 8-9: times R
    logic        m_v;
    logic [31:0] m;

    tfa_fp_mul u_mul (
      .clk       (clk),
      .rst_n     (rst_n),
      .in_valid  (e_v),
      .a         (e),
      .b         (r_d[7]),
      .out_valid (m_v),
      .y         (m)
    );

    // Cycles 10-11: to bf16
    /* verilator lint_off UNUSEDSIGNAL */
    logic        c_v;              // equals v[11]
    logic [31:0] c;                // F2BF leaves the low half zero
    /* verilator lint_on UNUSEDSIGNAL */

    tfa_fp_cvt u_cvt (
      .clk       (clk),
      .rst_n     (rst_n),
      .in_valid  (m_v),
      .op        (2'd0),
      .a         (m),
      .b         (32'd0),
      .out_valid (c_v),
      .y         (c)
    );

    // Cycle 12: masked elements are +0
    always_ff @(posedge clk) begin
      out_data[16*l +: 16] <= keep_d[11][l] ? c[31:16] : 16'h0;
    end

  end

endmodule

`default_nettype wire
