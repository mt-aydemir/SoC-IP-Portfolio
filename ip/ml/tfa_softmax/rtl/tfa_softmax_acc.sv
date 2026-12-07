//=============================================================================
// Module      : tfa_softmax_acc
// Category    : ml
// Description : Pass 1 of the online softmax (tfa_softmax specification,
//               section 4.2): LANES instances of tfa_softmax_lane, one per
//               element of a beat, and the token that tells when a row's
//               last element has been accumulated.
//
// Element l of a beat goes to lane l, and the beat's sub-accumulator is the
// beat's index in its row modulo 4, so element j of a row lands in lane
// j mod LANES, sub-accumulator (j div LANES) mod 4, in increasing j, as the
// specification requires. A row uses bank row[0].
//
// The merge port of every lane is brought out: one read request and one
// clear for all lanes (each lane registers its own copy), two read
// partials per lane, and a write port whose enable is one-hot over lanes.
// Partial slot s of the specification's merge tree is lane s / 4,
// sub-accumulator s mod 4.
//
// Interfaces
//   clk / rst_n                   single clock, active-low asynchronous reset
//   in_valid                      a beat (the done token travels with it)
//   in_use                        the beat's elements take part (0: dropped)
//   in_last, in_row, in_sub       last beat of its row; row number; sub-acc.
//   in_x, in_keep                 LANES bf16 elements and their keep bits
//   done_valid, done_row          the row's last element has been accumulated
//   rq_bank, rq_a, rq_b           read request to every lane
//   ra_k, ra_d, rb_k, rb_d        every lane's two partials, a cycle later
//   wr_en, wr_bank, wr_slot,      write one partial of lane l (wr_en[l])
//   wr_k, wr_d
//   clr_valid, clr_bank           empty a bank in every lane
//
// Latency     : done_valid 12 cycles after the last beat's in_valid
// Throughput  : one beat per cycle
// Reset       : valid pipelines and the banks (to empty)
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_softmax_acc #(
    parameter int unsigned LANES = 8
) (
    input  wire                     clk,
    input  wire                     rst_n,

    input  wire                     in_valid,
    input  wire                     in_use,
    input  wire                     in_last,
    input  wire  [1:0]              in_row,
    input  wire  [1:0]              in_sub,
    input  wire  [16*LANES-1:0]     in_x,
    input  wire  [LANES-1:0]        in_keep,

    output logic                    done_valid,
    output logic [1:0]              done_row,

    input  wire                     rq_bank,
    input  wire  [1:0]              rq_a,
    input  wire  [1:0]              rq_b,
    output logic [8*LANES-1:0]      ra_k,
    output logic [32*LANES-1:0]     ra_d,
    output logic [8*LANES-1:0]      rb_k,
    output logic [32*LANES-1:0]     rb_d,

    input  wire  [LANES-1:0]        wr_en,
    input  wire                     wr_bank,
    input  wire  [1:0]              wr_slot,
    input  wire  signed [7:0]       wr_k,
    input  wire  [31:0]             wr_d,

    input  wire                     clr_valid,
    input  wire                     clr_bank
);

  localparam int unsigned DONE_LAT = 12;

  //---------------------------------------------------------------------------
  // Done token: the beat, its last flag and row, DONE_LAT cycles late
  //---------------------------------------------------------------------------
  logic [DONE_LAT-1:0] tok_v;
  logic [1:0]          tok_row [DONE_LAT];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tok_v <= '0;
    end else begin
      tok_v <= {tok_v[DONE_LAT-2:0], in_valid && in_last};
    end
  end

  always_ff @(posedge clk) begin
    tok_row[0] <= in_row;
    for (int unsigned i = 1; i < DONE_LAT; i++) begin
      tok_row[i] <= tok_row[i-1];
    end
  end

  assign done_valid = tok_v[DONE_LAT-1];
  assign done_row   = tok_row[DONE_LAT-1];

  //---------------------------------------------------------------------------
  // Lanes
  //---------------------------------------------------------------------------
  for (genvar l = 0; l < LANES; l++) begin : g_lane
    logic signed [7:0] a_k, b_k;

    tfa_softmax_lane u_lane (
      .clk       (clk),
      .rst_n     (rst_n),
      .in_valid  (in_valid && in_use),
      .in_keep   (in_keep[l]),
      .in_bank   (in_row[0]),
      .in_sub    (in_sub),
      .in_x      (in_x[16*l +: 16]),
      .rq_bank   (rq_bank),
      .rq_a      (rq_a),
      .rq_b      (rq_b),
      .ra_k      (a_k),
      .ra_d      (ra_d[32*l +: 32]),
      .rb_k      (b_k),
      .rb_d      (rb_d[32*l +: 32]),
      .wr_en     (wr_en[l]),
      .wr_bank   (wr_bank),
      .wr_slot   (wr_slot),
      .wr_k      (wr_k),
      .wr_d      (wr_d),
      .clr_valid (clr_valid),
      .clr_bank  (clr_bank)
    );

    assign ra_k[8*l +: 8] = a_k;
    assign rb_k[8*l +: 8] = b_k;
  end

endmodule

`default_nettype wire
