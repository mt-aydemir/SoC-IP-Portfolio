//=============================================================================
// Module      : tfa_softmax_merge
// Category    : ml
// Description : The merge of a row's 4 * LANES partials and its reciprocal
//               (tfa_softmax specification, sections 4.3 and 4.4):
//
//   (k1, d1) (+) (k2, d2) = (k, SCALE2(d1, k1 - k) + SCALE2(d2, k2 - k)),
//   k = max(k1, k2)
//
//   K, D = the pairwise tree over slots lane * 4 + sub, adjacent first
//   R    = bf16(RECIP(D))
//
// The tree runs in place, in the lanes' own bank of the row, through the
// narrow merge port of tfa_softmax_acc: no copy of the partials is made,
// and no net of this module reaches more than one register per lane. Level
// m merges slots i * 2^(m+1) and i * 2^(m+1) + 2^m into the first, one
// merge issued per cycle; the next level starts once the level's last
// result is written. For a merge issued in cycle c:
//
//   cycle c        read request (bank, sub-accumulators) to every lane
//   cycle c+1      the lanes' partials selected; maximum and SCALE2
//   cycles c+2-4   tfa_fp_add
//   cycle c+5      write command registered (one-hot lane enable)
//   cycle c+6      the lane writes; visible from c+7
//
// After the last level, slot 0 is read back, the bank is emptied, and
// tfa_sfu_recip and the F2BF of tfa_fp_cvt give R. For LANES = 8 a row
// takes 31 merges and about 75 cycles in all.
//
// Interfaces
//   clk / rst_n                   single clock, active-low asynchronous reset
//   start, start_row              merge a row (its bank is start_row[0]);
//                                 accepted when !busy
//   busy                          a row is being merged
//   rq_bank, rq_a, rq_b           read request to the lanes
//   ra_k, ra_d, rb_k, rb_d        every lane's two partials, a cycle later
//   wr_en, wr_bank, wr_slot,      write a merged partial
//   wr_k, wr_d
//   clr_valid, clr_bank           empty the row's bank
//   done_valid, done_row,         one cycle: the row's K (signed) and R (bf16)
//   out_k, out_r
//
// Reset       : control and valid pipelines; not the data path
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_softmax_merge #(
    parameter int unsigned LANES = 8
) (
    input  wire                     clk,
    input  wire                     rst_n,

    input  wire                     start,
    input  wire  [1:0]              start_row,
    output logic                    busy,

    output logic                    rq_bank,
    output logic [1:0]              rq_a,
    output logic [1:0]              rq_b,
    input  wire  [8*LANES-1:0]      ra_k,
    input  wire  [32*LANES-1:0]     ra_d,
    input  wire  [8*LANES-1:0]      rb_k,
    input  wire  [32*LANES-1:0]     rb_d,

    output logic [LANES-1:0]        wr_en,
    output logic                    wr_bank,
    output logic [1:0]              wr_slot,
    output logic signed [7:0]       wr_k,
    output logic [31:0]             wr_d,

    output logic                    clr_valid,
    output logic                    clr_bank,

    output logic                    done_valid,
    output logic [1:0]              done_row,
    output logic signed [7:0]       out_k,
    output logic [15:0]             out_r
);

  localparam int unsigned N   = 4 * LANES;
  localparam int unsigned LOG = $clog2(N);
  localparam int unsigned IW  = LOG;                    // slot index width (>= 2)
  localparam int unsigned LIW = (IW > 2) ? IW - 2 : 1;  // lane index width
  localparam int unsigned LW  = $clog2(LOG + 1);        // level counter width

  typedef enum logic [2:0] {S_IDLE, S_TREE, S_FIN, S_FINW, S_RECIP} state_t;

  state_t            state;
  logic [LW-1:0]     lvl;
  logic [IW:0]       idx;        // merges issued in this level
  logic [3:0]        inflight;   // issued, not yet written (at most 6)
  logic [1:0]        row;

  //---------------------------------------------------------------------------
  // Issue: the pair of this level and index
  //---------------------------------------------------------------------------
  logic [IW:0]   count;          // merges in this level: N >> (lvl + 1)
  logic          issue;
  logic [IW-1:0] sa, sb;

  always_comb begin
    count = (IW+1)'(N >> (lvl + 1'b1));
    issue = (state == S_TREE) && (idx < count);
    sa    = IW'(idx << (lvl + 1'b1));
    sb    = IW'((idx << (lvl + 1'b1)) + ((IW+1)'(1) << lvl));
  end

  // The request; outside a merge it reads slot 0 (the final read-back)
  always_comb begin
    rq_bank = row[0];
    rq_a    = issue ? sa[1:0] : 2'd0;
    rq_b    = issue ? sb[1:0] : 2'd0;
  end

  function automatic logic [LIW-1:0] lane_of(input logic [IW-1:0] s);
    lane_of = LIW'(s >> 2);
  endfunction

  // Cycle c+1: which lanes the two partials come from, and where the result goes
  logic              q_v;
  logic [LIW-1:0]    q_la, q_lb;
  logic [IW-1:0]     q_dst;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      q_v <= 1'b0;
    end else begin
      q_v <= issue;
    end
  end

  always_ff @(posedge clk) begin
    q_la  <= lane_of(sa);
    q_lb  <= lane_of(sb);
    q_dst <= sa;
  end

  // SCALE2(d, s) for d >= +0 and s <= 0, on the exponent field (assigned to
  // the function name: Yosys rejects return in a function)
  function automatic logic [31:0] scale2(input logic [31:0] d, input logic signed [8:0] s);
    logic signed [9:0] e;
    e = $signed({2'b00, d[30:23]}) + $signed({s[8], s});
    if (d[30:23] == 8'd0 || e < 10'sd1) begin
      scale2 = 32'd0;
    end else begin
      scale2 = {d[31], e[7:0], d[22:0]};
    end
  endfunction

  logic signed [7:0] ka, kb, km;
  logic [31:0]       da, db;

  always_comb begin
    ka = ra_k[8*q_la +: 8];
    da = ra_d[32*q_la +: 32];
    kb = rb_k[8*q_lb +: 8];
    db = rb_d[32*q_lb +: 32];
    km = (kb > ka) ? kb : ka;
  end

  logic              p_v;
  logic [31:0]       p_a, p_b;
  logic signed [7:0] p_k;
  logic [IW-1:0]     p_dst;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      p_v <= 1'b0;
    end else begin
      p_v <= q_v;
    end
  end

  always_ff @(posedge clk) begin
    p_a   <= scale2(da, $signed({ka[7], ka}) - $signed({km[7], km}));
    p_b   <= scale2(db, $signed({kb[7], kb}) - $signed({km[7], km}));
    p_k   <= km;
    p_dst <= q_dst;
  end

  // Cycles c+2..c+4: the sum
  logic        s_v;
  logic [31:0] s;

  tfa_fp_add u_add (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (p_v),
    .a         (p_a),
    .b         (p_b),
    .out_valid (s_v),
    .y         (s)
  );

  logic signed [7:0] a_k   [3];
  logic [IW-1:0]     a_dst [3];

  always_ff @(posedge clk) begin
    a_k[0]   <= p_k;
    a_dst[0] <= p_dst;
    for (int unsigned i = 1; i < 3; i++) begin
      a_k[i]   <= a_k[i-1];
      a_dst[i] <= a_dst[i-1];
    end
  end

  // Cycle c+5: the write command, from registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_en <= '0;
    end else begin
      for (int unsigned l = 0; l < LANES; l++) begin
        wr_en[l] <= s_v && (lane_of(a_dst[2]) == LIW'(l));
      end
    end
  end

  always_ff @(posedge clk) begin
    wr_bank <= row[0];
    wr_slot <= a_dst[2][1:0];
    wr_k    <= a_k[2];
    wr_d    <= s;
  end

  //---------------------------------------------------------------------------
  // Read-back, reciprocal and narrowing
  //---------------------------------------------------------------------------
  logic              r_go, r_v, c_v;
  logic signed [7:0] f_k;
  logic [31:0]       f_d, r_y;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0]       c_y;          // F2BF leaves the low half zero
  /* verilator lint_on UNUSEDSIGNAL */

  always_ff @(posedge clk) begin
    if (state == S_FINW) begin
      f_k <= ra_k[7:0];
      f_d <= ra_d[31:0];
    end
  end

  tfa_sfu_recip u_recip (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (r_go),
    .x         (f_d),
    .rsqrt     (1'b0),
    .out_valid (r_v),
    .y         (r_y),
    /* verilator lint_off PINCONNECTEMPTY */
    .domain    ()
    /* verilator lint_on PINCONNECTEMPTY */
  );

  tfa_fp_cvt u_cvt (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (r_v),
    .op        (2'd0),      // F2BF
    .a         (r_y),
    .b         (32'd0),
    .out_valid (c_v),
    .y         (c_y)
  );

  //---------------------------------------------------------------------------
  // Control
  //---------------------------------------------------------------------------
  logic level_done;
  assign level_done = (state == S_TREE) && (idx == count) && (inflight == 4'd0);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state     <= S_IDLE;
      lvl       <= '0;
      idx       <= '0;
      inflight  <= '0;
      row       <= '0;
      r_go      <= 1'b0;
      clr_valid <= 1'b0;
    end else begin
      r_go      <= 1'b0;
      clr_valid <= 1'b0;
      inflight  <= inflight + 4'(issue) - 4'(|wr_en);
      case (state)
        S_IDLE: begin
          if (start) begin
            state <= S_TREE;
            lvl   <= '0;
            idx   <= '0;
            row   <= start_row;
          end
        end
        S_TREE: begin
          if (issue) begin
            idx <= idx + 1'b1;
          end else if (level_done) begin
            idx <= '0;
            if (lvl == LW'(LOG - 1)) begin
              state <= S_FIN;
            end else begin
              lvl <= lvl + 1'b1;
            end
          end
        end
        S_FIN: begin
          state <= S_FINW;            // the lanes register the read of slot 0
        end
        S_FINW: begin
          state     <= S_RECIP;       // f_k, f_d captured; empty the bank
          r_go      <= 1'b1;
          clr_valid <= 1'b1;
        end
        S_RECIP: begin
          if (c_v) begin
            state <= S_IDLE;
          end
        end
        default: state <= S_IDLE;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    clr_bank <= row[0];
  end

  assign busy = (state != S_IDLE);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      done_valid <= 1'b0;
    end else begin
      done_valid <= c_v;
    end
  end

  always_ff @(posedge clk) begin
    if (c_v) begin
      done_row <= row;
      out_k    <= f_k;
      out_r    <= c_y[31:16];
    end
  end

endmodule

`default_nettype wire
