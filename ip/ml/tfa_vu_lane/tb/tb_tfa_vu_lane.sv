//=============================================================================
// Testbench   : tb_tfa_vu_lane
// Description : Self-checking SystemVerilog testbench for tfa_vu_lane.
//
// Independent of the C golden model the cocotb suite uses: one element per
// lane operation, with operands chosen so that the exact answer is known by
// hand, and the latency measured for each.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_vu_lane;

  localparam int unsigned LATENCY    = 19;
  localparam time         CLK_PERIOD = 5ns;

  logic        clk = 1'b0;
  logic        rst_n = 1'b0;
  logic [3:0]  op = '0;
  logic [31:0] sk = '0, sj = '0;
  logic [7:0]  zp = '0;
  logic        in_valid = 1'b0;
  logic [15:0] a = '0, b = '0;
  logic [7:0]  a8 = '0;
  logic        out_valid, domain;
  logic [31:0] y;

  always #(CLK_PERIOD / 2) clk = ~clk;

  tfa_vu_lane dut (
    .clk (clk), .rst_n (rst_n), .op (op), .sk (sk), .sj (sj), .zp (zp),
    .in_valid (in_valid), .a (a), .b (b), .a8 (a8),
    .out_valid (out_valid), .y (y), .domain (domain)
  );

  int unsigned error_count = 0;
  int unsigned check_count = 0;

  task automatic check(input string name, input logic [3:0] o,
                       input logic [31:0] k, input logic [31:0] j,
                       input logic [7:0] z, input logic [15:0] ea,
                       input logic [15:0] eb, input logic [7:0] e8,
                       input logic [31:0] want, input logic want_dom);
    int cycles;
    @(negedge clk);
    op = o; sk = k; sj = j; zp = z;
    a = ea; b = eb; a8 = e8;
    in_valid = 1'b1;
    @(negedge clk);
    in_valid = 1'b0;
    cycles = 1;
    while (!out_valid && cycles < LATENCY + 5) begin
      @(negedge clk);
      cycles++;
    end
    check_count++;
    if (!out_valid || cycles != LATENCY || y !== want || domain !== want_dom) begin
      error_count++;
      $error("%s: latency %0d, y=%08h domain=%0d, want y=%08h domain=%0d",
             name, cycles, y, domain, want, want_dom);
    end
  endtask

  initial begin
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // name, op, sk, sj, zp, a,  then  b, a8, expected y, expected domain
    check("ADD", 4'd0, 32'h0, 32'h0, 8'h0, 16'h3F80,
          16'h3F80, 8'h0, 32'h4000_0000, 1'b0);
    check("SUB", 4'd1, 32'h0, 32'h0, 8'h0, 16'h3F80,
          16'h3F80, 8'h0, 32'h0000_0000, 1'b0);
    check("MUL", 4'd2, 32'h0, 32'h0, 8'h0, 16'h3FC0,
          16'h4000, 8'h0, 32'h4040_0000, 1'b0);
    check("ADDS", 4'd3, 32'h3F00_0000, 32'h0, 8'h0, 16'h3F80,
          16'h0, 8'h0, 32'h3FC0_0000, 1'b0);
    check("MULS", 4'd4, 32'h4080_0000, 32'h0, 8'h0, 16'h3F00,
          16'h0, 8'h0, 32'h4000_0000, 1'b0);
    check("EXP", 4'd5, 32'h0, 32'h0, 8'h0, 16'h0000,
          16'h0, 8'h0, 32'h3F80_0000, 1'b0);
    check("GELU", 4'd6, 32'h0, 32'h0, 8'h0, 16'h0000,
          16'h0, 8'h0, 32'h0000_0000, 1'b0);
    check("PASS", 4'd7, 32'h0, 32'h0, 8'h0, 16'h3F80,
          16'h0, 8'h0, 32'h3F80_0000, 1'b0);
    check("SSQ", 4'd8, 32'h0, 32'h3F80_0000, 8'h0, 16'h4040,
          16'h0, 8'h0, 32'h4080_0000, 1'b0);
    check("QUANT", 4'd9, 32'h4000_0000, 32'h0, 8'h1, 16'h3FA0,
          16'h0, 8'h0, 32'h0000_0003, 1'b0);
    check("DEQ", 4'd10, 32'h3F00_0000, 32'h0, 8'h2, 16'h0,
          16'h0, 8'd10, 32'h4080_0000, 1'b0);
    check("SADD", 4'd11, 32'h3F80_0000, 32'h4000_0000, 8'h0, 16'h0,
          16'h0, 8'h0, 32'h4040_0000, 1'b0);
    check("SMUL", 4'd12, 32'h4040_0000, 32'h4000_0000, 8'h0, 16'h0,
          16'h0, 8'h0, 32'h40C0_0000, 1'b0);
    check("SRECIP", 4'd13, 32'h4080_0000, 32'h0, 8'h0, 16'h0,
          16'h0, 8'h0, 32'h3E80_0000, 1'b0);
    check("SRSQRT", 4'd14, 32'hBF80_0000, 32'h0, 8'h0, 16'h0,
          16'h0, 8'h0, 32'h7F7F_FFFF, 1'b1);

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_vu_lane (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_vu_lane, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_vu_lane failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 100000);
    $fatal(1, "tb_tfa_vu_lane: global timeout");
  end

endmodule

`default_nettype wire
