//=============================================================================
// Testbench   : tb_tfm_accel
// Description : Self-checking SystemVerilog testbench for tfm_accel.
//
// A zero-wait AXI4 memory holds the command ring and the data. The program
// loads two VSPM rows (eight 1.0 and eight 2.0 in bf16), adds them, stores
// the sum and retires a NOP with its IRQ bit; the sum must be eight 3.0 in
// DRAM, HEAD must be 4 and the interrupt raised. A command with an unknown
// opcode must then halt the machine with error 0x01 and ERR_INFO = 4.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfm_accel;

  localparam time CLK_PERIOD = 6.5ns;
  localparam int  MEM_ROWS   = 4096;           // 64 KiB of DRAM

  logic clk = 1'b0, rst_n = 1'b0;
  always #(CLK_PERIOD / 2) clk = ~clk;

  // AXI4-Lite
  logic        awvalid = 1'b0, wvalid = 1'b0, bready = 1'b0, arvalid = 1'b0, rready = 1'b0;
  logic        awready, wready, bvalid, arready, rvalid, irq;
  logic [11:0] awaddr = '0, araddr = '0;
  logic [31:0] wdata = '0, rdata;
  logic [1:0]  bresp, rresp;

  // AXI4 memory
  logic         m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
  logic [39:0]  m_araddr, m_awaddr;
  logic [7:0]   m_arlen, m_awlen;
  logic [2:0]   m_arsize, m_awsize;
  logic [1:0]   m_arburst, m_awburst, m_rresp, m_bresp;
  logic [127:0] m_rdata, m_wdata;
  logic         m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
  logic [15:0]  m_wstrb;

  tfm_accel #(
    .ARRAY_N (8), .ASPM_KB (8), .WSPM_KB (8), .VSPM_KB (8), .ACC_ROWS (64),
    .PARAM_ROWS (64), .ADDR_W (40)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .s_axil_awvalid (awvalid), .s_axil_awready (awready), .s_axil_awaddr (awaddr),
    .s_axil_awprot (3'd0), .s_axil_wvalid (wvalid), .s_axil_wready (wready),
    .s_axil_wdata (wdata), .s_axil_wstrb (4'hF), .s_axil_bvalid (bvalid),
    .s_axil_bready (bready), .s_axil_bresp (bresp), .s_axil_arvalid (arvalid),
    .s_axil_arready (arready), .s_axil_araddr (araddr), .s_axil_arprot (3'd0),
    .s_axil_rvalid (rvalid), .s_axil_rready (rready), .s_axil_rdata (rdata),
    .s_axil_rresp (rresp),
    .m_axi_arvalid (m_arvalid), .m_axi_arready (m_arready), .m_axi_araddr (m_araddr),
    .m_axi_arlen (m_arlen), .m_axi_arsize (m_arsize), .m_axi_arburst (m_arburst),
    .m_axi_rvalid (m_rvalid), .m_axi_rready (m_rready), .m_axi_rdata (m_rdata),
    .m_axi_rresp (m_rresp), .m_axi_rlast (m_rlast),
    .m_axi_awvalid (m_awvalid), .m_axi_awready (m_awready), .m_axi_awaddr (m_awaddr),
    .m_axi_awlen (m_awlen), .m_axi_awsize (m_awsize), .m_axi_awburst (m_awburst),
    .m_axi_wvalid (m_wvalid), .m_axi_wready (m_wready), .m_axi_wdata (m_wdata),
    .m_axi_wstrb (m_wstrb), .m_axi_wlast (m_wlast),
    .m_axi_bvalid (m_bvalid), .m_axi_bready (m_bready), .m_axi_bresp (m_bresp),
    .irq (irq)
  );

  int unsigned error_count = 0, check_count = 0;

  task automatic expect_eq(input string what, input logic [127:0] got,
                           input logic [127:0] want);
    check_count++;
    if (got !== want) begin
      error_count++;
      $error("%s: got %0h, want %0h", what, got, want);
    end
  endtask

  //---------------------------------------------------------------------------
  // AXI4 memory: always ready, one burst at a time per channel
  //---------------------------------------------------------------------------
  logic [127:0] dram [MEM_ROWS];
  logic [39:0]  r_addr, w_addr;
  logic [8:0]   r_left;
  logic         r_busy, w_busy, b_pend;

  assign m_arready = !r_busy;
  assign m_rvalid  = r_busy;
  assign m_rdata   = dram[r_addr[15:4]];
  assign m_rresp   = 2'b00;
  assign m_rlast   = (r_left == 9'd1);
  assign m_awready = !w_busy && !b_pend;
  assign m_wready  = w_busy;
  assign m_bvalid  = b_pend;
  assign m_bresp   = 2'b00;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      r_busy <= 1'b0; w_busy <= 1'b0; b_pend <= 1'b0;
    end else begin
      if (m_arvalid && m_arready) begin
        r_busy <= 1'b1; r_addr <= m_araddr; r_left <= 9'(m_arlen) + 9'd1;
      end else if (m_rvalid && m_rready) begin
        r_addr <= r_addr + 40'd16; r_left <= r_left - 9'd1;
        if (m_rlast) r_busy <= 1'b0;
      end
      if (m_awvalid && m_awready) begin
        w_busy <= 1'b1; w_addr <= m_awaddr;
      end else if (m_wvalid && m_wready) begin
        dram[w_addr[15:4]] <= m_wdata;
        w_addr <= w_addr + 40'd16;
        if (m_wlast) begin
          w_busy <= 1'b0; b_pend <= 1'b1;
        end
      end
      if (m_bvalid && m_bready) b_pend <= 1'b0;
    end
  end

  //---------------------------------------------------------------------------
  // AXI4-Lite master
  //---------------------------------------------------------------------------
  // Handshakes are sampled mid-cycle, after the DUT's outputs have settled
  task automatic reg_wr(input logic [11:0] a, input logic [31:0] d);
    logic aw_hs, w_hs;
    @(negedge clk);
    awvalid = 1'b1; awaddr = a; wvalid = 1'b1; wdata = d;
    while (awvalid || wvalid) begin
      #1;
      aw_hs = awvalid && awready;
      w_hs  = wvalid && wready;
      @(negedge clk);
      if (aw_hs) awvalid = 1'b0;
      if (w_hs)  wvalid  = 1'b0;
    end
    bready = 1'b1;
    do begin
      #1 aw_hs = bvalid;
      @(negedge clk);
    end while (!aw_hs);
    bready = 1'b0;
  endtask

  task automatic reg_rd(input logic [11:0] a, output logic [31:0] d);
    logic hs;
    @(negedge clk);
    arvalid = 1'b1; araddr = a;
    do begin
      #1 hs = arready;
      @(negedge clk);
    end while (!hs);
    arvalid = 1'b0;
    rready = 1'b1;
    do begin
      #1 hs = rvalid;
      d = rdata;
      @(negedge clk);
    end while (!hs);
    rready = 1'b0;
  endtask

  task automatic wait_idle();
    logic [31:0] s;
    for (int i = 0; i < 2000; i++) begin
      reg_rd(12'h014, s);
      if (!s[0]) return;
    end
    error_count++;
    $error("accelerator never went idle");
  endtask

  //---------------------------------------------------------------------------
  // Commands (specification section 7)
  //---------------------------------------------------------------------------
  function automatic logic [127:0] c_dma(input logic store, input logic [39:0] ddr,
                                         input logic [2:0] region, input logic [15:0] row,
                                         input logic [15:0] rows);
    c_dma = '0;
    c_dma[7:0]     = store ? 8'h11 : 8'h10;
    c_dma[55:16]   = ddr;
    c_dma[66:64]   = region;
    c_dma[95:80]   = row;
    c_dma[111:96]  = rows;
  endfunction

  function automatic logic [127:0] c_vadd(input logic [15:0] d, input logic [15:0] a,
                                          input logic [15:0] b, input logic [15:0] len);
    c_vadd = '0;
    c_vadd[7:0]   = 8'h40;
    c_vadd[31:16] = d;
    c_vadd[47:32] = a;
    c_vadd[63:48] = b;
    c_vadd[79:64] = len;
  endfunction

  logic [31:0] v;

  initial begin
    for (int i = 0; i < MEM_ROWS; i++) dram[i] = '0;
    dram[256] = {8{16'h3F80}};                  // 1.0 at 0x1000
    dram[257] = {8{16'h4000}};                  // 2.0 at 0x1010
    dram[0] = c_dma(1'b0, 40'h1000, 3'd2, 16'd0, 16'd2);
    dram[1] = c_vadd(16'd2, 16'd0, 16'd1, 16'd8);
    dram[2] = c_dma(1'b1, 40'h2000, 3'd2, 16'd2, 16'd1);
    dram[3] = 128'h100;                         // NOP with IRQ
    dram[4] = 128'h77;                          // unknown opcode

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    reg_rd(12'h000, v); expect_eq("ID", 128'(v), 128'h7FA0_0100);
    reg_wr(12'h020, 32'd0);                     // ring at 0
    reg_wr(12'h028, 32'd4);                     // 16 slots
    reg_wr(12'h018, 32'd3);                     // both interrupts
    reg_wr(12'h010, 32'd1);                     // ENABLE
    reg_wr(12'h02C, 32'd4);                     // TAIL: four commands
    wait_idle();
    expect_eq("sum in DRAM", dram[512], {8{16'h4040}});
    reg_rd(12'h030, v); expect_eq("HEAD", 128'(v), 128'd4);
    reg_rd(12'h01C, v); expect_eq("IRQ_STAT", 128'(v), 128'd1);
    expect_eq("irq", 128'(irq), 128'd1);
    reg_wr(12'h01C, 32'd1);

    reg_wr(12'h02C, 32'd5);                     // the bad command
    wait_idle();
    reg_rd(12'h014, v); expect_eq("STATUS", 128'(v), 128'h0000_0102);
    reg_rd(12'h034, v); expect_eq("ERR_INFO", 128'(v), 128'd4);
    reg_rd(12'h01C, v); expect_eq("IRQ_STAT", 128'(v), 128'd2);
    reg_wr(12'h010, 32'd3);                     // SOFT_RESET
    reg_rd(12'h014, v); expect_eq("STATUS after reset", 128'(v), 128'd0);
    reg_rd(12'h030, v); expect_eq("HEAD after reset", 128'(v), 128'd0);

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfm_accel (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfm_accel, %0d error(s)", error_count);
      $fatal(1, "tb_tfm_accel failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 200000);
    $fatal(1, "tb_tfm_accel: global timeout");
  end

endmodule

`default_nettype wire
