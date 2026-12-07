//=============================================================================
// Module      : tfa_softmax
// Category    : ml
// Description : Online softmax over rows of bf16 scores, streamed LANES
//               elements per beat, bit-exact to the tfa_softmax
//               specification and its golden model
//               (sw/tfm_accel/model/tfa_softmax.c).
//
// The row is read once from the input. Pass 1 (tfa_softmax_acc) keeps, for
// every lane and sub-accumulator, an integer running maximum k of the
// base-2 arguments and the sum d of 2^(t - k); a larger k rescales d by an
// exponent subtraction, so no second exponential is needed. At the end of
// the row the partials are merged (tfa_softmax_merge) into K and
// R = bf16(1 / D), and pass 2 (tfa_softmax_out) reads the stored row back
// and writes p = bf16(2^(t - K) x R), zero for masked elements.
//
//   s_* ──► row buffer (circular, 2 * MAX_LEN elements) ──► pass 2 ──► FIFO ──► m_*
//      └──► pass 1: lanes, two banks ◄──► merge in place, RECIP ──┘ (K, R)
//
// The buffer is circular: a row's beats are freed as pass 2 reads them, so
// pass 1 of the next rows overlaps the merge and pass 2 of this one. Up to
// four rows are open at once (written or being written, not yet read);
// rows alternate between the two banks of partials, and a bank is taken
// again once its row is merged (in place, in the lanes) and emptied.
//
// Input acceptance (s_ready) needs: a free place in the buffer, and for a
// row's first beat a free row slot and an empty bank. A beat beyond
// MAX_LEN / LANES is accepted and dropped, and sets the sticky `overflow`.
// Pass 2 issues a read only when the output FIFO is sure to have room for
// it, so the pipelines never stall and m_ready back-pressure only holds
// reads back.
//
// Parameters
//   LANES     elements per beat: 1, 2, 4, 8 or 16
//   MAX_LEN   longest row in elements; MAX_LEN / LANES a power of two >= 4
//
// Interfaces
//   clk / rst_n                    single clock, active-low asynchronous reset
//   s_valid, s_ready, s_data,      input stream (AXI4-Stream rules); element
//   s_keep, s_last                 i in s_data[16i +: 16]; s_keep[i] = 0
//                                  masks it
//   m_valid, m_ready, m_data,      output stream; m_keep echoes s_keep
//   m_keep, m_last
//   overflow                       sticky: a row was longer than MAX_LEN
//
// Latency     : from a row's last input beat to its first output beat,
//               about 100 cycles at LANES = 8 (pass 1 drain, merge, pass 2)
// Throughput  : one beat per cycle for rows of about 88 beats or more
//               (LANES = 8): a bank is free again only once its row is
//               merged, about 75 cycles after its pass 1 drains; shorter
//               rows go at one per merge
// Reset       : control and valid pipelines, the partial banks; the row
//               buffer is not
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_softmax #(
    parameter int unsigned LANES   = 8,
    parameter int unsigned MAX_LEN = 1024
) (
    input  wire                     clk,
    input  wire                     rst_n,

    // Input stream
    input  wire                     s_valid,
    output logic                    s_ready,
    input  wire  [16*LANES-1:0]     s_data,
    input  wire  [LANES-1:0]        s_keep,
    input  wire                     s_last,

    // Output stream
    output logic                    m_valid,
    input  wire                     m_ready,
    output logic [16*LANES-1:0]     m_data,
    output logic [LANES-1:0]        m_keep,
    output logic                    m_last,

    // Status
    output logic                    overflow
);

  localparam int unsigned DEPTH  = MAX_LEN / LANES;   // beats per row, at most
  localparam int unsigned CAP    = 2 * DEPTH;         // buffer, in beats
  localparam int unsigned AW     = $clog2(CAP);
  localparam int unsigned LW     = $clog2(DEPTH + 1); // a row's length in beats
  localparam int unsigned BW     = 17 * LANES;        // bf16 + keep per element
  localparam int unsigned OUT_LAT  = 13;              // tfa_softmax_out
  localparam int unsigned FIFO_D   = OUT_LAT + 5;     // read to pop and back
  localparam int unsigned CW       = $clog2(FIFO_D + 1);

  //---------------------------------------------------------------------------
  // Input side
  //---------------------------------------------------------------------------
  logic [AW:0]   wr_ptr, rd_ptr;     // beats, modulo 2 * CAP
  logic [AW:0]   used;
  logic [LW-1:0] wcount;             // beats of the current row so far (capped)
  logic          in_row;             // a row has started and not ended
  logic [1:0]    wrow;               // number of the row being written
  logic [2:0]    rows_open;          // started, not yet fully read
  logic [1:0]    bank_busy;          // a row holds its bank until merged

  logic          first, store, accept;

  assign used  = wr_ptr - rd_ptr;
  assign first = !in_row;
  assign store = (wcount < LW'(DEPTH));                  // inside MAX_LEN

  always_comb begin
    s_ready = 1'b1;
    if (store && used == (AW+1)'(CAP)) begin
      s_ready = 1'b0;                                    // buffer full
    end
    if (first && (rows_open == 3'd4 || bank_busy[wrow[0]])) begin
      s_ready = 1'b0;                                    // no row slot or bank
    end
  end
  assign accept = s_valid && s_ready;

  //---------------------------------------------------------------------------
  // Row buffer
  //---------------------------------------------------------------------------
  logic          rd_en;
  logic [BW-1:0] rd_data;

  ram_sdp #(
    .DATA_WIDTH (BW),
    .DEPTH      (CAP)
  ) u_buf (
    .wr_clk  (clk),
    .wr_en   (accept && store),
    .wr_be   ('1),
    .wr_addr (wr_ptr[AW-1:0]),
    .wr_data ({s_keep, s_data}),
    .rd_clk  (clk),
    .rd_en   (rd_en),
    .rd_addr (rd_ptr[AW-1:0]),
    .rd_data (rd_data)
  );

  //---------------------------------------------------------------------------
  // Pass 1
  //---------------------------------------------------------------------------
  logic              done_valid;
  logic [1:0]        done_row;
  logic              snap;             // a row's merge starts
  logic [1:0]        mrow;             // next row to merge

  // Merge port between the lanes and the merge
  logic                rq_bank, wr_bank, clr_valid, clr_bank;
  logic [1:0]          rq_a, rq_b, wr_slot;
  logic [8*LANES-1:0]  ra_k, rb_k;
  logic [32*LANES-1:0] ra_d, rb_d;
  logic [LANES-1:0]    wr_en;
  logic signed [7:0]   wr_k;
  logic [31:0]         wr_d;

  tfa_softmax_acc #(.LANES(LANES)) u_acc (
    .clk        (clk),
    .rst_n      (rst_n),
    .in_valid   (accept),
    .in_use     (store),
    .in_last    (s_last),
    .in_row     (wrow),
    .in_sub     (wcount[1:0]),
    .in_x       (s_data),
    .in_keep    (s_keep),
    .done_valid (done_valid),
    .done_row   (done_row),
    .rq_bank    (rq_bank),
    .rq_a       (rq_a),
    .rq_b       (rq_b),
    .ra_k       (ra_k),
    .ra_d       (ra_d),
    .rb_k       (rb_k),
    .rb_d       (rb_d),
    .wr_en      (wr_en),
    .wr_bank    (wr_bank),
    .wr_slot    (wr_slot),
    .wr_k       (wr_k),
    .wr_d       (wr_d),
    .clr_valid  (clr_valid),
    .clr_bank   (clr_bank)
  );

  //---------------------------------------------------------------------------
  // Merge, in row order, in place in the row's bank
  //---------------------------------------------------------------------------
  logic [3:0]        pending;          // row's pass 1 done, merge not started
  logic              m_busy, mg_valid;
  logic [1:0]        mg_row;
  logic signed [7:0] mg_k;
  logic [15:0]       mg_r;

  assign snap = pending[mrow] && !m_busy;

  tfa_softmax_merge #(.LANES(LANES)) u_merge (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (snap),
    .start_row  (mrow),
    .busy       (m_busy),
    .rq_bank    (rq_bank),
    .rq_a       (rq_a),
    .rq_b       (rq_b),
    .ra_k       (ra_k),
    .ra_d       (ra_d),
    .rb_k       (rb_k),
    .rb_d       (rb_d),
    .wr_en      (wr_en),
    .wr_bank    (wr_bank),
    .wr_slot    (wr_slot),
    .wr_k       (wr_k),
    .wr_d       (wr_d),
    .clr_valid  (clr_valid),
    .clr_bank   (clr_bank),
    .done_valid (mg_valid),
    .done_row   (mg_row),
    .out_k      (mg_k),
    .out_r      (mg_r)
  );

  // Row table: length, K, R, merged
  logic [LW-1:0]     row_len [4];
  logic signed [7:0] row_k   [4];
  logic [15:0]       row_r   [4];
  logic [3:0]        merged;

  always_ff @(posedge clk) begin
    if (accept && s_last) begin
      row_len[wrow] <= store ? wcount + 1'b1 : wcount;
    end
    if (mg_valid) begin
      row_k[mg_row] <= mg_k;
      row_r[mg_row] <= mg_r;
    end
  end

  //---------------------------------------------------------------------------
  // Pass 2: read issue, with FIFO credits
  //---------------------------------------------------------------------------
  logic [1:0]    orow;               // row being read
  logic [LW-1:0] rcount;             // beats of it read so far
  logic [CW-1:0] credit_used;        // issued and not yet popped
  logic          rlast, pop;

  assign rlast = (rcount + 1'b1 == row_len[orow]);
  assign rd_en = merged[orow] && (credit_used < CW'(FIFO_D)) && (rd_ptr != wr_ptr);

  //---------------------------------------------------------------------------
  // Control registers
  //---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_ptr      <= '0;
      rd_ptr      <= '0;
      wcount      <= '0;
      in_row      <= 1'b0;
      wrow        <= '0;
      rows_open   <= '0;
      bank_busy   <= '0;
      pending     <= '0;
      mrow        <= '0;
      merged      <= '0;
      orow        <= '0;
      rcount      <= '0;
      credit_used <= '0;
      overflow    <= 1'b0;
    end else begin
      // input
      if (accept) begin
        if (store) begin
          wr_ptr <= wr_ptr + 1'b1;
        end else begin
          overflow <= 1'b1;
        end
        if (s_last) begin
          wcount <= '0;
          in_row <= 1'b0;
          wrow   <= wrow + 1'b1;
        end else begin
          in_row <= 1'b1;
          if (store) begin
            wcount <= wcount + 1'b1;
          end
        end
      end
      if (accept && first) begin
        bank_busy[wrow[0]] <= 1'b1;
      end
      rows_open <= rows_open + 3'(accept && first) - 3'(rd_en && rlast);

      // merge
      if (done_valid) begin
        pending[done_row] <= 1'b1;
      end
      if (snap) begin
        pending[mrow] <= 1'b0;
        mrow          <= mrow + 1'b1;
      end
      if (mg_valid) begin
        merged[mg_row]       <= 1'b1;
        bank_busy[mg_row[0]] <= 1'b0;    // merged and emptied
      end

      // pass 2
      if (rd_en) begin
        rd_ptr <= rd_ptr + 1'b1;
        if (rlast) begin
          rcount       <= '0;
          merged[orow] <= 1'b0;
          orow         <= orow + 1'b1;
        end else begin
          rcount <= rcount + 1'b1;
        end
      end
      credit_used <= credit_used + CW'(rd_en) - CW'(pop);
    end
  end

  //---------------------------------------------------------------------------
  // Pass 2 datapath and output FIFO
  //---------------------------------------------------------------------------
  logic              x_v, x_last;
  logic signed [7:0] x_k;
  logic [15:0]       x_r;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x_v <= 1'b0;
    end else begin
      x_v <= rd_en;
    end
  end

  always_ff @(posedge clk) begin
    x_last <= rlast;
    x_k    <= row_k[orow];
    x_r    <= row_r[orow];
  end

  logic                o_v, o_last;
  logic [16*LANES-1:0] o_data;
  logic [LANES-1:0]    o_keep;

  tfa_softmax_out #(.LANES(LANES)) u_out (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (x_v),
    .in_x      (rd_data[16*LANES-1:0]),
    .in_keep   (rd_data[BW-1:16*LANES]),
    .in_last   (x_last),
    .in_k      (x_k),
    .in_r      (x_r),
    .out_valid (o_v),
    .out_data  (o_data),
    .out_keep  (o_keep),
    .out_last  (o_last)
  );

  /* verilator lint_off PINCONNECTEMPTY */
  fifo_sync #(
    .DATA_WIDTH (BW + 1),
    .DEPTH      (FIFO_D)
  ) u_fifo (
    .clk          (clk),
    .rst_n        (rst_n),
    .s_valid      (o_v),
    .s_ready      (),            // always ready: reads are issued on credit
    .s_data       ({o_last, o_keep, o_data}),
    .m_valid      (m_valid),
    .m_ready      (m_ready),
    .m_data       ({m_last, m_keep, m_data}),
    .level        (),
    .full         (),
    .empty        (),
    .almost_full  (),
    .almost_empty ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  assign pop = m_valid && m_ready;

  //---------------------------------------------------------------------------
  // Parameter checks
  //---------------------------------------------------------------------------
`ifndef SYNTHESIS
  initial begin : parameter_checks
    if (!(LANES inside {1, 2, 4, 8, 16})) begin
      $fatal(1, "tfa_softmax: LANES must be 1, 2, 4, 8 or 16 (got %0d)", LANES);
    end
    if (MAX_LEN % LANES != 0 || DEPTH < 4 || (DEPTH & (DEPTH - 1)) != 0) begin
      $fatal(1, "tfa_softmax: MAX_LEN / LANES must be a power of two >= 4 (got %0d / %0d)",
             MAX_LEN, LANES);
    end
  end
`endif

endmodule

`default_nettype wire
