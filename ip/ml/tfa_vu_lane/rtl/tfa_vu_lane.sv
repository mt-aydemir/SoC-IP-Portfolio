//=============================================================================
// Module      : tfa_vu_lane
// Category    : ml
// Description : One lane of the tfm_accel vector unit: the per-element
//               arithmetic of every vector and scalar command (specification
//               section 7.5), as one fixed chain of tfa float units.
//
//   stage   unit          cycles   used by
//   A       tfa_fp_add    1-2      ADD SUB ADDS EXP SSQ SADD
//   B       tfa_fp_cvt    3-4      SSQ (narrow t), DEQ (int -> fp), SMUL (narrow sM)
//   C       tfa_sfu       5-15     EXP GELU SRECIP SRSQRT
//   D       tfa_fp_mul    16-17    MUL MULS SSQ QUANT DEQ SMUL
//   E       tfa_fp_cvt    18-19    narrow to bf16, or quantise to int8
//
// A stage an operation does not use passes its value through a delay of the
// same length, so every operation takes LATENCY = 19 cycles and results come
// out in order.
//
//   op  name    y (per element)                         E
//   0   ADD     a + b                                   bf16
//   1   SUB     a - b                                   bf16
//   2   MUL     a x b                                   bf16
//   3   ADDS    a + sk                                  bf16
//   4   MULS    sk x a                                  bf16
//   5   EXP     EXP(a - sk)                             bf16
//   6   GELU    GELU(a)                                 bf16
//   7   PASS    a, as fp32 (VMAXR, VSUMR operand)       fp32
//   8   SSQ     t x t, t = bf16(a - sj) (VSSQR)         fp32
//   9   QUANT   sat8(rne(sk x a) + zp)                  int8 in y[7:0]
//   10  DEQ     sk x bf16(a8 - zp)                      bf16
//   11  SADD    sk + sj                                 fp32
//   12  SMUL    sk x bf16(sj)                           fp32
//   13  SRECIP  RECIP(sk)                               fp32
//   14  SRSQRT  RSQRT(sk), domain                       fp32
//
// a and b are bf16 elements, a8 an int8 element; bf16 results are returned
// in y[31:16]. op, sk, sj and zp are command-static: the vector unit holds
// them for the whole command and until the pipeline has drained, so they are
// not carried down the pipeline with each element.
//
// Interfaces
//   clk / rst_n              single clock, active-low asynchronous reset
//   op, sk, sj, zp           the command, static while elements are in flight
//   in_valid, a, b, a8       one element per cycle, never stalls
//   out_valid, y, domain     result, LATENCY cycles later
//
// Latency     : 19 clock cycles for every operation, fully pipelined
// Throughput  : one element per cycle
// Reset       : only the valid pipeline is reset; the data path is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_vu_lane (
    input  wire         clk,
    input  wire         rst_n,

    input  wire  [3:0]  op,
    input  wire  [31:0] sk,
    input  wire  [31:0] sj,
    input  wire  [7:0]  zp,

    input  wire         in_valid,
    input  wire  [15:0] a,
    input  wire  [15:0] b,
    input  wire  [7:0]  a8,

    output logic        out_valid,
    output logic [31:0] y,
    output logic        domain
);

  localparam int unsigned LATENCY = 19;

  localparam logic [3:0] L_ADD = 4'd0, L_SUB = 4'd1, L_MUL = 4'd2, L_ADDS = 4'd3,
                         L_MULS = 4'd4, L_EXP = 4'd5, L_GELU = 4'd6,
                         L_SSQ = 4'd8, L_QUANT = 4'd9, L_DEQ = 4'd10,
                         L_SADD = 4'd11, L_SMUL = 4'd12, L_SRECIP = 4'd13,
                         L_SRSQRT = 4'd14;

  //---------------------------------------------------------------------------
  // Decode (static for the command)
  //---------------------------------------------------------------------------
  logic use_a, use_b, use_c, use_d, use_e, scalar_op;
  logic [1:0] sfu_func;

  always_comb begin
    scalar_op = (op >= L_SADD);
    use_a = (op == L_ADD) || (op == L_SUB) || (op == L_ADDS) || (op == L_EXP)
            || (op == L_SSQ) || (op == L_SADD);
    use_b = (op == L_SSQ) || (op == L_DEQ) || (op == L_SMUL);
    use_c = (op == L_EXP) || (op == L_GELU) || (op == L_SRECIP) || (op == L_SRSQRT);
    use_d = (op == L_MUL) || (op == L_MULS) || (op == L_SSQ) || (op == L_QUANT)
            || (op == L_DEQ) || (op == L_SMUL);
    use_e = (op <= L_GELU) || (op == L_QUANT) || (op == L_DEQ);
    case (op)
      L_EXP:    sfu_func = 2'd0;
      L_SRECIP: sfu_func = 2'd1;
      L_SRSQRT: sfu_func = 2'd2;
      default:  sfu_func = 2'd3;   // GELU
    endcase
  end

  //---------------------------------------------------------------------------
  // Valid pipeline
  //---------------------------------------------------------------------------
  logic [LATENCY:1] v;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v <= '0;
    end else begin
      v <= {v[LATENCY-1:1], in_valid};
    end
  end
  assign out_valid = v[LATENCY];

  //---------------------------------------------------------------------------
  // Stage A (cycles 1-2): adder
  //---------------------------------------------------------------------------
  logic [31:0] r0, qa, a_y;
  logic [31:0] r0_d [1:2];
  logic [7:0]  a8_d [1:2];
  logic [15:0] b_d  [1:15];
  logic        a_v;

  always_comb begin
    r0 = scalar_op ? sk : {a, 16'h0};
    case (op)
      L_ADD:   qa = {b, 16'h0};
      L_SUB:   qa = {~b[15], b[14:0], 16'h0};
      L_ADDS:  qa = sk;
      L_EXP:   qa = {~sk[31], sk[30:0]};
      L_SSQ:   qa = {~sj[31], sj[30:0]};
      default: qa = sj;                       // SADD
    endcase
  end

  tfa_fp_add u_add (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (in_valid && use_a),
    .a         (r0),
    .b         (qa),
    .out_valid (a_v),
    .y         (a_y)
  );

  always_ff @(posedge clk) begin
    r0_d[1] <= r0;
    r0_d[2] <= r0_d[1];
    a8_d[1] <= a8;
    a8_d[2] <= a8_d[1];
    b_d[1]  <= b;
    for (int k = 2; k <= 15; k++) begin
      b_d[k] <= b_d[k-1];
    end
  end

  logic [31:0] r1;
  assign r1 = use_a ? a_y : r0_d[2];

  //---------------------------------------------------------------------------
  // Stage B (cycles 3-4): conversion
  //---------------------------------------------------------------------------
  logic [31:0] b_in, b_y;
  logic [1:0]  b_op;
  logic [31:0] r1_d [1:2];
  logic        b_v;
  logic signed [8:0] deq;

  always_comb begin
    deq = $signed({a8_d[2][7], a8_d[2]}) - $signed({zp[7], zp});
    case (op)
      L_DEQ:   begin b_op = 2'd1; b_in = 32'($signed(deq)); end   // I2F
      L_SMUL:  begin b_op = 2'd0; b_in = sj; end                  // F2BF
      default: begin b_op = 2'd0; b_in = r1; end                  // F2BF (SSQ)
    endcase
  end

  tfa_fp_cvt u_cvt_b (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (v[2] && use_b),
    .op        (b_op),
    .a         (b_in),
    .b         (32'd0),
    .out_valid (b_v),
    .y         (b_y)
  );

  always_ff @(posedge clk) begin
    r1_d[1] <= r1;
    r1_d[2] <= r1_d[1];
  end

  logic [31:0] r2;
  assign r2 = use_b ? b_y : r1_d[2];

  //---------------------------------------------------------------------------
  // Stage C (cycles 5-15): special functions
  //---------------------------------------------------------------------------
  logic [31:0] c_y;
  logic        c_v, c_dom;
  logic [31:0] r2_d [1:11];

  tfa_sfu u_sfu (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (v[4] && use_c),
    .func      (sfu_func),
    .x         (r2),
    .out_valid (c_v),
    .y         (c_y),
    .domain    (c_dom)
  );

  always_ff @(posedge clk) begin
    r2_d[1] <= r2;
    for (int k = 2; k <= 11; k++) begin
      r2_d[k] <= r2_d[k-1];
    end
  end

  logic [31:0] r3;
  assign r3 = use_c ? c_y : r2_d[11];

  //---------------------------------------------------------------------------
  // Stage D (cycles 16-17): multiplier
  //---------------------------------------------------------------------------
  logic [31:0] d_p, d_y;
  logic [15:0] d_q;
  logic [31:0] r3_d [1:2];
  logic [1:0]  dom_d;
  logic        d_v;

  always_comb begin
    case (op)
      L_MUL:   begin d_p = r3; d_q = b_d[15]; end
      L_SSQ:   begin d_p = r3; d_q = r3[31:16]; end
      default: begin d_p = sk; d_q = r3[31:16]; end   // MULS QUANT DEQ SMUL
    endcase
  end

  tfa_fp_mul u_mul (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (v[15] && use_d),
    .a         (d_p),
    .b         (d_q),
    .out_valid (d_v),
    .y         (d_y)
  );

  always_ff @(posedge clk) begin
    r3_d[1] <= r3;
    r3_d[2] <= r3_d[1];
    dom_d   <= {dom_d[0], c_dom && op == L_SRSQRT};
  end

  logic [31:0] r4;
  assign r4 = use_d ? d_y : r3_d[2];

  //---------------------------------------------------------------------------
  // Stage E (cycles 18-19): narrow to bf16, or quantise
  //---------------------------------------------------------------------------
  logic [31:0] e_y;
  logic [31:0] r4_d [1:2];
  logic [1:0]  e_dom;
  logic        e_v;

  tfa_fp_cvt u_cvt_e (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (v[17] && use_e),
    .op        ((op == L_QUANT) ? 2'd2 : 2'd0),
    .a         (r4),
    .b         ({24'd0, zp}),
    .out_valid (e_v),
    .y         (e_y)
  );

  always_ff @(posedge clk) begin
    r4_d[1] <= r4;
    r4_d[2] <= r4_d[1];
    e_dom   <= {e_dom[0], dom_d[1]};
  end

  assign y      = use_e ? e_y : r4_d[2];
  assign domain = e_dom[1];

  // The units' valids are implied by v and the static decode.
  logic unused_valids;
  assign unused_valids = a_v ^ b_v ^ c_v ^ d_v ^ e_v;

endmodule

`default_nettype wire
