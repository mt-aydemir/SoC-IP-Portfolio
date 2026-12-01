//=============================================================================
// Module      : tfa_spm8
// Category    : ml
// Description : An int8 scratchpad of tfm_accel (ASPM or WSPM): two banks of
//               8-byte words, even and odd, so that any 8-byte-aligned access
//               of 8 or 16 bytes is one word in each bank.
//
// Every user of an int8 scratchpad addresses it on an 8-byte grid: a DMA row
// (16 bytes at row * ARRAY_N + 16 r), an array row (ARRAY_N bytes), a vector
// unit access (8 bytes). At ARRAY_N = 8 a DMA row can start half-way through
// a 16-byte line, which a single 128-bit memory could not write in one cycle;
// two interleaved banks can.
//
// Ports, both with addresses in 8-byte words:
//   write   wr_two: write 16 bytes (words a and a + 1), else 8 bytes (word a)
//   read    returns words a and a + 1 one cycle later, word a in [63:0]
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_spm8 #(
    parameter int unsigned BYTES = 8192,
    parameter int unsigned AW    = $clog2(BYTES / 8)    // word address width
) (
    input  wire           clk,

    input  wire           wr_en,
    input  wire           wr_two,
    input  wire  [AW-1:0] wr_addr,
    input  wire  [127:0]  wr_data,

    input  wire           rd_en,
    input  wire  [AW-1:0] rd_addr,
    output logic [127:0]  rd_data
);

  localparam int unsigned DEPTH = BYTES / 16;          // words per bank

  // Word a lives in bank a[0] at index a >> 1.
  logic [AW-2:0] w_lo, w_hi, r_lo, r_hi;
  assign w_lo = wr_addr[AW-1:1];
  assign w_hi = wr_addr[AW-1:1] + (AW-1)'(wr_addr[0]);  // word a + 1
  assign r_lo = rd_addr[AW-1:1];
  assign r_hi = rd_addr[AW-1:1] + (AW-1)'(rd_addr[0]);

  logic         we0, we1;
  logic [AW-2:0] wa0, wa1, ra0, ra1;
  logic [63:0]  wd0, wd1, rd0, rd1;

  always_comb begin
    if (!wr_addr[0]) begin       // word a in bank 0, a + 1 in bank 1
      we0 = wr_en;
      we1 = wr_en && wr_two;
      wa0 = w_lo;
      wa1 = w_lo;
      wd0 = wr_data[63:0];
      wd1 = wr_data[127:64];
    end else begin               // word a in bank 1, a + 1 in bank 0
      we1 = wr_en;
      we0 = wr_en && wr_two;
      wa1 = w_lo;
      wa0 = w_hi;
      wd1 = wr_data[63:0];
      wd0 = wr_data[127:64];
    end
    ra0 = rd_addr[0] ? r_hi : r_lo;
    ra1 = r_lo;
  end

  ram_sdp #(.DATA_WIDTH(64), .DEPTH(DEPTH)) u_bank0 (
    .wr_clk (clk), .wr_en (we0), .wr_be (8'hFF), .wr_addr (wa0), .wr_data (wd0),
    .rd_clk (clk), .rd_en (rd_en), .rd_addr (ra0), .rd_data (rd0)
  );

  ram_sdp #(.DATA_WIDTH(64), .DEPTH(DEPTH)) u_bank1 (
    .wr_clk (clk), .wr_en (we1), .wr_be (8'hFF), .wr_addr (wa1), .wr_data (wd1),
    .rd_clk (clk), .rd_en (rd_en), .rd_addr (ra1), .rd_data (rd1)
  );

  logic odd_q;
  always_ff @(posedge clk) begin
    if (rd_en) odd_q <= rd_addr[0];
  end

  assign rd_data = odd_q ? {rd0, rd1} : {rd1, rd0};

endmodule

`default_nettype wire
