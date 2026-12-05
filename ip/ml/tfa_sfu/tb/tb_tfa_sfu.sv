//=============================================================================
// Testbench   : tb_tfa_sfu
// Description : Self-checking SystemVerilog testbench for tfa_sfu.
//
// Independent of the C golden model, which the cocotb suite uses: the
// reference here is the mathematics, through the simulator's $exp and $sqrt,
// and the checks are the accuracy bounds of the specification rather than
// bit equality. A table entry off by one, an interpolation that rounds the
// wrong way at a segment end or an exponent off by one in packing shows up
// here even if the model shared the mistake.
//
//   EXP     |y - e^x| / e^x                      < 1e-4,  x in [-80, 80]
//   RECIP   |y - 1/x| * |x|                      < 1e-4
//   RSQRT   |y - 1/sqrt(x)| * sqrt(x)            < 1e-4;  x <= 0 -> max, domain
//   GELU    |y - x sigma(1.702 x)| / max(1, |x|) < 2e-4,  x a bf16 in [-12, 12]
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_sfu;

  localparam int unsigned LATENCY    = 13;
  localparam time         CLK_PERIOD = 5ns;
  localparam int unsigned NUM_RANDOM = 40000;

  logic        clk = 1'b0;
  logic        rst_n = 1'b0;
  logic        in_valid = 1'b0;
  logic [1:0]  func = '0;
  logic [31:0] x = '0;
  logic        out_valid;
  logic [31:0] y;
  logic        domain;

  always #(CLK_PERIOD / 2) clk = ~clk;

  tfa_sfu dut (
    .clk       (clk),
    .rst_n     (rst_n),
    .in_valid  (in_valid),
    .func      (func),
    .x         (x),
    .out_valid (out_valid),
    .y         (y),
    .domain    (domain)
  );

  //---------------------------------------------------------------------------
  // Conversions through $realtobits (Verilator treats shortreal as real)
  //---------------------------------------------------------------------------
  function automatic logic [31:0] to_f32(input real r);
    logic [63:0] d;
    int          e;
    logic [24:0] m;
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
      to_f32 = (e <= 0) ? {d[63], 31'd0} : {d[63], 8'(e), m[22:0]};
    end
  endfunction

  function automatic real from_f32(input logic [31:0] v);
    logic [63:0] d;
    if (v[30:23] == 8'd0) begin
      from_f32 = 0.0;
    end else begin
      d = {v[31], 11'(int'(v[30:23]) - 127 + 1023), v[22:0], 29'd0};
      from_f32 = $bitstoreal(d);
    end
  endfunction

  function automatic real absr(input real r);
    absr = (r < 0.0) ? -r : r;
  endfunction

  //---------------------------------------------------------------------------
  // Scoreboard
  //---------------------------------------------------------------------------
  typedef struct {
    logic [1:0]  func;
    logic [31:0] x;
  } entry_t;

  entry_t      pending[$];
  int unsigned error_count = 0;
  int unsigned check_count = 0;
  real         worst[4] = '{0.0, 0.0, 0.0, 0.0};

  task automatic judge(input entry_t e, input logic [31:0] got, input logic dom);
    real xr, yr, want, err, bound;
    xr = from_f32(e.x);
    yr = from_f32(got);
    err = 0.0;
    bound = 1.0e-4;
    case (e.func)
      2'd0: begin
        want = $exp(xr);
        err = absr(yr - want) / want;
      end
      2'd1: begin
        err = absr(yr * xr - 1.0);
      end
      2'd2: begin
        if (xr <= 0.0) begin
          err = (got == 32'h7F7F_FFFF && dom) ? 0.0 : 1.0;
        end else begin
          err = absr(yr * $sqrt(xr) - 1.0);
        end
      end
      default: begin
        xr = from_f32({e.x[31:16], 16'h0});
        want = xr / (1.0 + $exp(-1.702 * xr));
        err = absr(yr - want) / ((absr(xr) > 1.0) ? absr(xr) : 1.0);
        bound = 2.0e-4;
      end
    endcase
    if (e.func != 2'd2 && dom) begin
      err = 1.0;
    end
    check_count++;
    if (err > worst[e.func]) begin
      worst[e.func] = err;
    end
    if (err >= bound) begin
      error_count++;
      if (error_count <= 20) begin
        $error("func %0d x=%08h: y=%08h domain=%0d, error %g", e.func, e.x,
               got, dom, err);
      end
    end
  endtask

  always @(posedge clk) begin
    if (rst_n && out_valid) begin
      if (pending.size() == 0) begin
        error_count++;
        $error("result with no operation outstanding");
      end else begin
        judge(pending.pop_front(), y, domain);
      end
    end
  end

  task automatic issue(input logic [1:0] f, input logic [31:0] v);
    entry_t e;
    @(negedge clk);
    in_valid = 1'b1;
    func = f;
    x = v;
    e.func = f;
    e.x = v;
    pending.push_back(e);
  endtask

  function automatic real urand_real(input real lo, input real hi);
    urand_real = lo + (hi - lo) * (real'($urandom) / 4294967296.0);
  endfunction

  //---------------------------------------------------------------------------
  // Stimulus
  //---------------------------------------------------------------------------
  initial begin
    logic [31:0] v;

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    issue(2'd2, 32'hBF80_0000);       // RSQRT(-1): domain
    issue(2'd2, 32'h0000_0000);       // RSQRT(0): domain

    for (int unsigned n = 0; n < NUM_RANDOM; n++) begin
      case ($urandom_range(3, 0))
        0: issue(2'd0, to_f32(urand_real(-80.0, 80.0)));
        1: begin
          v = {1'($urandom), 8'($urandom_range(252, 2)), 23'($urandom)};
          issue(2'd1, v);
        end
        2: begin
          v = {1'b0, 8'($urandom_range(253, 1)), 23'($urandom)};
          if ($urandom_range(15, 0) == 0) begin
            v[31] = 1'b1;
          end
          issue(2'd2, v);
        end
        default: issue(2'd3, to_f32(urand_real(-12.0, 12.0)));
      endcase
      if ($urandom_range(15, 0) == 0) begin
        @(negedge clk);
        in_valid = 1'b0;
      end
    end
    @(negedge clk);
    in_valid = 1'b0;

    repeat (LATENCY + 8) @(posedge clk);

    if (pending.size() != 0) begin
      error_count++;
      $error("%0d operation(s) never produced a result", pending.size());
    end

    $display("worst error: EXP %g  RECIP %g  RSQRT %g  GELU %g",
             worst[0], worst[1], worst[2], worst[3]);
    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_sfu (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_sfu, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_sfu failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 1000000);
    $fatal(1, "tb_tfa_sfu: global timeout");
  end

endmodule

`default_nettype wire
