//=============================================================================
// Module      : tfa_sfu_exp2
// Category    : ml
// Description : 2^t for a signed Q8.16 argument, EXP2 steps 1-5 of the
//               tfm_accel specification (section 6.2): clamp to
//               [-126, 127], split into n and the fraction, 64-segment
//               table with linear interpolation, pack m * 2^(n-16).
//
// Stage 1  clamp and split (t arrives combinationally, see tfa_sfu_exparg).
// Stage 2  the two table entries bounding the fraction's segment are read.
// Stage 3  linear interpolation gives m in [2^16, 2^17), and the result
//          m * 2^(n-16) is packed. With n in [-126, 127] it is always a
//          normal number and needs no rounding.
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   in_valid, t          one operation per cycle, never stalls
//   out_valid, y         fp32 result, LATENCY cycles later
//
// Latency     : 3 clock cycles, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_sfu_exp2 (
    input  wire                clk,
    input  wire                rst_n,

    input  wire                in_valid,
    input  wire  signed [27:0] t,

    output logic               out_valid,
    output logic [31:0]        y
);

  logic [2:0] v;   // valid after stage 1..3

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[1:0], in_valid};
    end
  end
  assign out_valid = v[2];

  logic [17:0] tab_y0, tab_y1;

  //---------------------------------------------------------------------------
  // Stage 1: clamp to [-126, 127], split into n and the fraction's segment
  // and position. The input is combinational from the producer's last
  // register (tfa_sfu_exparg's rounding), as in tfa_sfu_exp's stage 3.
  //---------------------------------------------------------------------------
  // t2c is clamped to [-126, 127] * 2^16: bits 27:24 are only sign copies.
  /* verilator lint_off UNUSEDSIGNAL */
  logic signed [27:0] t2c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic signed [7:0]  n_q;
  logic [5:0]         idx_q;
  logic [9:0]         r_q;

  always_comb begin
    if (t < -28'sd8257536) begin          // -126 * 2^16
      t2c = -28'sd8257536;
    end else if (t > 28'sd8323072) begin  // 127 * 2^16
      t2c = 28'sd8323072;
    end else begin
      t2c = t;
    end
  end

  always_ff @(posedge clk) begin
    n_q   <= t2c[23:16];
    idx_q <= t2c[15:10];
    r_q   <= t2c[9:0];
  end

  //---------------------------------------------------------------------------
  // Stage 2: table lookup
  //---------------------------------------------------------------------------
  /* verilator lint_off PINCONNECTEMPTY */
  tfa_sfu_tables u_tables (
    .sel        (2'd0),
    .idx        (idx_q),
    .y0         (tab_y0),
    .y1         (tab_y1),
    .log2e_q24  (),
    .gelu_c_q24 ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  logic [17:0]       e0_q, e1_q;
  logic [9:0]        r4_q;
  logic signed [7:0] n4_q;

  always_ff @(posedge clk) begin
    e0_q <= tab_y0;
    e1_q <= tab_y1;
    r4_q <= r_q;
    n4_q <= n_q;
  end

  //---------------------------------------------------------------------------
  // Stage 3: interpolate and pack
  //---------------------------------------------------------------------------
  logic signed [18:0] diff;
  logic signed [29:0] step;
  logic [15:0]        m;         // m in [2^16, 2^17): bit 16 is implied
  logic [7:0]         biased;

  always_comb begin
    diff   = $signed({1'b0, e1_q}) - $signed({1'b0, e0_q});
    step   = (30'(diff) * $signed({1'b0, r4_q}) + 30'sd512) >>> 10;
    m      = 16'(30'($signed({1'b0, e0_q})) + step);
    biased = 8'(n4_q + 8'sd127);
  end

  always_ff @(posedge clk) begin
    y <= {1'b0, biased, m, 7'd0};
  end

endmodule

`default_nettype wire
