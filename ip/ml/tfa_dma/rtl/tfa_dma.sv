//=============================================================================
// Module      : tfa_dma
// Category    : ml
// Description : AXI4 master of tfm_accel: moves `rows` 16-byte rows between
//               DRAM and local memory, for LOAD, STORE and the command fetch
//               (specification sections 5.2 and 7.2).
//
// A job names a DRAM address (16-byte aligned), a row count and a stride in
// 16-byte units (0 means 1). Row r is at addr + r * stride * 16.
//
//   contiguous rows (stride 1)  INCR bursts of up to 16 beats, never
//                               crossing a 4 KiB boundary (AXI4 rule)
//   strided rows                one single-beat burst per row
//
// Reads deliver each row on rd_valid / rd_data with its index; writes ask
// for each row by index on wr_req and capture its data on the next cycle
// (the local memories have a one-cycle read). Version 1 keeps one burst in
// flight at a time: simple, and the accelerator's tiles are reused many
// times per load, so DMA bandwidth is not yet the limit.
//
// Any response other than OKAY marks the job failed (job_err with
// job_done); the remaining rows are still transferred, so the AXI handshakes
// always complete, but the sequencer halts on the error.
//
// Interfaces
//   clk / rst_n                single clock, active-low asynchronous reset
//   job_*                      one job, valid/ready; job_done pulses at the end
//   rd_*                       rows read from DRAM, to local memory
//   wr_*                       rows to write to DRAM, from local memory
//   m_axi_*                    AXI4 master, 128-bit data, ADDR_W address
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_dma #(
    parameter int unsigned ADDR_W = 40
) (
    input  wire               clk,
    input  wire               rst_n,

    input  wire               job_valid,
    output logic              job_ready,
    input  wire               job_write,
    input  wire  [ADDR_W-1:0] job_addr,
    input  wire  [15:0]       job_rows,
    input  wire  [15:0]       job_stride,
    output logic              job_done,
    output logic              job_err,

    output logic              rd_valid,
    output logic [15:0]       rd_index,
    output logic [127:0]      rd_data,

    output logic              wr_req,
    output logic [15:0]       wr_index,
    input  wire  [127:0]      wr_data,

    output logic              m_axi_arvalid,
    input  wire               m_axi_arready,
    output logic [ADDR_W-1:0] m_axi_araddr,
    output logic [7:0]        m_axi_arlen,
    output logic [2:0]        m_axi_arsize,
    output logic [1:0]        m_axi_arburst,
    input  wire               m_axi_rvalid,
    output logic              m_axi_rready,
    input  wire  [127:0]      m_axi_rdata,
    input  wire  [1:0]        m_axi_rresp,
    input  wire               m_axi_rlast,

    output logic              m_axi_awvalid,
    input  wire               m_axi_awready,
    output logic [ADDR_W-1:0] m_axi_awaddr,
    output logic [7:0]        m_axi_awlen,
    output logic [2:0]        m_axi_awsize,
    output logic [1:0]        m_axi_awburst,
    output logic              m_axi_wvalid,
    input  wire               m_axi_wready,
    output logic [127:0]      m_axi_wdata,
    output logic [15:0]       m_axi_wstrb,
    output logic              m_axi_wlast,
    input  wire               m_axi_bvalid,
    output logic              m_axi_bready,
    input  wire  [1:0]        m_axi_bresp
);

  typedef enum logic [2:0] {S_IDLE, S_ADDR, S_RDATA, S_WFETCH, S_WCAPT, S_WBEAT, S_BRESP,
                            S_DONE}
    state_t;
  state_t state;

  logic              write_q, err_q;
  logic [ADDR_W-1:0] addr_q;          // next row's DRAM address
  logic [15:0]       rows_q, stride_q;
  logic [15:0]       row;             // next row to put in a burst
  logic [15:0]       beat_row;        // row of the current data beat
  logic [4:0]        burst_len;       // beats in the current burst, 1..16
  logic [4:0]        beat;            // beats done in the current burst
  logic [127:0]      wdata_q;

  //---------------------------------------------------------------------------
  // Burst length: contiguous rows up to 16 beats and the next 4 KiB boundary
  //---------------------------------------------------------------------------
  logic [15:0] left;
  logic [8:0]  to_4k;                 // 16-byte beats to the 4 KiB boundary, 1..256
  logic [4:0]  len_next;

  always_comb begin
    left  = rows_q - row;
    to_4k = 9'd256 - {1'b0, addr_q[11:4]};
    if (stride_q != 16'd1) begin
      len_next = 5'd1;
    end else begin
      len_next = 5'd16;
      if (left < 16'd16) len_next = left[4:0];
      if ({7'd0, to_4k} < {11'd0, len_next}) len_next = to_4k[4:0];
    end
  end

  //---------------------------------------------------------------------------
  // AXI outputs
  //---------------------------------------------------------------------------
  assign job_ready     = (state == S_IDLE);

  assign m_axi_arvalid = (state == S_ADDR) && !write_q;
  assign m_axi_araddr  = addr_q;
  assign m_axi_arlen   = {3'd0, len_next - 5'd1};
  assign m_axi_arsize  = 3'd4;                 // 16 bytes
  assign m_axi_arburst = 2'b01;                // INCR
  assign m_axi_rready  = (state == S_RDATA);

  assign m_axi_awvalid = (state == S_ADDR) && write_q;
  assign m_axi_awaddr  = addr_q;
  assign m_axi_awlen   = {3'd0, len_next - 5'd1};
  assign m_axi_awsize  = 3'd4;
  assign m_axi_awburst = 2'b01;
  assign m_axi_wvalid  = (state == S_WBEAT);
  assign m_axi_wdata   = wdata_q;
  assign m_axi_wstrb   = 16'hFFFF;
  assign m_axi_wlast   = (beat + 5'd1 == burst_len);
  assign m_axi_bready  = (state == S_BRESP);

  assign rd_valid = (state == S_RDATA) && m_axi_rvalid;
  assign rd_index = beat_row;
  assign rd_data  = m_axi_rdata;

  assign wr_req   = (state == S_WFETCH);
  assign wr_index = beat_row;

  //---------------------------------------------------------------------------
  // Sequencing
  //---------------------------------------------------------------------------
  logic [15:0] stride_eff;
  assign stride_eff = (job_stride == 16'd0) ? 16'd1 : job_stride;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state    <= S_IDLE;
      job_done <= 1'b0;
      job_err  <= 1'b0;
      err_q    <= 1'b0;
      row      <= '0;
      beat     <= '0;
      beat_row <= '0;
    end else begin
      job_done <= 1'b0;
      case (state)
        S_IDLE: begin
          if (job_valid) begin
            err_q <= 1'b0;
            row   <= '0;
            state <= (job_rows == 16'd0) ? S_DONE : S_ADDR;
          end
        end

        S_ADDR: begin
          if ((write_q && m_axi_awready) || (!write_q && m_axi_arready)) begin
            beat     <= '0;
            beat_row <= row;
            row      <= row + {11'd0, len_next};
            state    <= write_q ? S_WFETCH : S_RDATA;
          end
        end

        S_RDATA: begin
          if (m_axi_rvalid) begin
            if (m_axi_rresp != 2'b00) err_q <= 1'b1;
            beat     <= beat + 5'd1;
            beat_row <= beat_row + 16'd1;
            if (m_axi_rlast || beat + 5'd1 == burst_len) begin
              state <= (row == rows_q) ? S_DONE : S_ADDR;
            end
          end
        end

        S_WFETCH: state <= S_WCAPT;   // local read issued
        S_WCAPT:  state <= S_WBEAT;   // its data, captured into wdata_q

        S_WBEAT: begin
          if (m_axi_wready) begin
            beat     <= beat + 5'd1;
            beat_row <= beat_row + 16'd1;
            state    <= (beat + 5'd1 == burst_len) ? S_BRESP : S_WFETCH;
          end
        end

        S_BRESP: begin
          if (m_axi_bvalid) begin
            if (m_axi_bresp != 2'b00) err_q <= 1'b1;
            state <= (row == rows_q) ? S_DONE : S_ADDR;
          end
        end

        default: begin
          job_done <= 1'b1;
          job_err  <= err_q;
          state    <= S_IDLE;
        end
      endcase
    end
  end

  // Data registers: no reset
  always_ff @(posedge clk) begin
    if (state == S_IDLE && job_valid) begin
      write_q  <= job_write;
      addr_q   <= job_addr;
      rows_q   <= job_rows;
      stride_q <= stride_eff;
    end
    if (state == S_ADDR) begin
      burst_len <= len_next;
    end
    // advance the address past each beat as it is accepted
    if ((state == S_RDATA && m_axi_rvalid) || (state == S_WBEAT && m_axi_wready)) begin
      addr_q <= addr_q + ADDR_W'({stride_q, 4'd0});
    end
    if (state == S_WCAPT) begin
      wdata_q <= wr_data;
    end
  end

endmodule

`default_nettype wire
