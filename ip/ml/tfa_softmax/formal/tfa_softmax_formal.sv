//=============================================================================
// Module      : tfa_softmax_formal
// Description : Formal property wrapper for tfa_softmax_merge, the in-place
//               merge tree of tfa_softmax, at LANES = 2 (eight partials in
//               two lanes, three levels). The lanes' partials are free
//               inputs: the properties are about the schedule, not values.
//
// The merge works in place, in the lanes' bank of the row: level m merges
// slots a and a + 2^m into a, one merge issued per cycle. A merge issued in
// cycle c reads the lanes' registers in cycle c+1 and its result is
// written at the edge that ends cycle c+6. The tree is only right if no
// merge reads a slot whose earlier merge has not been written yet. That is
// proved here for every input and every timing of `start`, by k-induction:
//
//   HAZARD     an issued merge reads no slot that a merge issued one to five
//              cycles earlier will still write; the final read-back of slot
//              0 waits for every write (a shadow of the pipeline, kept here)
//   PAIRS      the unit merges into slot idx * 2^(lvl+1) the slot 2^lvl
//              above it, issuing exactly when the level has merges left
//   WRITE      each merge is written six cycles after its issue, to its own
//              slot: one-hot lane enable, sub-accumulator, the row's bank
//   INFLIGHT   the unit's count of merges in flight equals the shadow's
//   SHAPE      lvl < 3 while merging; never more merges in a level than it has
//   PROTOCOL   a row is accepted only when idle; its reads and its clear go
//              to its own bank; it ends in exactly one done_valid, carrying
//              the row number it started with, in the cycle busy falls
//
// A cover shows the second level issuing merges back to back. (A whole
// row takes about forty cycles, beyond the proof's depth; the cocotb and
// SV testbenches run thousands.)
//
// The mutant this proof was shown to catch: starting the next level
// without waiting for the last write (level_done without inflight == 0)
// fails HAZARD.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_softmax_formal (
    input wire           clk,
    input wire           rst_n,
    input wire           start,
    input wire [1:0]     start_row,
    input wire [15:0]    ra_k,
    input wire [63:0]    ra_d,
    input wire [15:0]    rb_k,
    input wire [63:0]    rb_d
);

  localparam int unsigned LANES = 2;

  logic              busy, done_valid;
  logic [1:0]        done_row;
  logic signed [7:0] out_k;
  logic [15:0]       out_r;
  logic              rq_bank, wr_bank, clr_valid, clr_bank;
  logic [1:0]        rq_a, rq_b, wr_slot;
  logic [LANES-1:0]  wr_en;
  logic signed [7:0] wr_k;
  logic [31:0]       wr_d;

  tfa_softmax_merge #(.LANES(LANES)) dut (
      .clk(clk), .rst_n(rst_n), .start(start), .start_row(start_row),
      .busy(busy), .rq_bank(rq_bank), .rq_a(rq_a), .rq_b(rq_b),
      .ra_k(ra_k), .ra_d(ra_d), .rb_k(rb_k), .rb_d(rb_d),
      .wr_en(wr_en), .wr_bank(wr_bank), .wr_slot(wr_slot), .wr_k(wr_k),
      .wr_d(wr_d), .clr_valid(clr_valid), .clr_bank(clr_bank),
      .done_valid(done_valid), .done_row(done_row), .out_k(out_k),
      .out_r(out_r));

  // Probes are control registers: the slot selects do not survive to be
  // joined, so the slots a merge reads are recomputed here from lvl and idx,
  // as the unit computes them, and PAIRS ties the recomputed issue to the
  // unit's own (q_v).
  // formal-connect: f_inflight = dut.inflight
  // formal-connect: f_lvl = dut.lvl
  // formal-connect: f_idx = dut.idx
  // formal-connect: f_state = dut.state
  // formal-connect: f_q_v = dut.q_v
  // formal-connect: f_row = dut.row
  (* keep *) wire       f_q_v;
  (* keep *) wire [3:0] f_inflight;
  (* keep *) wire [1:0] f_lvl, f_row;
  (* keep *) wire [2:0] f_state;
  (* keep *) wire [3:0] f_idx;

  localparam logic [2:0] ST_TREE = 3'd1, ST_FIN = 3'd2;

  logic [3:0] f_count;
  logic       f_issue;
  logic [2:0] f_sa, f_sb;

  always_comb begin
    f_count = 4'(4'd8 >> (f_lvl + 1'b1));
    f_issue = (f_state == ST_TREE) && (f_idx < f_count);
    f_sa    = 3'(f_idx << (f_lvl + 1'b1));
    f_sb    = f_sa + (3'd1 << f_lvl);
  end

  logic issue_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      issue_q <= 1'b0;
    end else begin
      issue_q <= f_issue;
    end
  end

  //---------------------------------------------------------------------------
  // Shadow of the merge pipeline: the destination slot of each merge issued
  // one to six cycles ago; a merge is written at the edge that ends the
  // sixth cycle after its issue
  //---------------------------------------------------------------------------
  logic [5:0] sh_v;
  logic [2:0] sh_dst [6];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sh_v <= '0;
    end else begin
      sh_v <= {sh_v[4:0], f_issue};
    end
  end

  always_ff @(posedge clk) begin
    sh_dst[0] <= f_sa;
    sh_dst[1] <= sh_dst[0];
    sh_dst[2] <= sh_dst[1];
    sh_dst[3] <= sh_dst[2];
    sh_dst[4] <= sh_dst[3];
    sh_dst[5] <= sh_dst[4];
  end

  // Protocol bookkeeping: a row in progress and its number
  logic       open;
  logic [1:0] open_row;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      open <= 1'b0;
    end else if (start && !busy) begin
      open <= 1'b1;
    end else if (done_valid) begin
      open <= 1'b0;
    end
  end

  always_ff @(posedge clk) begin
    if (start && !busy) begin
      open_row <= start_row;
    end
  end

  logic busy_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q <= 1'b0;
    end else begin
      busy_q <= busy;
    end
  end

  //---------------------------------------------------------------------------
  // Properties
  //---------------------------------------------------------------------------
  initial assume (!rst_n);

  logic [3:0] n_sh;
  always_comb begin
    n_sh = 4'(sh_v[0]) + 4'(sh_v[1]) + 4'(sh_v[2]) + 4'(sh_v[3])
         + 4'(sh_v[4]) + 4'(sh_v[5]);
  end

  always @(*) begin
    if (rst_n) begin
      // HAZARD: a merge issued one to five cycles ago is written after the
      // lanes are read for a merge issued now, so none of its slots may be
      // read now
      if (f_issue) begin
        // (unrolled: a loop variable in a combinational block is a latch
        // to the free frontend)
        if (sh_v[0]) assert (f_sa != sh_dst[0] && f_sb != sh_dst[0]);
        if (sh_v[1]) assert (f_sa != sh_dst[1] && f_sb != sh_dst[1]);
        if (sh_v[2]) assert (f_sa != sh_dst[2] && f_sb != sh_dst[2]);
        if (sh_v[3]) assert (f_sa != sh_dst[3] && f_sb != sh_dst[3]);
        if (sh_v[4]) assert (f_sa != sh_dst[4] && f_sb != sh_dst[4]);
        // PAIRS: a level's first slots are multiples of 2^(lvl+1)
        assert ((f_sa & ((3'd1 << (f_lvl + 1'b1)) - 3'd1)) == 3'd0);
      end
      // HAZARD: the read-back of slot 0 waits for every write
      if (f_state == ST_FIN) begin
        assert (n_sh == 4'd0);
      end
      // PAIRS: the unit issued exactly when recomputed
      assert (f_q_v == issue_q);
      // WRITE
      if (sh_v[5]) begin
        assert (wr_en == (2'b01 << sh_dst[5][2]));
        assert (wr_slot == sh_dst[5][1:0]);
        assert (wr_bank == open_row[0]);
      end else begin
        assert (wr_en == 2'b00);
      end
      // INFLIGHT
      assert (f_inflight == n_sh);
      // SHAPE
      if (f_state == ST_TREE) begin
        assert (f_lvl < 2'd3);
        assert (f_idx <= f_count);
      end else begin
        assert (!f_issue);
      end
      // PROTOCOL
      assert (busy == open || done_valid);
      if (busy) begin
        assert (f_row == open_row);
        assert (rq_bank == open_row[0]);
      end
      if (clr_valid) begin
        assert (busy && clr_bank == open_row[0]);
      end
      if (done_valid) begin
        assert (open);
        assert (done_row == open_row);
        assert (!busy && busy_q);
      end
      if (busy_q && !busy) begin
        assert (done_valid);
      end
    end
  end

  always @(*) begin
    if (rst_n) begin
      cover (f_lvl == 2'd1 && f_issue && sh_v[0]);
    end
  end

endmodule

`default_nettype wire
