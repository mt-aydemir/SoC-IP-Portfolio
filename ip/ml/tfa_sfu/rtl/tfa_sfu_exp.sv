//=============================================================================
// Module      : tfa_sfu_exp
// Category    : ml
// Description : e^x, or the 2^(-1.702 log2(e) x) term of GELU, in the fixed
//               point of the tfm_accel specification (section 6.2).
//
//   gelu = 0:  y = EXP(x)    = EXP2(x * log2(e))
//   gelu = 1:  y = 2^(-1.702 * log2(e) * x)
//
// Stage 1  x (fp32) is clamped to [-87, 88] and converted to signed Q8.16,
//          rounding to nearest even.
// Stage 2  the product with the Q2.24 constant (+log2(e), or -1.702 log2(e)).
// Stage 3  the product is rounded back to Q8.16 (ties to even) and clamped
//          to [-126, 127]; its integer part n and fraction f separate.
// Stage 4  the two table entries bounding f's segment are read.
// Stage 5  linear interpolation gives m in [2^16, 2^17), and the result
//          m * 2^(n-16) is packed. With n in [-126, 127] it is always a
//          normal number and needs no rounding.
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   in_valid, x, gelu    one operation per cycle, never stalls
//   out_valid, y         fp32 result, LATENCY cycles later
//
// Latency     : 5 clock cycles, fully pipelined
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

  logic [4:0] v;   // valid after stage 1..5

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[3:0], in_valid};
    end
  end
  assign out_valid = v[4];

  //---------------------------------------------------------------------------
  // Stage 1: clamp and convert to Q8.16
  //---------------------------------------------------------------------------
  logic [7:0]  ex;
  logic [23:0] mx;
  logic [23:0] lim;          // 87 or 88 in Q8.16
  logic [4:0]  sh;           // right shift 134 - ex, 1..31
  logic [54:0] shifted;
  logic [23:0] q;
  logic        up;
  logic [24:0] tmag;         // |t| before the clamp, up to 2^24
  logic [23:0] tclamp;

  always_comb begin
    ex  = (x[30:23] == 8'hFF) ? 8'd254 : x[30:23];
    mx  = (x[30:23] == 8'hFF) ? 24'hFF_FFFF : {1'b1, x[22:0]};
    lim = x[31] ? 24'(87 << 16) : 24'(88 << 16);
    sh  = 5'(8'd134 - ex);
    shifted = {mx, 31'd0} >> sh;
    q   = shifted[54:31];
    up  = shifted[30] && ((|shifted[29:0]) || q[0]);
    if (x[30:23] == 8'd0 || ex < 8'd103) begin
      tmag = 25'd0;                        // |x| < 2^-24 rounds to 0
    end else if (ex >= 8'd134) begin
      tmag = {1'b0, mx};                   // >= 128: beyond either clamp
    end else begin
      tmag = {1'b0, q} + {24'd0, up};
    end
    tclamp = (tmag > {1'b0, lim}) ? lim : tmag[23:0];
  end

  logic signed [24:0] t_q;
  logic               gelu1;

  always_ff @(posedge clk) begin
    t_q   <= x[31] ? -$signed({1'b0, tclamp}) : $signed({1'b0, tclamp});
    gelu1 <= gelu;
  end

  //---------------------------------------------------------------------------
  // Stage 2: times the Q2.24 constant
  //---------------------------------------------------------------------------
  logic [17:0] tab_y0, tab_y1;
  logic [25:0] log2e_q24, gelu_c_q24;
  logic signed [26:0] k;
  logic signed [51:0] p_q;

  assign k = gelu1 ? -$signed({1'b0, gelu_c_q24}) : $signed({1'b0, log2e_q24});

  always_ff @(posedge clk) begin
    p_q <= 52'(t_q * k);   // both signed: exact in the assignment context
  end

  //---------------------------------------------------------------------------
  // Stage 3: round to Q8.16, clamp, split
  //---------------------------------------------------------------------------
  logic signed [27:0] p_int;   // floor(p / 2^24)
  logic [23:0]        p_rem;
  logic               p_up;
  logic signed [27:0] t2;
  // t2c is clamped to [-126, 127] * 2^16: bits 27:24 are only sign copies.
  /* verilator lint_off UNUSEDSIGNAL */
  logic signed [27:0] t2c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic signed [7:0]  n_q;
  logic [5:0]         idx_q;
  logic [9:0]         r_q;

  always_comb begin
    p_int = p_q[51:24];
    p_rem = p_q[23:0];
    p_up  = (p_rem > 24'h80_0000) || (p_rem == 24'h80_0000 && p_int[0]);
    t2    = p_int + $signed({27'd0, p_up});
    if (t2 < -28'sd8257536) begin          // -126 * 2^16
      t2c = -28'sd8257536;
    end else if (t2 > 28'sd8323072) begin  // 127 * 2^16
      t2c = 28'sd8323072;
    end else begin
      t2c = t2;
    end
  end

  always_ff @(posedge clk) begin
    n_q   <= t2c[23:16];
    idx_q <= t2c[15:10];
    r_q   <= t2c[9:0];
  end

  //---------------------------------------------------------------------------
  // Stage 4: table lookup
  //---------------------------------------------------------------------------
  tfa_sfu_tables u_tables (
    .sel        (2'd0),
    .idx        (idx_q),
    .y0         (tab_y0),
    .y1         (tab_y1),
    .log2e_q24  (log2e_q24),
    .gelu_c_q24 (gelu_c_q24)
  );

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
  // Stage 5: interpolate and pack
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
