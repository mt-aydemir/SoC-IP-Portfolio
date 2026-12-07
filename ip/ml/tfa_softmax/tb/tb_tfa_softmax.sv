//=============================================================================
// Testbench   : tb_tfa_softmax
// Description : Self-checking SystemVerilog testbench for tfa_softmax.
//
// Independent of the C golden model, which the cocotb suite uses: the
// reference here is the mathematics, a softmax in double precision through
// the simulator's $exp over the same bf16 inputs, and the checks are the
// accuracy bounds of the specification (section 4.5) rather than bit
// equality:
//
//   kept element, p >= 2^-20    |p - softmax| / softmax         <= 8e-3
//   kept element, p <  2^-20    |p - softmax| * 2^20            <= 8e-3
//   masked element              exactly +0
//   a row with a kept element   |sum(p) - 1|                    <= 1e-2
//
// plus the stream itself: every row comes out with as many beats as went
// in, m_keep equal to s_keep and m_last on the last beat. Rows have random
// lengths up to MAX_LEN, score spreads from 2 to 60, offsets of +-70, and
// no mask, random masks or prefix masks; s_valid has random gaps and
// m_ready random back-pressure.
//
// Pass criterion: zero errors reported and "TEST PASSED" printed.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none
`timescale 1ns/1ps

module tb_tfa_softmax;

  localparam int unsigned LANES      = 8;
  localparam int unsigned MAX_LEN    = 1024;
  localparam int unsigned DEPTH      = MAX_LEN / LANES;
  localparam time         CLK_PERIOD = 5ns;
  localparam int unsigned NUM_ROWS   = 60;
  localparam real         REL_BOUND  = 8.0e-3;
  localparam real         SUM_BOUND  = 1.0e-2;

  logic                  clk = 1'b0;
  logic                  rst_n = 1'b0;
  logic                  s_valid = 1'b0;
  logic                  s_ready;
  logic [16*LANES-1:0]   s_data = '0;
  logic [LANES-1:0]      s_keep = '0;
  logic                  s_last = 1'b0;
  logic                  m_valid;
  logic                  m_ready = 1'b0;
  logic [16*LANES-1:0]   m_data;
  logic [LANES-1:0]      m_keep;
  logic                  m_last;
  logic                  overflow;

  always #(CLK_PERIOD / 2) clk = ~clk;

  tfa_softmax #(
    .LANES   (LANES),
    .MAX_LEN (MAX_LEN)
  ) dut (
    .clk      (clk),
    .rst_n    (rst_n),
    .s_valid  (s_valid),
    .s_ready  (s_ready),
    .s_data   (s_data),
    .s_keep   (s_keep),
    .s_last   (s_last),
    .m_valid  (m_valid),
    .m_ready  (m_ready),
    .m_data   (m_data),
    .m_keep   (m_keep),
    .m_last   (m_last),
    .overflow (overflow)
  );

  //---------------------------------------------------------------------------
  // Conversions through $realtobits (Verilator treats shortreal as real)
  //---------------------------------------------------------------------------
  // real -> bf16, round to nearest even; |r| well inside the normal range
  function automatic logic [15:0] to_bf16(input real r);
    logic [63:0] d;
    int          e;
    logic [8:0]  m;
    logic        up;
    d = $realtobits(r);
    if (d[62:0] == 63'd0) begin
      return {d[63], 15'd0};
    end
    e  = int'(d[62:52]) - 1023 + 127;
    m  = {2'b01, d[51:45]};
    up = d[44] && ((|d[43:0]) || d[45]);
    m  = m + {8'd0, up};
    if (m[8]) begin
      m = m >> 1;
      e = e + 1;
    end
    return {d[63], 8'(e), m[6:0]};
  endfunction

  function automatic real from_bf16(input logic [15:0] v);
    if (v[14:7] == 8'd0) begin
      return 0.0;
    end
    return $bitstoreal({v[15], 11'(int'(v[14:7]) - 127 + 1023), v[6:0], 45'd0});
  endfunction

  function automatic real absr(input real r);
    return (r < 0.0) ? -r : r;
  endfunction

  function automatic real urand_real(input real lo, input real hi);
    return lo + (hi - lo) * (real'($urandom) / 4294967296.0);
  endfunction

  //---------------------------------------------------------------------------
  // Expected output: per beat, the keep bits and last flag; per element, the
  // double-precision probability
  //---------------------------------------------------------------------------
  typedef struct packed {
    logic [LANES-1:0] keep;
    logic             last;
  } beat_t;

  beat_t beats_q [$];
  real   p_q     [$];

  int unsigned error_count = 0;
  int unsigned check_count = 0;
  int unsigned rows_done   = 0;
  real         worst       = 0.0;
  real         worst_sum   = 0.0;

  // The row being built. Every queue is emptied explicitly at the start of
  // a row: Verilator 5.020 keeps a queue declared in an automatic task from
  // one call to the next.
  logic [15:0] xs [$];
  logic        ks [$];
  real         xr [$];

  task automatic make_row(input int unsigned nbeats, input real centre, input real spread,
                          input int unsigned mask);
    real         mx, sum;
    int unsigned n, limit;
    n = nbeats * LANES;
    limit = $urandom_range(n - 1, 0);
    xs.delete();
    ks.delete();
    xr.delete();
    for (int unsigned i = 0; i < n; i++) begin
      xs.push_back(to_bf16(urand_real(centre - spread / 2.0, centre + spread / 2.0)));
      case (mask)
        0:       ks.push_back(1'b1);
        1:       ks.push_back(1'($urandom));
        default: ks.push_back(i <= limit);
      endcase
      xr.push_back(from_bf16(xs[i]));
    end
    mx = -1.0e300;
    for (int unsigned i = 0; i < n; i++) begin
      if (ks[i] && xr[i] > mx) mx = xr[i];
    end
    sum = 0.0;
    for (int unsigned i = 0; i < n; i++) begin
      if (ks[i]) sum += $exp(xr[i] - mx);
    end
    for (int unsigned b = 0; b < nbeats; b++) begin
      beat_t bt;
      for (int unsigned l = 0; l < LANES; l++) begin
        int unsigned i = b * LANES + l;
        bt.keep[l] = ks[i];
        p_q.push_back(ks[i] ? $exp(xr[i] - mx) / sum : 0.0);
      end
      bt.last = (b == nbeats - 1);
      beats_q.push_back(bt);
    end
  endtask

  //---------------------------------------------------------------------------
  // Output checker. m_ready is chosen at the falling edge and the output is
  // sampled there too: m_valid and m_data come from registers and do not
  // depend on m_ready, so what is seen here is what the next rising edge
  // transfers.
  //---------------------------------------------------------------------------
  real row_sum = 0.0;
  bit  row_kept = 1'b0;

  always @(negedge clk) begin
    bit rdy;
    rdy = ($urandom_range(9, 0) < 7);
    m_ready <= rdy;
    if (rst_n && m_valid && rdy) begin
      if (beats_q.size() == 0) begin
        error_count++;
        $error("output beat with nothing expected");
      end else begin
        beat_t bt;
        bt = beats_q.pop_front();
        check_count++;
        if (m_keep !== bt.keep || m_last !== bt.last) begin
          error_count++;
          $error("beat: keep %h last %b, expected keep %h last %b", m_keep, m_last,
                 bt.keep, bt.last);
        end
        for (int unsigned l = 0; l < LANES; l++) begin
          logic [15:0] g;
          real         got, want, err;
          g    = m_data[16*l +: 16];
          want = p_q.pop_front();
          got  = from_bf16(g);
          check_count++;
          if (!bt.keep[l]) begin
            if (g !== 16'h0000) begin
              error_count++;
              $error("masked element is %h, not +0", g);
            end
          end else begin
            row_kept = 1'b1;
            row_sum += got;
            err = (want >= 9.5367431640625e-7) ? absr(got - want) / want
                                                : absr(got - want) * 1048576.0;
            if (err > worst) worst = err;
            if (err > REL_BOUND) begin
              error_count++;
              $error("element %h = %g, softmax %g (error %g)", g, got, want, err);
            end
          end
        end
        if (bt.last) begin
          if (row_kept) begin
            check_count++;
            if (absr(row_sum - 1.0) > worst_sum) worst_sum = absr(row_sum - 1.0);
            if (absr(row_sum - 1.0) > SUM_BOUND) begin
              error_count++;
              $error("row %0d sums to %g", rows_done, row_sum);
            end
          end
          row_sum  = 0.0;
          row_kept = 1'b0;
          rows_done++;
        end
      end
    end
  end

  //---------------------------------------------------------------------------
  // Stimulus
  //---------------------------------------------------------------------------
  initial begin
    real         centre, spread;
    int unsigned nbeats;
    logic [16*LANES-1:0] d_next;
    logic [LANES-1:0]    k_next;

    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);

    for (int unsigned r = 0; r < NUM_ROWS; r++) begin
      nbeats = (r % 5 == 0) ? $urandom_range(4, 1) : $urandom_range(DEPTH, 1);
      case (r % 5)
        0: begin centre =   0.0; spread =  2.0; end
        1: begin centre =   3.0; spread = 16.0; end
        2: begin centre = -10.0; spread = 60.0; end
        3: begin centre =  70.0; spread =  8.0; end
        default: begin centre = -70.0; spread = 8.0; end
      endcase
      make_row(nbeats, centre, spread, r % 3);
      for (int unsigned b = 0; b < nbeats; b++) begin
        @(negedge clk);
        while ($urandom_range(9, 0) < 2) begin
          s_valid <= 1'b0;
          @(negedge clk);
        end
        // Inputs are driven with nonblocking assignments: with --timing, the
        // simulator (5.020) does not always re-evaluate the logic behind a
        // port written by a blocking assignment from a suspended process.
        for (int unsigned l = 0; l < LANES; l++) begin
          d_next[16*l +: 16] = xs[b * LANES + l];
          k_next[l]          = ks[b * LANES + l];
        end
        s_data  <= d_next;
        s_keep  <= k_next;
        s_last  <= (b == nbeats - 1);
        s_valid <= 1'b1;
        // s_ready comes from registers only: stable from here to the edge
        forever begin
          bit rdy;
          rdy = s_ready;
          @(posedge clk);
          if (rdy) break;
          @(negedge clk);
        end
      end
    end
    @(negedge clk);
    s_valid <= 1'b0;

    while (beats_q.size() != 0) @(posedge clk);
    repeat (5) @(posedge clk);

    if (overflow) begin
      error_count++;
      $error("overflow set by rows that fit");
    end

    $display("rows %0d, worst relative error %g, worst |sum - 1| %g", rows_done, worst,
             worst_sum);
    if (error_count == 0) begin
      $display("TEST PASSED: tb_tfa_softmax (%0d checks)", check_count);
      $finish;
    end else begin
      $display("TEST FAILED: tb_tfa_softmax, %0d error(s)", error_count);
      $fatal(1, "tb_tfa_softmax failed");
    end
  end

  initial begin
    #(CLK_PERIOD * 2000000);
    $fatal(1, "tb_tfa_softmax: timeout");
  end

endmodule

`default_nettype wire
