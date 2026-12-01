//=============================================================================
// Testbench   : tb_tfa_gemm
// Description : Self-checking SystemVerilog testbench for tfa_gemm.
//
// Independent of the C golden model the cocotb suite uses: at ARRAY_N = 8,
// a tile W[k][m] = k + 1 for m = k, 2 for m = k + 1 (mod 8), 0 otherwise,
// and activations a[k] = v + k, so every result is known in closed form.
// Then an accumulation, a DRAINQ with a unit scale (out = acc), a transposed
// DRAINQ, and a DRAINF with scale 0.5 - every value checked by hand formula.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_gemm;

  localparam int unsigned N = 8;
  localparam time CLK_PERIOD = 5ns;

  logic clk = 1'b0, rst_n = 1'b0;
  always #(CLK_PERIOD / 2) clk = ~clk;

  logic        cmd_valid = 1'b0, cmd_ready, done;
  logic [7:0]  cmd_op = '0;
  logic [15:0] cmd_w_row = '0, cmd_a_row = '0, cmd_acc_row = '0, cmd_count = '0;
  logic [15:0] cmd_dst_row = '0, cmd_p_row = '0;
  logic        cmd_accumulate = 1'b0, cmd_transpose = 1'b0, cmd_relu = 1'b0;
  logic [31:0] cmd_scale = '0;

  logic          wsp_rd_en, asp_rd_en, par_rd_en, acc_rd_en, acc_wr_en, q_wr_en, v_wr_en;
  logic [15:0]   wsp_rd_addr, asp_rd_addr, par_rd_addr, acc_rd_addr, acc_wr_addr;
  logic [15:0]   q_wr_addr, v_wr_addr;
  logic [N*8-1:0]  wsp_rd_data = '0, asp_rd_data = '0, q_wr_data;
  logic [127:0]    par_rd_data = '0, v_wr_data;
  logic [N*32-1:0] acc_rd_data = '0, acc_wr_data;

  tfa_gemm #(.ARRAY_N(N)) dut (
    .clk (clk), .rst_n (rst_n),
    .cmd_valid (cmd_valid), .cmd_ready (cmd_ready), .cmd_op (cmd_op),
    .cmd_w_row (cmd_w_row), .cmd_a_row (cmd_a_row), .cmd_acc_row (cmd_acc_row),
    .cmd_count (cmd_count), .cmd_accumulate (cmd_accumulate),
    .cmd_dst_row (cmd_dst_row), .cmd_p_row (cmd_p_row),
    .cmd_transpose (cmd_transpose), .cmd_relu (cmd_relu), .cmd_scale (cmd_scale),
    .done (done),
    .wsp_rd_en (wsp_rd_en), .wsp_rd_addr (wsp_rd_addr), .wsp_rd_data (wsp_rd_data),
    .asp_rd_en (asp_rd_en), .asp_rd_addr (asp_rd_addr), .asp_rd_data (asp_rd_data),
    .par_rd_en (par_rd_en), .par_rd_addr (par_rd_addr), .par_rd_data (par_rd_data),
    .acc_rd_en (acc_rd_en), .acc_rd_addr (acc_rd_addr), .acc_rd_data (acc_rd_data),
    .acc_wr_en (acc_wr_en), .acc_wr_addr (acc_wr_addr), .acc_wr_data (acc_wr_data),
    .q_wr_en (q_wr_en), .q_wr_addr (q_wr_addr), .q_wr_data (q_wr_data),
    .v_wr_en (v_wr_en), .v_wr_addr (v_wr_addr), .v_wr_data (v_wr_data)
  );

  // Memories: WSPM, ASPM (also the DRAINQ destination), PARAM, ACC, VSPM
  logic [N*8-1:0]  wspm [64];
  logic [N*8-1:0]  aspm [64];
  logic [127:0]    param [16];
  logic [N*32-1:0] acc [32];
  logic [127:0]    vspm [64];

  always @(posedge clk) begin
    if (wsp_rd_en) wsp_rd_data <= wspm[wsp_rd_addr[5:0]];
    if (asp_rd_en) asp_rd_data <= aspm[asp_rd_addr[5:0]];
    if (par_rd_en) par_rd_data <= param[par_rd_addr[3:0]];
    if (acc_rd_en) acc_rd_data <= acc[acc_rd_addr[4:0]];
    if (acc_wr_en) acc[acc_wr_addr[4:0]] <= acc_wr_data;
    if (q_wr_en)   aspm[q_wr_addr[5:0]] <= q_wr_data;
    if (v_wr_en)   vspm[v_wr_addr[5:0]] <= v_wr_data;
  end

  int unsigned error_count = 0, check_count = 0;

  task automatic run(input logic [7:0] op, input logic [15:0] w_row, input logic [15:0] a_row,
                     input logic [15:0] acc_row, input logic [15:0] count, input logic accum,
                     input logic [15:0] dst_row, input logic transpose,
                     input logic [31:0] scale);
    int guard;
    @(negedge clk);
    while (!cmd_ready) @(negedge clk);
    cmd_valid = 1'b1;
    cmd_op = op; cmd_w_row = w_row; cmd_a_row = a_row; cmd_acc_row = acc_row;
    cmd_count = count; cmd_accumulate = accum; cmd_dst_row = dst_row; cmd_p_row = 16'd0;
    cmd_transpose = transpose; cmd_relu = 1'b0; cmd_scale = scale;
    @(negedge clk);
    cmd_valid = 1'b0;
    guard = 0;
    while (!done && guard < 2000) begin
      @(negedge clk);
      guard++;
    end
    if (!done) begin
      error_count++;
      $error("command %02h never completed", op);
    end
    @(negedge clk);
  endtask

  task automatic expect_eq(input string what, input int got, input int want);
    check_count++;
    if (got != want) begin
      error_count++;
      $error("%s: got %0d, want %0d", what, got, want);
    end
  endtask

  // res[v][m] = (m + 1) * a[m] + 2 * a[m - 1 mod N],  a[k] = v + k
  function automatic int expected(input int v, input int m);
    int km1;
    km1 = (m + N - 1) % N;
    expected = (m + 1) * (v + m) + 2 * (v + km1);
  endfunction

  initial begin
    for (int k = 0; k < N; k++) begin
      wspm[k] = '0;
      wspm[k][8*k +: 8] = 8'(k + 1);
      wspm[k][8*((k + 1) % N) +: 8] = 8'd2;
    end
    for (int v = 0; v < 8; v++) begin
      for (int k = 0; k < N; k++) aspm[v][8*k +: 8] = 8'(v + k);
    end
    // unit requantisation: (acc + 0) * 2^20 >> 20, window [-128, 127]
    for (int c = 0; c < N; c++) begin
      param[c] = '0;
      param[c][55:32] = 24'h10_0000;
      param[c][69:64] = 6'd20;
      param[c][87:80] = 8'h80;
      param[c][95:88] = 8'h7F;
    end

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // GEMM, then the same tile accumulated on top: ACC = 2 * res
    run(8'h20, 16'd0, 16'd0, 16'd0, 16'd8, 1'b0, 16'd0, 1'b0, 32'd0);
    for (int v = 0; v < 8; v++)
      for (int m = 0; m < N; m++)
        expect_eq("GEMM", int'($signed(acc[v][32*m +: 32])), expected(v, m));
    run(8'h20, 16'd0, 16'd0, 16'd0, 16'd8, 1'b1, 16'd0, 1'b0, 32'd0);
    for (int v = 0; v < 8; v++)
      for (int m = 0; m < N; m++)
        expect_eq("GEMM acc", int'($signed(acc[v][32*m +: 32])), 2 * expected(v, m));

    // DRAINQ rows 0..3 unit scale into ASPM rows 20..23 (values fit in int8)
    run(8'h20, 16'd0, 16'd0, 16'd8, 16'd2, 1'b0, 16'd0, 1'b0, 32'd0);
    run(8'h30, 16'd0, 16'd0, 16'd8, 16'd2, 1'b0, 16'd20, 1'b0, 32'd0);
    for (int v = 0; v < 2; v++)
      for (int m = 0; m < N; m++)
        expect_eq("DRAINQ", int'($signed(aspm[20 + v][8*m +: 8])), expected(v, m));

    // transposed: 8 rows from ACC 8..15 (the 2 above plus 6 fresh ones)
    run(8'h20, 16'd0, 16'd0, 16'd8, 16'd8, 1'b0, 16'd0, 1'b0, 32'd0);
    for (int r = 8; r < 16; r++)
      for (int m = 0; m < N; m++) acc[r][32*m +: 32] = 32'(m - r);   // small values
    run(8'h30, 16'd0, 16'd0, 16'd8, 16'd8, 1'b0, 16'd30, 1'b1, 32'd0);
    for (int j = 0; j < N; j++)
      for (int i = 0; i < N; i++)
        expect_eq("DRAINQ transposed", int'($signed(aspm[30 + j][8*i +: 8])), j - (8 + i));

    // DRAINF, scale 0.5: ACC row 0 (= res row 0) -> VSPM row 40
    run(8'h20, 16'd0, 16'd0, 16'd0, 16'd1, 1'b0, 16'd0, 1'b0, 32'd0);
    run(8'h31, 16'd0, 16'd0, 16'd0, 16'd1, 1'b0, 16'd40, 1'b0, 32'h3F00_0000);
    for (int m = 0; m < N; m++) begin
      int e2;
      // bf16 of an exact half-integer below 256: build it by hand
      e2 = expected(0, m);
      check_count++;
      if ($bitstoreal({vspm[40][16*m + 15],
                       11'(int'(vspm[40][16*m + 7 +: 8]) - 127 + 1023),
                       vspm[40][16*m +: 7], 45'd0}) != real'(e2) / 2.0) begin
        error_count++;
        $error("DRAINF element %0d: %04h, want %0d / 2", m, vspm[40][16*m +: 16], e2);
      end
    end

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_gemm (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_gemm, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_gemm failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 200000);
    $fatal(1, "tb_tfa_gemm: global timeout");
  end

endmodule

`default_nettype wire
