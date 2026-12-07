//=============================================================================
// Testbench   : tb_tfa_dma
// Description : Self-checking SystemVerilog testbench for tfa_dma.
//
// A zero-wait AXI4 memory and a local row memory: a contiguous write of 20
// rows across a 4 KiB boundary, its read-back, and a strided read. Every
// burst is checked to stay inside one 4 KiB page.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_dma;

  localparam time CLK_PERIOD = 5ns;
  localparam int  MEM_ROWS   = 1024;           // 16 KiB of DRAM

  logic clk = 1'b0, rst_n = 1'b0;
  always #(CLK_PERIOD / 2) clk = ~clk;

  logic         job_valid = 1'b0, job_ready, job_write = 1'b0, job_done, job_err;
  logic [39:0]  job_addr = '0;
  logic [15:0]  job_rows = '0, job_stride = '0;
  logic         rd_valid, wr_req;
  logic [15:0]  rd_index, wr_index;
  logic [127:0] rd_data, wr_data;

  logic         arvalid, arready, rvalid, rready, rlast;
  logic [39:0]  araddr, awaddr;
  logic [7:0]   arlen, awlen;
  logic [2:0]   arsize, awsize;
  logic [1:0]   arburst, awburst, rresp, bresp;
  logic [127:0] rdata, wdata;
  logic         awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic [15:0]  wstrb;

  tfa_dma dut (
    .clk (clk), .rst_n (rst_n),
    .job_valid (job_valid), .job_ready (job_ready), .job_write (job_write),
    .job_addr (job_addr), .job_rows (job_rows), .job_stride (job_stride),
    .job_done (job_done), .job_err (job_err),
    .rd_valid (rd_valid), .rd_index (rd_index), .rd_data (rd_data),
    .wr_req (wr_req), .wr_index (wr_index), .wr_data (wr_data),
    .m_axi_arvalid (arvalid), .m_axi_arready (arready), .m_axi_araddr (araddr),
    .m_axi_arlen (arlen), .m_axi_arsize (arsize), .m_axi_arburst (arburst),
    .m_axi_rvalid (rvalid), .m_axi_rready (rready), .m_axi_rdata (rdata),
    .m_axi_rresp (rresp), .m_axi_rlast (rlast),
    .m_axi_awvalid (awvalid), .m_axi_awready (awready), .m_axi_awaddr (awaddr),
    .m_axi_awlen (awlen), .m_axi_awsize (awsize), .m_axi_awburst (awburst),
    .m_axi_wvalid (wvalid), .m_axi_wready (wready), .m_axi_wdata (wdata),
    .m_axi_wstrb (wstrb), .m_axi_wlast (wlast),
    .m_axi_bvalid (bvalid), .m_axi_bready (bready), .m_axi_bresp (bresp)
  );

  int unsigned error_count = 0, check_count = 0;

  task automatic expect_eq(input string what, input logic [127:0] got,
                           input logic [127:0] want);
    check_count++;
    if (got !== want) begin
      error_count++;
      $error("%s: got %032h, want %032h", what, got, want);
    end
  endtask

  //---------------------------------------------------------------------------
  // AXI4 memory: always ready, one burst at a time per channel
  //---------------------------------------------------------------------------
  logic [127:0] dram [MEM_ROWS];
  logic [39:0]  r_addr, w_addr;
  logic [8:0]   r_left;
  logic         r_busy, w_busy, b_pend;

  assign arready = !r_busy;
  assign rvalid  = r_busy;
  assign rdata   = dram[r_addr[13:4]];
  assign rresp   = 2'b00;
  assign rlast   = (r_left == 9'd1);
  assign awready = !w_busy && !b_pend;
  assign wready  = w_busy;
  assign bvalid  = b_pend;
  assign bresp   = 2'b00;

  function automatic void check_page(input logic [39:0] a, input logic [7:0] len);
    check_count++;
    if (a[39:12] != (a + 40'(len) * 40'd16 + 40'd15) >> 12) begin
      error_count++;
      $error("burst at %h of %0d beats crosses 4 KiB", a, len + 1);
    end
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      r_busy <= 1'b0; w_busy <= 1'b0; b_pend <= 1'b0;
    end else begin
      if (arvalid && arready) begin
        check_page(araddr, arlen);
        r_busy <= 1'b1; r_addr <= araddr; r_left <= 9'(arlen) + 9'd1;
      end else if (rvalid && rready) begin
        r_addr <= r_addr + 40'd16; r_left <= r_left - 9'd1;
        if (rlast) r_busy <= 1'b0;
      end
      if (awvalid && awready) begin
        check_page(awaddr, awlen);
        w_busy <= 1'b1; w_addr <= awaddr;
      end else if (wvalid && wready) begin
        dram[w_addr[13:4]] <= wdata;
        w_addr <= w_addr + 40'd16;
        if (wlast) begin
          w_busy <= 1'b0; b_pend <= 1'b1;
        end
      end
      if (bvalid && bready) b_pend <= 1'b0;
    end
  end

  //---------------------------------------------------------------------------
  // Local memory: one-cycle read for writes, capture for reads
  //---------------------------------------------------------------------------
  logic [127:0] src [32];
  logic [127:0] got [32];

  always_ff @(posedge clk) begin
    if (wr_req) wr_data <= src[wr_index[4:0]];
    if (rd_valid && rready) got[rd_index[4:0]] <= rd_data;
  end

  task automatic run(input logic w, input logic [39:0] a, input int rows, input int stride);
    @(negedge clk);
    job_valid = 1'b1; job_write = w; job_addr = a;
    job_rows = 16'(rows); job_stride = 16'(stride);
    @(negedge clk);
    job_valid = 1'b0;
    while (!job_done) @(negedge clk);
    expect_eq("job_err", 128'(job_err), 128'd0);
  endtask

  initial begin
    for (int i = 0; i < 32; i++) src[i] = {4{32'hA5A5_0000 + 32'(i)}};
    for (int i = 0; i < MEM_ROWS; i++) dram[i] = 128'(i);
    repeat (3) @(posedge clk);
    rst_n = 1'b1;

    // 20 rows starting 5 rows below the 4 KiB boundary: bursts of 5 and 15
    run(1'b1, 40'h0FB0, 20, 1);
    for (int r = 0; r < 20; r++) expect_eq("written row", dram[251 + r], src[r]);
    expect_eq("row after the job", dram[271], 128'd271);
    run(1'b0, 40'h0FB0, 20, 1);
    for (int r = 0; r < 20; r++) expect_eq("read-back row", got[r], src[r]);

    // every third row from 0x2000
    run(1'b0, 40'h2000, 6, 3);
    for (int r = 0; r < 6; r++) expect_eq("strided row", got[r], 128'(512 + 3 * r));

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_dma (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_dma, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_dma failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 20000);
    $fatal(1, "tb_tfa_dma: global timeout");
  end

endmodule

`default_nettype wire
