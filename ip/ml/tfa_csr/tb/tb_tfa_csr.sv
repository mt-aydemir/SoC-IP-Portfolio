//=============================================================================
// Testbench   : tb_tfa_csr
// Description : Self-checking SystemVerilog testbench for tfa_csr.
//
// A short directed sequence on the register port: identification, the
// enable and its resume pulse, the ring registers and the doorbell, an
// interrupt raised, masked, enabled and cleared.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_csr;

  localparam time CLK_PERIOD = 5ns;

  logic clk = 1'b0, rst_n = 1'b0;
  always #(CLK_PERIOD / 2) clk = ~clk;

  logic        reg_valid = 1'b0, reg_write = 1'b0, reg_ready, reg_error;
  logic [11:0] reg_addr = '0;
  logic [31:0] reg_wdata = '0, reg_rdata;
  logic [3:0]  reg_strb = 4'hF;
  logic        enable, soft_reset, resume, doorbell, irq;
  logic [39:0] cmdq_base;
  logic [4:0]  cmdq_size_log2;
  logic [16:0] cmdq_tail;
  logic        ev_cmd_irq = 1'b0;
  logic [7:0][31:0] sreg;

  initial for (int i = 0; i < 8; i++) sreg[i] = 32'(i);

  tfa_csr dut (
    .clk (clk), .rst_n (rst_n),
    .reg_valid (reg_valid), .reg_ready (reg_ready), .reg_write (reg_write),
    .reg_addr (reg_addr), .reg_wdata (reg_wdata), .reg_strb (reg_strb),
    .reg_rdata (reg_rdata), .reg_error (reg_error),
    .enable (enable), .soft_reset (soft_reset), .resume (resume),
    .cmdq_base (cmdq_base), .cmdq_size_log2 (cmdq_size_log2), .cmdq_tail (cmdq_tail),
    .doorbell (doorbell),
    .busy (1'b0), .halted (1'b0), .err_code (8'd0), .err_info (17'd0),
    .cmdq_head (17'd3), .ev_cmd_irq (ev_cmd_irq), .ev_error (1'b0), .domain (1'b0),
    .sreg (sreg), .perf_gemm (1'b0), .perf_vu (1'b0), .perf_rd_bytes (5'd0),
    .perf_wr_bytes (5'd0), .irq (irq)
  );

  int unsigned error_count = 0, check_count = 0;

  task automatic expect_eq(input string what, input logic [31:0] got, input logic [31:0] want);
    check_count++;
    if (got !== want) begin
      error_count++;
      $error("%s: got %08h, want %08h", what, got, want);
    end
  endtask

  task automatic wr(input logic [11:0] a, input logic [31:0] d);
    @(negedge clk);
    reg_valid <= 1'b1; reg_write <= 1'b1; reg_addr <= a; reg_wdata <= d;
    @(negedge clk);
    reg_valid <= 1'b0; reg_write <= 1'b0;
  endtask

  task automatic rd(input logic [11:0] a, output logic [31:0] d);
    @(negedge clk);
    reg_valid <= 1'b1; reg_write <= 1'b0; reg_addr <= a;
    #1 d = reg_rdata;
    @(negedge clk);
    reg_valid <= 1'b0;
  endtask

  logic [31:0] v;
  logic        saw_resume = 1'b0, saw_bell = 1'b0;   // written only below

  // The pulses are caught on their own rising edge, and each flag has this
  // one writer: Verilator 5.020 --timing without --trace lost the flag's
  // update when the main initial block also assigned it.
  always @(posedge resume)   saw_resume = 1'b1;
  always @(posedge doorbell) saw_bell   = 1'b1;

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    rd(12'h000, v); expect_eq("ID", v, 32'h7FA0_0100);
    rd(12'h004, v); expect_eq("GEOMETRY", v, 32'h0008_0810);
    wr(12'h010, 32'd1);
    @(negedge clk);
    expect_eq("ENABLE", {31'd0, enable}, 32'd1);
    expect_eq("resume pulse", {31'd0, saw_resume}, 32'd1);
    wr(12'h020, 32'hDEAD_BEEF); rd(12'h020, v); expect_eq("BASE_LO", v, 32'hDEAD_BEE0);
    wr(12'h028, 32'd5);         rd(12'h028, v); expect_eq("SIZE", v, 32'd5);
    wr(12'h02C, 32'd70);        rd(12'h02C, v); expect_eq("TAIL mod 64", v, 32'd6);
    @(negedge clk);
    expect_eq("doorbell", {31'd0, saw_bell}, 32'd1);
    rd(12'h030, v); expect_eq("HEAD", v, 32'd3);
    rd(12'h08C, v); expect_eq("SREG3", v, 32'd3);
    @(negedge clk); ev_cmd_irq <= 1'b1;
    @(negedge clk); ev_cmd_irq <= 1'b0;
    expect_eq("irq masked", {31'd0, irq}, 32'd0);
    wr(12'h018, 32'd1);
    @(negedge clk);
    expect_eq("irq enabled", {31'd0, irq}, 32'd1);
    wr(12'h01C, 32'd1);
    @(negedge clk);
    expect_eq("irq cleared", {31'd0, irq}, 32'd0);

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_csr (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_csr, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_csr failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 10000);
    $fatal(1, "tb_tfa_csr: global timeout");
  end

endmodule

`default_nettype wire
