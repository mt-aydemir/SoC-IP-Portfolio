//=============================================================================
// Module      : tfa_fp_cvt
// Category    : ml
// Description : The conversions and the comparison of tfa float:
//
//   op  name   operation
//   0   F2BF   y = {bf16(a), 16'h0}      fp32 -> bf16, round to nearest even
//   1   I2F    y = fp32(a)               a read as int32, round to nearest even
//   2   F2I8   y = sext(sat8(rne(a) + zp))   quantise; zp = b[7:0], signed
//   3   MAX    y = b if b > a numerically, else a (both canonicalised)
//
// All follow the tfa float rules: subnormal inputs read as signed zero,
// exponent 255 reads as +-max finite, results never Inf or NaN.
//
// F2I8 rounds ties to even. The rounded integer is clamped to +-1024 before
// the zero point is added; any value that large saturates the int8 anyway,
// so this equals the specification's wider clamp.
//
// Interfaces
//   clk / rst_n              single clock, active-low asynchronous reset
//   in_valid, op, a, b       one operation per cycle, never stalls
//   out_valid, y             result, LATENCY cycles later
//
// Latency     : 2 clock cycles, fully pipelined
// Throughput  : one operation per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_fp_cvt (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         in_valid,
    input  wire  [1:0]  op,
    input  wire  [31:0] a,
    input  wire  [31:0] b,

    output logic        out_valid,
    output logic [31:0] y
);

  localparam logic [1:0] OP_F2BF = 2'd0;
  localparam logic [1:0] OP_I2F  = 2'd1;
  localparam logic [1:0] OP_MAX  = 2'd3;   // op 2 (F2I8) is the default path

  //---------------------------------------------------------------------------
  // Canonical operands
  //---------------------------------------------------------------------------
  logic        a_zero, b_zero;
  logic [7:0]  ea;
  logic [23:0] ma;
  logic [31:0] ca, cb;     // canonical bit patterns

  always_comb begin
    a_zero = (a[30:23] == 8'd0);
    b_zero = (b[30:23] == 8'd0);
    ea = (a[30:23] == 8'hFF) ? 8'd254 : a[30:23];
    ma = (a[30:23] == 8'hFF) ? 24'hFF_FFFF : {1'b1, a[22:0]};
    ca = a_zero ? {a[31], 31'd0} :
         ((a[30:23] == 8'hFF) ? {a[31], 31'h7F7F_FFFF} : a);
    cb = b_zero ? {b[31], 31'd0} :
         ((b[30:23] == 8'hFF) ? {b[31], 31'h7F7F_FFFF} : b);
  end

  //---------------------------------------------------------------------------
  // Stage 1
  //---------------------------------------------------------------------------
  // I2F: magnitude and leading one
  logic [31:0] imag;
  logic [4:0]  ilead;
  logic [31:0] inorm;

  always_comb begin
    imag = a[31] ? (~a + 32'd1) : a;   // 2^31 for INT32_MIN, still correct
    ilead = 5'd0;
    for (int i = 0; i < 32; i++) begin
      if (imag[i]) begin
        ilead = 5'(i);
      end
    end
    inorm = imag << (5'd31 - ilead);
  end

  // F2I8: |a| = ma * 2^(ea - 150); integer part and round bits
  // fx[47:35] is always zero: |a| < 1024 on this path.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [47:0] fx;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [10:0] qmag;       // |rne(a)|, clamped to 1024
  logic signed [11:0] qval;
  logic signed [12:0] qzp;
  logic [7:0]  q8;

  always_comb begin
    fx   = 48'd0;
    qmag = 11'd0;
    if (a_zero || ea < 8'd126) begin
      qmag = 11'd0;                       // |a| < 0.5
    end else if (ea >= 8'd137) begin
      qmag = 11'd1024;                    // |a| >= 1024
    end else begin
      // shift 150 - ea in [14, 24]: integer part in fx[47:24]
      fx = {ma, 24'd0} >> (8'd150 - ea);
      qmag = fx[34:24] + {10'd0, fx[23] && ((|fx[22:0]) || fx[24])};
    end
    qval = a[31] ? -$signed({1'b0, qmag}) : $signed({1'b0, qmag});
    qzp  = 13'(qval) + 13'($signed(b[7:0]));
    if (qzp > 13'sd127) begin
      q8 = 8'd127;
    end else if (qzp < -13'sd128) begin
      q8 = 8'h80;
    end else begin
      q8 = qzp[7:0];
    end
  end

  // MAX: order key of a canonical value; -0 and +0 compare equal
  logic signed [32:0] key_a, key_b;

  always_comb begin
    key_a = ca[31] ? -$signed({2'b00, ca[30:0]}) : $signed({2'b00, ca[30:0]});
    key_b = cb[31] ? -$signed({2'b00, cb[30:0]}) : $signed({2'b00, cb[30:0]});
  end

  logic        v1;
  logic [1:0]  op_q;
  logic        sign_q, zero_q;
  logic signed [10:0] exp_q;
  logic [31:0] mant_q;     // normalised significand for the rounder
  logic [31:0] direct_q;   // F2I8 and MAX results, already final

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v1 <= 1'b0;
    end else begin
      v1 <= in_valid;
    end
  end

  always_ff @(posedge clk) begin
    op_q <= op;
    if (op == OP_I2F) begin
      sign_q <= a[31];
      zero_q <= (a == 32'd0);
      exp_q  <= 11'sd127 + $signed({6'd0, ilead});
      mant_q <= inorm;
    end else begin
      sign_q <= a[31];
      zero_q <= a_zero;
      exp_q  <= $signed({3'd0, ea});
      mant_q <= {ma, 8'd0};
    end
    direct_q <= (op == OP_MAX) ? ((key_b > key_a) ? cb : ca)
                               : {{24{q8[7]}}, q8};
  end

  //---------------------------------------------------------------------------
  // Stage 2: round (F2BF to 8 bits, I2F to 24) or pass through
  //---------------------------------------------------------------------------
  logic [31:0] y_bf16, y_fp32;

  tfa_fp_round #(.W(32), .PREC(8)) u_round_bf16 (
    .sign (sign_q),
    .zero (zero_q),
    .exp  (exp_q),
    .mant (mant_q),
    .y    (y_bf16)
  );

  tfa_fp_round #(.W(32), .PREC(24)) u_round_fp32 (
    .sign (sign_q),
    .zero (zero_q),
    .exp  (exp_q),
    .mant (mant_q),
    .y    (y_fp32)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      out_valid <= 1'b0;
    end else begin
      out_valid <= v1;
    end
  end

  always_ff @(posedge clk) begin
    case (op_q)
      OP_F2BF: y <= y_bf16;
      OP_I2F:  y <= y_fp32;
      default: y <= direct_q;
    endcase
  end

endmodule

`default_nettype wire
