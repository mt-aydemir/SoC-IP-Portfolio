//=============================================================================
// Testbench   : tb_tfa_vu
// Description : Self-checking SystemVerilog testbench for tfa_vu.
//
// Independent of the C golden model the cocotb suite uses: a short program
// on memories filled with exactly representable values, whose results are
// known by hand - an element-wise add, a sum and a max reduction, an
// in-place scale, a quantisation and a dequantisation. The bench is the
// unit's memory: a 64-row VSPM with one-cycle reads, and a 512-byte int8
// scratchpad.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_vu;

  localparam time CLK_PERIOD = 5ns;

  logic         clk = 1'b0;
  logic         rst_n = 1'b0;
  logic         cmd_valid = 1'b0;
  logic         cmd_ready, done;
  logic [7:0]   cmd_op = '0, cmd_zp = '0;
  logic [15:0]  cmd_d = '0, cmd_a = '0, cmd_b = '0, cmd_len = '0;
  logic [2:0]   cmd_sk = '0, cmd_sj = '0, cmd_sm = '0;
  logic [31:0]  cmd_imm = '0;
  logic         ra_en, rb_en, w_en, i8r_en, i8w_en;
  logic [15:0]  ra_addr, rb_addr, w_addr;
  logic [19:0]  i8r_addr, i8w_addr;
  logic [127:0] ra_data = '0, rb_data = '0, w_data;
  logic [63:0]  i8r_data = '0, i8w_data;
  logic [7:0][31:0] sreg;
  logic         domain;

  always #(CLK_PERIOD / 2) clk = ~clk;

  tfa_vu #(.ARRAY_N(16)) dut (
    .clk (clk), .rst_n (rst_n),
    .cmd_valid (cmd_valid), .cmd_ready (cmd_ready), .cmd_op (cmd_op),
    .cmd_d (cmd_d), .cmd_a (cmd_a), .cmd_b (cmd_b), .cmd_len (cmd_len),
    .cmd_sk (cmd_sk), .cmd_sj (cmd_sj), .cmd_sm (cmd_sm), .cmd_zp (cmd_zp),
    .cmd_imm (cmd_imm), .done (done),
    .ra_en (ra_en), .ra_addr (ra_addr), .ra_data (ra_data),
    .rb_en (rb_en), .rb_addr (rb_addr), .rb_data (rb_data),
    .w_en (w_en), .w_addr (w_addr), .w_data (w_data),
    .i8r_en (i8r_en), .i8r_addr (i8r_addr), .i8r_data (i8r_data),
    .i8w_en (i8w_en), .i8w_addr (i8w_addr), .i8w_data (i8w_data),
    .sreg (sreg), .domain (domain), .domain_clear (1'b0)
  );

  //---------------------------------------------------------------------------
  // Memories
  //---------------------------------------------------------------------------
  logic [127:0] vspm [64];
  logic [7:0]   i8 [512];

  always @(posedge clk) begin
    if (ra_en) ra_data <= vspm[ra_addr[5:0]];
    if (rb_en) rb_data <= vspm[rb_addr[5:0]];
    if (i8r_en) begin
      for (int i = 0; i < 8; i++) i8r_data[8*i +: 8] <= i8[i8r_addr[8:0] + 9'(i)];
    end
    if (w_en) vspm[w_addr[5:0]] <= w_data;
    if (i8w_en) begin
      for (int i = 0; i < 8; i++) i8[i8w_addr[8:0] + 9'(i)] <= i8w_data[8*i +: 8];
    end
  end

  function automatic logic [127:0] row_of(input logic [15:0] v);
    row_of = {8{v}};
  endfunction

  //---------------------------------------------------------------------------
  // Commands
  //---------------------------------------------------------------------------
  int unsigned error_count = 0;
  int unsigned check_count = 0;

  task automatic run(input logic [7:0] op, input logic [15:0] d, input logic [15:0] a,
                     input logic [15:0] b, input logic [15:0] len, input logic [2:0] k,
                     input logic [2:0] j, input logic [2:0] m, input logic [7:0] z,
                     input logic [31:0] imm);
    int guard;
    @(negedge clk);
    while (!cmd_ready) @(negedge clk);
    cmd_valid = 1'b1;
    cmd_op = op; cmd_d = d; cmd_a = a; cmd_b = b; cmd_len = len;
    cmd_sk = k; cmd_sj = j; cmd_sm = m; cmd_zp = z; cmd_imm = imm;
    @(negedge clk);
    cmd_valid = 1'b0;
    guard = 0;
    while (!done && guard < 1000) begin
      @(negedge clk);
      guard++;
    end
    if (!done) begin
      error_count++;
      $error("command %02h never completed", op);
    end
    @(negedge clk);
  endtask

  task automatic expect_row(input string what, input int r, input logic [15:0] v);
    check_count++;
    if (vspm[r] !== row_of(v)) begin
      error_count++;
      $error("%s: VSPM row %0d = %032h, want 8 x %04h", what, r, vspm[r], v);
    end
  endtask

  task automatic expect_sreg(input string what, input int r, input logic [31:0] v);
    check_count++;
    if (sreg[r] !== v) begin
      error_count++;
      $error("%s: s%0d = %08h, want %08h", what, r, sreg[r], v);
    end
  endtask

  initial begin
    for (int r = 0; r < 64; r++) begin
      vspm[r] = row_of((r < 4) ? 16'h3F80 : (r < 8) ? 16'h4000 : 16'h0000);
    end
    for (int i = 0; i < 512; i++) i8[i] = 8'h00;

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // rows 8..11 = 1.0 + 2.0
    run(8'h40, 16'd8, 16'd0, 16'd4, 16'd32, 3'd0, 3'd0, 3'd0, 8'd0, 32'd0);
    for (int r = 8; r < 12; r++) expect_row("VADD", r, 16'h4040);
    // s1 = sum of 32 x 3.0 = 96
    run(8'h48, 16'd0, 16'd8, 16'd0, 16'd32, 3'd1, 3'd0, 3'd0, 8'd0, 32'd0);
    expect_sreg("VSUMR", 1, 32'h42C0_0000);
    // s2 = max over rows 0..7 = 2.0
    run(8'h47, 16'd0, 16'd0, 16'd0, 16'd64, 3'd2, 3'd0, 3'd0, 8'd0, 32'd0);
    expect_sreg("VMAXR", 2, 32'h4000_0000);
    // s3 = 0.5; rows 0..3 *= 0.5 in place
    run(8'h50, 16'd0, 16'd0, 16'd0, 16'd0, 3'd3, 3'd0, 3'd0, 8'd0, 32'h3F00_0000);
    run(8'h44, 16'd0, 16'd0, 16'd0, 16'd32, 3'd3, 3'd0, 3'd0, 8'd0, 32'd0);
    for (int r = 0; r < 4; r++) expect_row("VMULS in place", r, 16'h3F00);
    // int8 row 1 = quant(2.0 x 0.5) + 3 = 4
    run(8'h4A, 16'd1, 16'd4, 16'd0, 16'd16, 3'd3, 3'd0, 3'd0, 8'd3, 32'd0);
    for (int i = 16; i < 32; i++) begin
      check_count++;
      if (i8[i] !== 8'd4) begin
        error_count++;
        $error("VQUANT: byte %0d = %0d, want 4", i, i8[i]);
      end
    end
    // s4 = 0.25; rows 20..21 = (4 - 2) x 0.25 = 0.5
    run(8'h50, 16'd0, 16'd0, 16'd0, 16'd0, 3'd4, 3'd0, 3'd0, 8'd0, 32'h3E80_0000);
    run(8'h4B, 16'd20, 16'd1, 16'd0, 16'd16, 3'd4, 3'd0, 3'd0, 8'd2, 32'd0);
    expect_row("VDEQ", 20, 16'h3F00);
    expect_row("VDEQ", 21, 16'h3F00);
    // scalars: s5 = s1 + s2 = 98; s6 = 1/s4 = 4
    run(8'h51, 16'd0, 16'd0, 16'd0, 16'd0, 3'd5, 3'd1, 3'd2, 8'd0, 32'd0);
    expect_sreg("SADD", 5, 32'h42C4_0000);
    run(8'h53, 16'd0, 16'd0, 16'd0, 16'd0, 3'd6, 3'd4, 3'd0, 8'd0, 32'd0);
    expect_sreg("SRECIP", 6, 32'h4080_0000);

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_vu (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_vu, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_vu failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 100000);
    $fatal(1, "tb_tfa_vu: global timeout");
  end

endmodule

`default_nettype wire
