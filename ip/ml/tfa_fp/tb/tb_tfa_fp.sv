//=============================================================================
// Testbench   : tb_tfa_fp
// Description : Self-checking SystemVerilog testbench for tfa_fp.
//
// The cocotb suite checks the RTL against the C golden model. This bench is
// deliberately independent of it: its reference is the simulator's own
// floating point, which is IEEE 754 and agrees with tfa float wherever the
// result is a normal number. So it checks ADD, MUL, F2BF, I2F and MAX on
// random operands whose results are normal, and the rules that differ from
// IEEE (flush, saturation, no NaN) on directed vectors with literal answers.
//
// ADD operands are kept within 24 binades of each other, so that the sum of
// the two floats is exact in double precision and its conversion to single
// is the only rounding - otherwise double rounding could disagree with a
// correctly rounded single-precision add in rare ties.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_fp;

  localparam int unsigned LATENCY    = 3;
  localparam time         CLK_PERIOD = 5ns;
  localparam int unsigned NUM_RANDOM = 40000;

  localparam logic [2:0] OP_ADD = 3'd0, OP_MUL = 3'd1, OP_F2BF = 3'd2,
                         OP_I2F = 3'd3, OP_F2I8 = 3'd4, OP_MAX = 3'd5;

  logic        clk = 1'b0;
  logic        rst_n = 1'b0;
  logic        in_valid = 1'b0;
  logic [2:0]  op = '0;
  logic [31:0] a = '0, b = '0;
  logic        out_valid;
  logic [31:0] y;

  always #(CLK_PERIOD / 2) clk = ~clk;

  tfa_fp dut (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (in_valid),
    .op        (op),
    .a         (a),
    .b         (b),
    .out_valid (out_valid),
    .y         (y)
  );

  //---------------------------------------------------------------------------
  // Scoreboard: one entry per issued operation; check = 0 means don't care
  //---------------------------------------------------------------------------
  typedef struct packed {
    logic        check;
    logic [31:0] want;
    logic [2:0]  op;
    logic [31:0] a;
    logic [31:0] b;
  } entry_t;

  entry_t      pending[$];
  int unsigned error_count = 0;
  int unsigned check_count = 0;
  int unsigned skip_count  = 0;

  always @(posedge clk) begin
    if (rst_n && out_valid) begin
      entry_t e;
      if (pending.size() == 0) begin
        error_count++;
        $error("result with no operation outstanding");
      end else begin
        e = pending.pop_front();
        if (e.check) begin
          check_count++;
          if (y !== e.want) begin
            error_count++;
            if (error_count <= 20) begin
              $error("op %0d a=%08h b=%08h: got %08h want %08h",
                     e.op, e.a, e.b, y, e.want);
            end
          end
        end else begin
          skip_count++;
        end
      end
    end
  end

  //---------------------------------------------------------------------------
  // Reference
  //---------------------------------------------------------------------------
  function automatic logic is_normal(input logic [31:0] v);
    is_normal = (v[30:23] != 8'd0) && (v[30:23] != 8'hFF);
  endfunction

  // Double -> single, round to nearest even, built from $realtobits rather
  // than shortreal: Verilator treats shortreal as real. A result outside the
  // normal single range comes back with exponent 0 or 255, so that
  // is_normal() rejects it.
  function automatic logic [31:0] to_f32(input real r);
    logic [63:0] d;
    int          e;
    logic [24:0] m;      // 1.23 bits plus room for the rounding carry
    logic        up;
    d = $realtobits(r);
    if (d[62:0] == 63'd0) begin
      to_f32 = {d[63], 31'd0};
    end else begin
      e  = int'(d[62:52]) - 1023 + 127;
      m  = {2'b01, d[51:29]};
      up = d[28] && ((|d[27:0]) || d[29]);
      m  = m + {24'd0, up};
      if (m[24]) begin
        m = m >> 1;
        e = e + 1;
      end
      if (e <= 0) begin
        to_f32 = {d[63], 31'd0};
      end else if (e >= 255) begin
        to_f32 = {d[63], 8'hFF, 23'd0};
      end else begin
        to_f32 = {d[63], 8'(e), m[22:0]};
      end
    end
  endfunction

  // Single -> double for normal inputs (all this bench feeds it).
  function automatic real from_f32(input logic [31:0] v);
    logic [63:0] d;
    d = {v[31], 11'(int'(v[30:23]) - 127 + 1023), v[22:0], 29'd0};
    from_f32 = $bitstoreal(d);
  endfunction

  // bf16 RNE by the integer formula; saturation outside the scope (normal in)
  function automatic logic [31:0] to_bf16(input logic [31:0] v);
    logic [31:0] r;
    r = v + 32'h7FFF + {31'd0, v[16]};
    to_bf16 = {r[31:16], 16'h0};
  endfunction

  task automatic issue(input logic [2:0] o, input logic [31:0] x,
                       input logic [31:0] z, input logic check,
                       input logic [31:0] want);
    entry_t e;
    @(negedge clk);
    in_valid = 1'b1;
    op = o;
    a = x;
    b = z;
    e.check = check;
    e.want = want;
    e.op = o;
    e.a = x;
    e.b = z;
    pending.push_back(e);
  endtask

  task automatic idle_cycle();
    @(negedge clk);
    in_valid = 1'b0;
  endtask

  function automatic logic [31:0] rand_normal(input int unsigned exp_lo,
                                              input int unsigned exp_hi);
    logic [7:0] e;
    e = 8'($urandom_range(exp_hi, exp_lo));
    rand_normal = {1'($urandom), e, 23'($urandom)};
  endfunction

  //---------------------------------------------------------------------------
  // Stimulus
  //---------------------------------------------------------------------------
  initial begin
    logic [31:0] x, z, w;
    int unsigned ea;
    int          iv;
    real         rx, rz;

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    // --- directed: the rules that differ from IEEE ---------------------------
    issue(OP_ADD, 32'h8000_0000, 32'h8000_0000, 1'b1, 32'h8000_0000);
    issue(OP_ADD, 32'h3F80_0000, 32'hBF80_0000, 1'b1, 32'h0000_0000);
    issue(OP_ADD, 32'h7F80_0000, 32'h0000_0000, 1'b1, 32'h7F7F_FFFF);
    issue(OP_ADD, 32'h7FC0_0001, 32'h3F80_0000, 1'b1, 32'h7F7F_FFFF);
    issue(OP_ADD, 32'h7F7F_FFFF, 32'h7F7F_FFFF, 1'b1, 32'h7F7F_FFFF);
    issue(OP_ADD, 32'h0080_0000, 32'h8080_0001, 1'b1, 32'h8000_0000);
    issue(OP_ADD, 32'h0000_0001, 32'h3F80_0000, 1'b1, 32'h3F80_0000);
    issue(OP_MUL, 32'h0D80_0000, 32'h3200_0000, 1'b1, 32'h0000_0000);
    issue(OP_MUL, 32'h7F80_0000, 32'hBF80_0000, 1'b1, 32'hFF7F_FFFF);
    issue(OP_F2BF, 32'h7F7F_FFFF, 32'h0, 1'b1, 32'h7F7F_0000);
    issue(OP_F2BF, 32'h807F_FFFF, 32'h0, 1'b1, 32'h8000_0000);
    issue(OP_I2F, 32'h8000_0000, 32'h0, 1'b1, 32'hCF00_0000);
    issue(OP_F2I8, 32'h4020_0000, 32'h0, 1'b1, 32'h0000_0002);   // 2.5 -> 2
    issue(OP_F2I8, 32'hC060_0000, 32'h0, 1'b1, 32'hFFFF_FFFC);   // -3.5 -> -4
    issue(OP_F2I8, 32'h42FD_3333, 32'h2, 1'b1, 32'h0000_007F);   // 126.6 + 2
    issue(OP_F2I8, 32'h42C8_0000, 32'h80, 1'b1, 32'hFFFF_FFE4);  // 100 - 128
    issue(OP_MAX, 32'h8000_0000, 32'h0000_0000, 1'b1, 32'h8000_0000);
    issue(OP_MAX, 32'h7F80_0000, 32'h3F80_0000, 1'b1, 32'h7F7F_FFFF);
    issue(3'd6, 32'h3F80_0000, 32'h3F80_0000, 1'b1, 32'h0);
    issue(3'd7, 32'h3F80_0000, 32'h3F80_0000, 1'b1, 32'h0);
    idle_cycle();

    // --- random: IEEE reference where the result is normal -------------------
    for (int unsigned n = 0; n < NUM_RANDOM; n++) begin
      case ($urandom_range(4, 0))
        0: begin  // ADD, operands within 24 binades
          x  = rand_normal(30, 220);
          ea = int'(x[30:23]) + $urandom_range(48, 0) - 24;
          z  = rand_normal(ea, ea);
          rx = from_f32(x) + from_f32(z);
          w  = to_f32(rx);
          issue(OP_ADD, x, z, is_normal(w) || rx == 0.0, (rx == 0.0) ? 32'h0 : w);
        end
        1: begin  // MUL, b rounded to bf16 by construction
          x  = rand_normal(1, 254);
          z  = {rand_normal(1, 254) & 32'hFFFF_0000};
          rx = from_f32(x) * from_f32(z);           // exact in double
          w  = to_f32(rx);
          issue(OP_MUL, x, z, is_normal(w), w);
        end
        2: begin  // F2BF
          x = rand_normal(1, 253);
          if ($urandom_range(3, 0) == 0) begin
            x[15:0] = 16'h8000;                      // a tie
          end
          issue(OP_F2BF, x, 32'h0, 1'b1, to_bf16(x));
        end
        3: begin  // I2F
          iv = int'($urandom) >>> $urandom_range(31, 0);
          w  = to_f32(real'(iv));
          issue(OP_I2F, iv, 32'h0, 1'b1, w);
        end
        default: begin  // MAX
          x  = rand_normal(1, 254);
          z  = ($urandom_range(3, 0) == 0) ? x : rand_normal(1, 254);
          rx = from_f32(x);
          rz = from_f32(z);
          issue(OP_MAX, x, z, 1'b1, (rz > rx) ? z : x);
        end
      endcase
      if ($urandom_range(15, 0) == 0) begin
        idle_cycle();
      end
    end
    idle_cycle();

    repeat (LATENCY + 8) @(posedge clk);

    // --- verdict -------------------------------------------------------------
    if (pending.size() != 0) begin
      error_count++;
      $error("%0d operation(s) never produced a result", pending.size());
    end
    if (check_count < NUM_RANDOM * 9 / 10) begin
      error_count++;
      $error("only %0d of the random results were checkable", check_count);
    end

    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_fp (%0d checks, %0d unchecked)",
               check_count, skip_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_fp, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_fp failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 1000000);
    $fatal(1, "tb_tfa_fp: global timeout");
  end

endmodule

`default_nettype wire
