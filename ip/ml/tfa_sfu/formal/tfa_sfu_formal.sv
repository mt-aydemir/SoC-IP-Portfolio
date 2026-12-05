//=============================================================================
// Module      : tfa_sfu_formal
// Category    : ml
// Description : Formal property wrapper for tfa_sfu.
//
// The cocotb suite runs EXP and GELU over every bf16 input and RECIP and
// RSQRT over every table segment against the golden model. This proof adds
// what must hold for every one of the 2^32 fp32 inputs of every function:
//
//   SHAPE    no result is Inf, NaN or subnormal
//   EXP      the result is positive and normal; EXP(+-0) = 1 exactly
//   RECIP    the sign is the operand's; RECIP(+-0) = +-max; the reciprocal
//            of a power of two in range is exact
//   RSQRT    domain is set exactly for zero and negative operands, and the
//            result is then +max; otherwise it is positive and normal; the
//            reciprocal square root of 4^k is exactly 2^-k
//   GELU     the sign is the operand's and |GELU(x)| <= |x|, since the
//            sigmoid factor is a reciprocal of 1 + g with g >= 0
//   TIMING   out_valid is in_valid LATENCY = 13 cycles late, and domain is
//            never set by EXP, RECIP or GELU
//
// The block is a feed-forward pipeline; k-induction closes at a depth just
// past its latency, with the wrapper's own thirteen-cycle copy of the
// operation as the reference.
//
// Covers: an EXP at the bottom of its clamp, a RECIP that flushes to zero, a
// domain error, a GELU of a large negative value that comes out as -0.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_sfu_formal (
    input wire        clk,
    input wire        rst_n,
    input wire        in_valid,
    input wire [1:0]  func,
    input wire [31:0] x
);

  localparam int unsigned LATENCY = 13;

  logic        out_valid, domain;
  logic [31:0] y;

  tfa_sfu dut (
      .clk(clk), .rst_n(rst_n), .in_valid(in_valid), .func(func), .x(x),
      .out_valid(out_valid), .y(y), .domain(domain));

  //---------------------------------------------------------------------------
  // Reference: the operation issued LATENCY cycles ago
  //---------------------------------------------------------------------------
  logic [LATENCY-1:0] v;
  logic [1:0]         f_d [LATENCY];
  logic [31:0]        x_d [LATENCY];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[LATENCY-2:0], in_valid};
    end
  end

  always_ff @(posedge clk) begin
    f_d[0] <= func;
    x_d[0] <= x;
    for (int k = 1; k < LATENCY; k++) begin
      f_d[k] <= f_d[k-1];
      x_d[k] <= x_d[k-1];
    end
  end

  logic [1:0]  f;
  logic [31:0] xo;
  logic [7:0]  ex;
  logic        x_zero, x_normal;
  logic signed [9:0] half_e;      // floor((ex - 127) / 2)

  always_comb begin
    f  = f_d[LATENCY-1];
    xo = x_d[LATENCY-1];
    ex = xo[30:23];
    x_zero   = (ex == 8'd0);
    x_normal = (ex != 8'd0) && (ex != 8'hFF);
    half_e   = ($signed({2'b00, ex}) - 10'sd127) >>> 1;
  end

  //---------------------------------------------------------------------------
  // Properties
  //---------------------------------------------------------------------------
  initial assume (!rst_n);

  always @(*) begin
    if (rst_n) begin
      assert (out_valid == v[LATENCY-1]);
    end
    if (rst_n && out_valid) begin
      // SHAPE
      assert (y[30:23] != 8'hFF);
      if (y[30:23] == 8'd0) assert (y[22:0] == 23'd0);
      if (f != 2'd2) assert (!domain);

      case (f)
        2'd0: begin  // EXP
          assert (!y[31] && y[30:23] != 8'd0);
          if (x_zero) assert (y == 32'h3F80_0000);
        end
        2'd1: begin  // RECIP
          assert (y[31] == xo[31]);
          if (x_zero) assert (y[30:0] == 31'h7F7F_FFFF);
          if (xo[22:0] == 23'd0 && ex >= 8'd2 && ex <= 8'd253) begin
            assert (y[30:0] == {8'(8'd254 - ex), 23'd0});
          end
        end
        2'd2: begin  // RSQRT
          assert (domain == (x_zero || xo[31]));
          if (domain) begin
            assert (y == 32'h7F7F_FFFF);
          end else begin
            assert (!y[31] && y[30:23] != 8'd0);
          end
          // x = 4^k = 2^(2k): ex odd, fraction zero -> 2^-k exactly
          if (!xo[31] && xo[22:0] == 23'd0 && x_normal && ex[0]) begin
            assert (y == {1'b0, 8'(10'sd127 - half_e), 23'd0});
          end
        end
        default: begin  // GELU
          assert (y[31] == xo[31]);
          if (x_normal) assert (y[30:0] <= {xo[30:16], 16'h0});
        end
      endcase
    end
  end

  always @(*) begin
    if (rst_n && out_valid) begin
      cover (f == 2'd0 && y[30:23] == 8'd1);
      cover (f == 2'd1 && y[30:0] == 31'd0 && !x_zero);
      cover (f == 2'd2 && domain);
      cover (f == 2'd3 && y == 32'h8000_0000);
    end
  end

endmodule

`default_nettype wire
