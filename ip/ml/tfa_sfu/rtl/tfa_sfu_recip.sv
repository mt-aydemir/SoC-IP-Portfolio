//=============================================================================
// Module      : tfa_sfu_recip
// Category    : ml
// Description : 1/x and 1/sqrt(x) by table and linear interpolation, in the
//               fixed point of the tfm_accel specification (section 6.2).
//
// Write |x| = m * 2^e with m in [1, 2). The top six fraction bits of m pick
// a segment, the next ten interpolate between its two Q1.16 table entries,
// and the interpolated value m' in [2^15, 2^16] is the significand of the
// result:
//
//   RECIP   +-m' * 2^(-e - 16)            table 1/m
//   RSQRT     m' * 2^(-floor(e/2) - 16)   table 1/sqrt(m) for even e,
//                                         1/sqrt(2m) for odd e
//
// m' has at most 17 significant bits, so packing it is exact; the only
// adjustment is the tfa float flush, which a reciprocal of a value near the
// top of the range can need. RECIP(+-0) = +-max finite. RSQRT of zero or of
// a negative value is +max finite with `domain` set.
//
// Interfaces
//   clk / rst_n              single clock, active-low asynchronous reset
//   in_valid, x, rsqrt       one operation per cycle, never stalls
//   out_valid, y, domain     result, LATENCY cycles later
//
// Latency     : 2 clock cycles, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_sfu_recip (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [31:0] x,
    input  wire         rsqrt,

    output logic        out_valid,
    output logic [31:0] y,
    output logic        domain
);

  logic [1:0] v;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[0], in_valid};
    end
  end
  assign out_valid = v[1];

  //---------------------------------------------------------------------------
  // Stage 1: decompose and look up
  //---------------------------------------------------------------------------
  logic        zero;
  logic [7:0]  ex;
  // frac[6:0] lies below the interpolation's ten bits and is not used.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [22:0] frac;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]  sel;
  logic [17:0] tab_y0, tab_y1;

  always_comb begin
    zero = (x[30:23] == 8'd0);
    ex   = (x[30:23] == 8'hFF) ? 8'd254 : x[30:23];
    frac = (x[30:23] == 8'hFF) ? 23'h7F_FFFF : x[22:0];
    // e = ex - 127 is odd exactly when ex is even
    sel  = !rsqrt ? 2'd1 : (ex[0] ? 2'd2 : 2'd3);
  end

  /* verilator lint_off PINCONNECTEMPTY */
  // The fixed-point constants are the EXP path's; this block does not use them.
  tfa_sfu_tables u_tables (
    .sel        (sel),
    .idx        (frac[22:17]),
    .y0         (tab_y0),
    .y1         (tab_y1),
    .log2e_q24  (),
    .gelu_c_q24 ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  logic        sign_q, zero_q, rsqrt_q;
  logic [7:0]  ex_q;
  logic [17:0] y0_q;
  logic signed [18:0] diff_q;
  logic [9:0]  r_q;

  always_ff @(posedge clk) begin
    sign_q  <= x[31];
    zero_q  <= zero;
    rsqrt_q <= rsqrt;
    ex_q    <= ex;
    y0_q    <= tab_y0;
    // The segment's slope, here rather than in stage 2: there it put a
    // carry chain in front of the multiplier (on the K26, the last path
    // over 5 ns in the vector unit).
    diff_q  <= $signed({1'b0, tab_y1}) - $signed({1'b0, tab_y0});
    r_q     <= frac[16:7];
  end

  //---------------------------------------------------------------------------
  // Stage 2: interpolate and pack
  //---------------------------------------------------------------------------
  logic signed [29:0] step;
  // m is in [2^15, 2^16]: bit 15 is the implied leading one unless m[16].
  /* verilator lint_off UNUSEDSIGNAL */
  logic [16:0]        m;
  /* verilator lint_on UNUSEDSIGNAL */
  logic signed [9:0]  e_unb, half_e, biased;
  logic [22:0]        mfrac;
  logic [31:0]        y_d;
  logic               domain_d;

  always_comb begin
    step   = (30'(diff_q) * $signed({1'b0, r_q}) + 30'sd512) >>> 10;
    m      = 17'(30'($signed({1'b0, y0_q})) + step);
    mfrac  = m[16] ? 23'd0 : {m[14:0], 8'd0};
    e_unb  = $signed({2'b00, ex_q}) - 10'sd127;
    half_e = e_unb >>> 1;                         // floor(e / 2)

    domain_d = 1'b0;
    if (!rsqrt_q) begin
      biased = (m[16] ? 10'sd127 : 10'sd126) - e_unb;
      if (zero_q) begin
        y_d = {sign_q, 31'h7F7F_FFFF};
      end else if (biased <= 10'sd0) begin
        y_d = {sign_q, 31'd0};                    // flushed
      end else begin
        y_d = {sign_q, biased[7:0], mfrac};
      end
    end else begin
      biased = (m[16] ? 10'sd127 : 10'sd126) - half_e;
      if (zero_q || sign_q) begin
        y_d = 32'h7F7F_FFFF;
        domain_d = 1'b1;
      end else begin
        y_d = {1'b0, biased[7:0], mfrac};
      end
    end
  end

  always_ff @(posedge clk) begin
    y      <= y_d;
    domain <= domain_d;
  end

endmodule

`default_nettype wire
