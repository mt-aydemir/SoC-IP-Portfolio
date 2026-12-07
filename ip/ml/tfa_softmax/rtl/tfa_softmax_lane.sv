//=============================================================================
// Module      : tfa_softmax_lane
// Category    : ml
// Description : One lane of pass 1 of the online softmax (tfa_softmax
//               specification, section 4.2), with its partials and the
//               ports through which tfa_softmax_merge merges them in place.
//
// For every kept element: its base-2 argument t, the integer running
// maximum k of its partial and the partial sum
// d = SCALE2(d, k - k') + EXP2(t - k'). The lane holds four partials
// (sub-accumulators) in each of two banks; a row uses one bank, so the
// tail of a row can still be in the pipeline while the next row enters.
// For an element entering in cycle 0:
//
//   cycles 0-3   tfa_sfu_exparg: t in Q8.16 (combinational in cycle 3)
//   cycle  4     t registered; k' = max(k, floor(t)) read-modify-written;
//                t - k' * 2^16 and the shift k - k' formed
//   cycles 5-7   tfa_sfu_exp2: e = EXP2(t - k' * 2^16)
//   cycles 8-10  tfa_fp_add: d' = SCALE2(d, k - k') + e
//   cycle  11    d' written back; visible in cycle 12
//
// A partial is used once every four beats, so its next element reads d in
// cycle 12 at the earliest: the update loop needs no bypass.
//
// Merge port. The read request (bank, two slots) and the clear are
// registered here, so that the merge's control drives one register per
// lane rather than every partial of every lane: the generic library of the
// flow has a single drive strength and no buffering, and a net to all
// 2 * 4 * LANES partials would not meet timing. Read data follow the
// request by one cycle. Writes come from the merge's own registers and are
// performed at the next edge; a clear empties the bank (k = -128, d = +0)
// one cycle after it is presented.
//
// Interfaces
//   clk / rst_n                       single clock, active-low async reset
//   in_valid, in_keep, in_bank,       an element: valid (a stored beat),
//   in_sub, in_x                      kept, its bank, sub-accumulator, bf16
//   rq_bank, rq_a, rq_b               read request: two slots of one bank
//   ra_k, ra_d, rb_k, rb_d            the two partials, one cycle later
//   wr_en, wr_bank, wr_slot,          write one partial (merge result)
//   wr_k, wr_d
//   clr_valid, clr_bank               empty a bank
//
// Reset       : valid pipeline and both banks (to empty); not the data path
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_softmax_lane (
    input  wire                clk,
    input  wire                rst_n,

    input  wire                in_valid,
    input  wire                in_keep,
    input  wire                in_bank,
    input  wire  [1:0]         in_sub,
    input  wire  [15:0]        in_x,

    input  wire                rq_bank,
    input  wire  [1:0]         rq_a,
    input  wire  [1:0]         rq_b,
    output logic signed [7:0]  ra_k,
    output logic [31:0]        ra_d,
    output logic signed [7:0]  rb_k,
    output logic [31:0]        rb_d,

    input  wire                wr_en,
    input  wire                wr_bank,
    input  wire  [1:0]         wr_slot,
    input  wire  signed [7:0]  wr_k,
    input  wire  [31:0]        wr_d,

    input  wire                clr_valid,
    input  wire                clr_bank
);

  //---------------------------------------------------------------------------
  // Element side information to cycle 4
  //---------------------------------------------------------------------------
  logic [3:0] a_v;              // valid and kept, cycles 1..4
  logic [1:0] a_sub  [4];
  logic       a_bank [4];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      a_v <= '0;
    end else begin
      a_v <= {a_v[2:0], in_valid && in_keep};
    end
  end

  always_ff @(posedge clk) begin
    a_sub[0]  <= in_sub;
    a_bank[0] <= in_bank;
    for (int unsigned i = 1; i < 4; i++) begin
      a_sub[i]  <= a_sub[i-1];
      a_bank[i] <= a_bank[i-1];
    end
  end

  //---------------------------------------------------------------------------
  // Cycles 0-3: the argument
  //---------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  logic               t_valid;    // equals a_v[2]; the copy above is used
  /* verilator lint_on UNUSEDSIGNAL */
  logic signed [27:0] t;

  tfa_sfu_exparg u_arg (
    .clk      (clk),
    .rst_n    (rst_n),
    .in_valid (in_valid && in_keep),
    .x        ({in_x, 16'h0}),
    .gelu     (1'b0),
    .t_valid  (t_valid),
    .t        (t)
  );

  logic signed [27:0] t4;
  always_ff @(posedge clk) begin
    t4 <= t;
  end

  //---------------------------------------------------------------------------
  // Banks of partials: k the integer maximum, d the fp32 sum
  //---------------------------------------------------------------------------
  logic signed [7:0] k_r [2][4];
  logic [31:0]       d_r [2][4];

  // Cycle 4: k' = max(k, floor(t)), the argument and the shift
  logic              upd4;
  logic signed [7:0] n4, k_old, k_new;

  always_comb begin
    upd4  = a_v[3];
    n4    = t4[23:16];
    k_old = k_r[a_bank[3]][a_sub[3]];
    k_new = (n4 > k_old) ? n4 : k_old;
  end

  logic signed [27:0] arg5;
  logic signed [8:0]  sh5;     // k - k', in [-254, 0]
  logic               v5;
  logic [1:0]         sub5;
  logic               bank5;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v5 <= 1'b0;
    end else begin
      v5 <= upd4;
    end
  end

  always_ff @(posedge clk) begin
    arg5  <= t4 - $signed({{4{k_new[7]}}, k_new, 16'h0});
    sh5   <= $signed({k_old[7], k_old}) - $signed({k_new[7], k_new});
    sub5  <= a_sub[3];
    bank5 <= a_bank[3];
  end

  // Cycles 5-7: e = EXP2(t - k')
  logic        e_v;
  logic [31:0] e;

  tfa_sfu_exp2 u_exp2 (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (v5),
    .t         (arg5),
    .out_valid (e_v),
    .y         (e)
  );

  logic signed [8:0] sh_d   [3];
  logic [1:0]        sub_d  [3];
  logic              bank_d [3];

  always_ff @(posedge clk) begin
    sh_d[0]   <= sh5;
    sub_d[0]  <= sub5;
    bank_d[0] <= bank5;
    for (int unsigned i = 1; i < 3; i++) begin
      sh_d[i]   <= sh_d[i-1];
      sub_d[i]  <= sub_d[i-1];
      bank_d[i] <= bank_d[i-1];
    end
  end

  // Cycle 8: SCALE2(d, k - k') into the adder
  logic [31:0]       d_cur, d_scaled;
  logic signed [9:0] e_new;

  always_comb begin
    d_cur = d_r[bank_d[2]][sub_d[2]];
    e_new = $signed({2'b00, d_cur[30:23]}) + $signed({sh_d[2][8], sh_d[2]});
    if (d_cur[30:23] == 8'd0 || e_new < 10'sd1) begin
      d_scaled = 32'd0;
    end else begin
      d_scaled = {d_cur[31], e_new[7:0], d_cur[22:0]};
    end
  end

  logic        s_v;
  logic [31:0] s;

  tfa_fp_add u_add (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (e_v),
    .a         (d_scaled),
    .b         (e),
    .out_valid (s_v),
    .y         (s)
  );

  logic [1:0] sub_w  [3];
  logic       bank_w [3];

  always_ff @(posedge clk) begin
    sub_w[0]  <= sub_d[2];
    bank_w[0] <= bank_d[2];
    for (int unsigned i = 1; i < 3; i++) begin
      sub_w[i]  <= sub_w[i-1];
      bank_w[i] <= bank_w[i-1];
    end
  end

  //---------------------------------------------------------------------------
  // Merge port: registered request and clear
  //---------------------------------------------------------------------------
  logic       rq_bank_q, clr_q, clr_bank_q;
  logic [1:0] rq_a_q, rq_b_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      clr_q <= 1'b0;
    end else begin
      clr_q <= clr_valid;
    end
  end

  always_ff @(posedge clk) begin
    rq_bank_q  <= rq_bank;
    rq_a_q     <= rq_a;
    rq_b_q     <= rq_b;
    clr_bank_q <= clr_bank;
  end

  assign ra_k = k_r[rq_bank_q][rq_a_q];
  assign ra_d = d_r[rq_bank_q][rq_a_q];
  assign rb_k = k_r[rq_bank_q][rq_b_q];
  assign rb_d = d_r[rq_bank_q][rq_b_q];

  //---------------------------------------------------------------------------
  // The partials. Pass 1 writes the bank of the row coming in, the merge
  // and the clear the bank of a finished row: tfa_softmax never lets them
  // meet on one bank.
  //---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int unsigned b = 0; b < 2; b++) begin
        for (int unsigned i = 0; i < 4; i++) begin
          k_r[b][i] <= -8'sd128;
          d_r[b][i] <= 32'd0;
        end
      end
    end else begin
      if (upd4) begin
        k_r[a_bank[3]][a_sub[3]] <= k_new;
      end
      if (s_v) begin
        d_r[bank_w[2]][sub_w[2]] <= s;
      end
      if (wr_en) begin
        k_r[wr_bank][wr_slot] <= wr_k;
        d_r[wr_bank][wr_slot] <= wr_d;
      end
      if (clr_q) begin
        for (int unsigned i = 0; i < 4; i++) begin
          k_r[clr_bank_q][i] <= -8'sd128;
          d_r[clr_bank_q][i] <= 32'd0;
        end
      end
    end
  end

endmodule

`default_nettype wire
