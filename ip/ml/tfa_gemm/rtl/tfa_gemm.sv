//=============================================================================
// Module      : tfa_gemm
// Category    : ml
// Description : The matrix path of tfm_accel: GEMM, DRAINQ and DRAINF of the
//               specification (sections 7.3 and 7.4), around a
//               systolic_array and ARRAY_N requant_int8 units.
//
//   GEMM    load the weight tile from WSPM rows w_row .. w_row + N - 1 (row
//           k is W[k][0..N-1]), commit it once the array is idle, stream
//           `count` activation vectors from ASPM, and write each result
//           res = W^T a to ACC - or add it to the ACC row, wrapping, when
//           `accumulate` is set
//   DRAINQ  read N parameter rows from PARAM, then requantise `count` ACC
//           rows to int8, one row per cycle, through N requant_int8 units;
//           with `transpose`, every N x N block is collected and written out
//           transposed; with `relu`, out_min is raised to the zero point
//   DRAINF  convert each ACC element to fp32, multiply by bf16(scale) and
//           narrow to bf16 - eight elements per cycle, so an ACC row becomes
//           N/8 VSPM rows in N/8 cycles
//
// Commands arrive decoded and already range-checked by the sequencer and run
// one at a time. All memories belong to the top level; every read port has a
// one-cycle latency.
//
// requant_int8 requires shift < 58 (its product width); the specification
// allows up to 63. For a shift of 58 or more the rounded quotient is 0 for
// every input the block can see, so such a column is fed mult = 0 and
// shift = 0, which yields the same 0 + zp.
//
// Parameters
//   ARRAY_N   8 or 16: the array is ARRAY_N x ARRAY_N
//
// Interfaces
//   clk / rst_n          single clock, active-low asynchronous reset
//   cmd_*, done          one command, valid/ready; done pulses at completion
//   wsp_*, asp_*, par_*  reads of WSPM, ASPM and PARAM
//   acc_rd_*, acc_wr_*   the accumulator buffer
//   q_wr_*               DRAINQ output rows (the top routes them to ASPM or
//                        WSPM by the command's region)
//   v_wr_*               DRAINF output rows (VSPM)
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_gemm #(
    parameter int unsigned ARRAY_N = 16
) (
    input  wire                     clk,
    input  wire                     rst_n,

    input  wire                     cmd_valid,
    output logic                    cmd_ready,
    input  wire  [7:0]              cmd_op,        // 0x20, 0x30 or 0x31
    input  wire  [15:0]             cmd_w_row,
    input  wire  [15:0]             cmd_a_row,
    input  wire  [15:0]             cmd_acc_row,
    input  wire  [15:0]             cmd_count,
    input  wire                     cmd_accumulate,
    input  wire  [15:0]             cmd_dst_row,
    input  wire  [15:0]             cmd_p_row,
    input  wire                     cmd_transpose,
    input  wire                     cmd_relu,
    input  wire  [31:0]             cmd_scale,
    output logic                    done,

    output logic                    wsp_rd_en,
    output logic [15:0]             wsp_rd_addr,
    input  wire  [ARRAY_N*8-1:0]    wsp_rd_data,
    output logic                    asp_rd_en,
    output logic [15:0]             asp_rd_addr,
    input  wire  [ARRAY_N*8-1:0]    asp_rd_data,
    output logic                    par_rd_en,
    output logic [15:0]             par_rd_addr,
    input  wire  [127:0]            par_rd_data,

    output logic                    acc_rd_en,
    output logic [15:0]             acc_rd_addr,
    input  wire  [ARRAY_N*32-1:0]   acc_rd_data,
    output logic                    acc_wr_en,
    output logic [15:0]             acc_wr_addr,
    output logic [ARRAY_N*32-1:0]   acc_wr_data,

    output logic                    q_wr_en,
    output logic [15:0]             q_wr_addr,
    output logic [ARRAY_N*8-1:0]    q_wr_data,

    output logic                    v_wr_en,
    output logic [15:0]             v_wr_addr,
    output logic [127:0]            v_wr_data
);

  localparam int unsigned N      = ARRAY_N;
  localparam int unsigned CHUNKS = N / 8;      // VSPM rows per ACC row
  localparam int unsigned LANES  = 8;

  localparam logic [7:0] OP_GEMM = 8'h20, OP_DRAINQ = 8'h30;

  typedef enum logic [3:0] {
    S_IDLE, S_WLOAD, S_COMMIT, S_STREAM, S_PLOAD, S_QRUN, S_QOUT, S_FRUN,
    S_FINISH, S_DONE
  } state_t;
  state_t state;

  logic [7:0]  op_q;
  logic [15:0] w_row_q, a_row_q, acc_row_q, count_q, dst_row_q, p_row_q;
  logic        accum_q, transpose_q, relu_q;
  logic [15:0] scale16_q;

  logic [15:0] issued;          // reads issued in the current phase
  logic [15:0] produced;        // results written
  logic [15:0] block_base;      // DRAINQ transpose: first row of the block

  assign cmd_ready = (state == S_IDLE);

  //---------------------------------------------------------------------------
  // Systolic array
  //---------------------------------------------------------------------------
  logic                 w_valid, w_commit, a_valid, res_valid, arr_busy;
  logic [N*32-1:0]      res_vector;
  logic                 wsp_rd_d, asp_rd_d;

  systolic_array #(.ROWS(N), .COLS(N), .DATA_WIDTH(8), .ACC_WIDTH(32)) u_array (
    .clk        (clk),
    .rst_n      (rst_n),
    .w_valid    (w_valid),
    .w_row      (wsp_rd_data),
    .w_commit   (w_commit),
    .a_valid    (a_valid),
    .a_vector   (asp_rd_data),
    .res_valid  (res_valid),
    .res_vector (res_vector),
    .busy       (arr_busy)
  );

  assign w_valid  = wsp_rd_d;
  assign a_valid  = asp_rd_d;
  assign w_commit = (state == S_COMMIT) && !arr_busy;

  assign wsp_rd_en   = (state == S_WLOAD) && (issued != 16'(N));
  assign wsp_rd_addr = w_row_q + issued;
  assign asp_rd_en   = (state == S_STREAM) && (issued != count_q);
  assign asp_rd_addr = a_row_q + issued;

  // GEMM results: read the old ACC row as the result arrives, write the
  // (accumulated) row on the next cycle.
  logic [N*32-1:0] res_q;
  logic            res_v_d;
  logic [15:0]     res_row_d;

  always_ff @(posedge clk) begin
    res_q     <= res_vector;
    res_row_d <= acc_row_q + produced;
  end

  //---------------------------------------------------------------------------
  // DRAINQ: parameters and requantisers
  //---------------------------------------------------------------------------
  logic [127:0] prm [N];
  logic         par_rd_d;
  logic [$clog2(N)-1:0] par_idx_d;

  assign par_rd_en   = (state == S_PLOAD) && (issued != 16'(N));
  assign par_rd_addr = p_row_q + issued;

  logic            q_in_v;
  logic [N-1:0]    q_out_v;
  logic [N*8-1:0]  q_row;

  genvar gc;
  generate
    for (gc = 0; gc < N; gc++) begin : g_q
      logic [31:0] bias;
      logic [23:0] mult;
      logic [5:0]  shift;
      logic [7:0]  zp, lo, hi;
      logic        big_shift;
      logic        sat_unused;

      always_comb begin
        bias      = prm[gc][31:0];
        big_shift = (prm[gc][69:64] >= 6'd58);
        mult      = big_shift ? 24'd0 : prm[gc][55:32];
        shift     = big_shift ? 6'd0 : prm[gc][69:64];
        zp        = prm[gc][79:72];
        lo        = relu_q ? prm[gc][79:72] : prm[gc][87:80];
        hi        = prm[gc][95:88];
      end

      requant_int8 #(.ACC_WIDTH(32), .MULT_WIDTH(24), .SHIFT_WIDTH(6), .OUT_WIDTH(8),
                     .SPLIT_ROUND(1))
      u_rq (
        .clk            (clk),
        .rst_n          (rst_n),
        .in_valid       (q_in_v),
        .acc            (acc_rd_data[32*gc +: 32]),
        .bias           (bias),
        .mult           (mult),
        .shift          (shift),
        .out_zero_point (zp),
        .out_min        (lo),
        .out_max        (hi),
        .out_valid      (q_out_v[gc]),
        .out_data       (q_row[8*gc +: 8]),
        .saturated      (sat_unused)
      );
    end
  endgenerate

  // Transpose buffer: tbuf[i] is the i-th requantised row of the block
  logic [N*8-1:0] tbuf [N];
  logic [N*8-1:0] t_out;

  always_comb begin
    for (int i = 0; i < N; i++) begin
      t_out[8*i +: 8] = tbuf[i][8*produced[$clog2(N)-1:0] +: 8];
    end
  end

  //---------------------------------------------------------------------------
  // DRAINF: eight lanes of I2F -> x bf16(scale) -> F2BF
  //---------------------------------------------------------------------------
  logic [$clog2(CHUNKS+1)-1:0] chunk, chunk_d;
  logic                        f_rd_d;
  logic [LANES-1:0]            f_out_v;
  logic [127:0]                f_row;

  generate
    for (gc = 0; gc < LANES; gc++) begin : g_f
      logic [31:0] i2f_y, mul_y, elem;
      // bf_y[15:0] is zero by construction (F2BF)
      /* verilator lint_off UNUSEDSIGNAL */
      logic [31:0] bf_y;
      /* verilator lint_on UNUSEDSIGNAL */
      logic        i2f_v, mul_v;
      always_comb begin
        elem = acc_rd_data[32 * (8 * int'(chunk_d) + gc) +: 32];
      end
      tfa_fp_cvt u_i2f (
        .clk (clk), .rst_n (rst_n), .in_valid (f_rd_d), .op (2'd1),
        .a (elem), .b (32'd0), .out_valid (i2f_v), .y (i2f_y));
      tfa_fp_mul u_mul (
        .clk (clk), .rst_n (rst_n), .in_valid (i2f_v), .a (i2f_y), .b (scale16_q),
        .out_valid (mul_v), .y (mul_y));
      tfa_fp_cvt u_f2bf (
        .clk (clk), .rst_n (rst_n), .in_valid (mul_v), .op (2'd0),
        .a (mul_y), .b (32'd0), .out_valid (f_out_v[gc]), .y (bf_y));
      assign f_row[16*gc +: 16] = bf_y[31:16];
    end
  endgenerate

  //---------------------------------------------------------------------------
  // ACC and output ports
  //---------------------------------------------------------------------------
  always_comb begin
    acc_rd_en   = 1'b0;
    acc_rd_addr = acc_row_q + produced;
    q_in_v      = 1'b0;
    case (state)
      S_STREAM, S_FINISH: begin
        if (op_q == OP_GEMM) begin
          acc_rd_en   = res_valid && accum_q;
          acc_rd_addr = acc_row_q + produced;
        end
      end
      S_QRUN: begin
        acc_rd_en   = (issued != count_q) &&
                      (!transpose_q || (issued - block_base) != 16'(N));
        acc_rd_addr = acc_row_q + issued;
      end
      S_FRUN: begin
        acc_rd_en   = (issued != count_q);
        acc_rd_addr = acc_row_q + issued;
      end
      default: ;
    endcase
    q_in_v = (op_q == OP_DRAINQ) && f_rd_d;   // the ACC row read last cycle

    acc_wr_en   = res_v_d;
    acc_wr_addr = res_row_d;
    for (int c = 0; c < N; c++) begin
      acc_wr_data[32*c +: 32] = accum_q ? res_q[32*c +: 32] + acc_rd_data[32*c +: 32]
                                        : res_q[32*c +: 32];
    end

    q_wr_en   = 1'b0;
    q_wr_addr = dst_row_q + produced;
    q_wr_data = q_row;
    if (state == S_QOUT) begin
      q_wr_en   = 1'b1;
      q_wr_addr = dst_row_q + block_base + produced[15:0] - block_base;
      q_wr_data = t_out;
    end else if (q_out_v[0] && !transpose_q && op_q == OP_DRAINQ) begin
      q_wr_en = 1'b1;
    end

    v_wr_en   = f_out_v[0] && op_q != OP_DRAINQ;
    v_wr_addr = dst_row_q + produced;
    v_wr_data = f_row;
  end

  // Every requantiser and DRAINF lane runs in lockstep; unit 0's valid
  // stands for all of them.
  logic unused_valids;
  assign unused_valids = (|q_out_v[N-1:1]) ^ (|f_out_v[LANES-1:1]);

  // DRAINF destination row = dst_row + (the number of chunk rows written so
  // far), because the chunk rows of consecutive ACC rows are consecutive.

  //---------------------------------------------------------------------------
  // Sequencing
  //---------------------------------------------------------------------------
  logic f_issue;
  assign f_issue = (state == S_FRUN) && (issued != count_q);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state      <= S_IDLE;
      issued     <= '0;
      produced   <= '0;
      block_base <= '0;
      done       <= 1'b0;
      wsp_rd_d   <= 1'b0;
      asp_rd_d   <= 1'b0;
      par_rd_d   <= 1'b0;
      f_rd_d     <= 1'b0;
      res_v_d    <= 1'b0;
      chunk      <= '0;
    end else begin
      done     <= 1'b0;
      wsp_rd_d <= wsp_rd_en;
      asp_rd_d <= asp_rd_en;
      par_rd_d <= par_rd_en;
      f_rd_d   <= acc_rd_en && (state == S_QRUN || state == S_FRUN);
      res_v_d  <= res_valid && (op_q == OP_GEMM) && (state != S_IDLE);

      case (state)
        S_IDLE: begin
          if (cmd_valid) begin
            issued      <= '0;
            produced    <= '0;
            block_base  <= '0;
            chunk       <= '0;
            case (cmd_op)
              OP_GEMM:   state <= S_WLOAD;
              OP_DRAINQ: state <= S_PLOAD;
              default:   state <= S_FRUN;
            endcase
          end
        end

        S_WLOAD: begin
          if (wsp_rd_en) begin
            issued <= issued + 16'd1;
          end else if (!wsp_rd_d) begin
            state <= S_COMMIT;
          end
        end

        S_COMMIT: begin
          if (w_commit) begin
            issued <= '0;
            state  <= S_STREAM;
          end
        end

        S_STREAM: begin
          if (asp_rd_en) begin
            issued <= issued + 16'd1;
          end else begin
            state <= S_FINISH;
          end
          if (res_valid) begin
            produced <= produced + 16'd1;
          end
        end

        S_PLOAD: begin
          if (par_rd_en) begin
            issued <= issued + 16'd1;
          end else if (!par_rd_d) begin
            issued <= '0;
            state  <= S_QRUN;
          end
        end

        S_QRUN: begin
          if (acc_rd_en) begin
            issued <= issued + 16'd1;
          end
          if (q_out_v[0]) begin
            produced <= produced + 16'd1;
          end
          if (transpose_q) begin
            // A block is complete when its N rows are back: write it out.
            if (q_out_v[0] && (produced + 16'd1 - block_base) == 16'(N)) begin
              produced <= block_base;
              state    <= S_QOUT;
            end
          end else if (issued == count_q && produced == count_q) begin
            state <= S_DONE;
          end
        end

        S_QOUT: begin
          produced <= produced + 16'd1;
          if (produced + 16'd1 - block_base == 16'(N)) begin
            block_base <= block_base + 16'(N);
            produced   <= block_base + 16'(N);
            state      <= (block_base + 16'(N) == count_q) ? S_DONE : S_QRUN;
          end
        end

        S_FRUN: begin
          if (f_issue) begin
            if (int'(chunk) == CHUNKS - 1) begin
              chunk  <= '0;
              issued <= issued + 16'd1;
            end else begin
              chunk <= chunk + 1'b1;
            end
          end
          if (f_out_v[0]) begin
            produced <= produced + 16'd1;
          end
          if (issued == count_q && produced == 16'(count_q * CHUNKS)) begin
            state <= S_DONE;
          end
        end

        S_FINISH: begin
          if (res_valid) begin
            produced <= produced + 16'd1;
          end
          if (produced == count_q && !res_v_d) begin
            state <= S_DONE;
          end
        end

        default: begin
          done  <= 1'b1;
          state <= S_IDLE;
        end
      endcase

    end
  end

  // Data registers: no reset, written only while they are meaningful.
  always_ff @(posedge clk) begin
    par_idx_d <= issued[$clog2(N)-1:0];
    chunk_d   <= chunk;
    if (state == S_IDLE && cmd_valid) begin
      op_q        <= cmd_op;
      w_row_q     <= cmd_w_row;
      a_row_q     <= cmd_a_row;
      acc_row_q   <= cmd_acc_row;
      count_q     <= cmd_count;
      accum_q     <= cmd_accumulate && cmd_op == OP_GEMM;
      dst_row_q   <= cmd_dst_row;
      p_row_q     <= cmd_p_row;
      transpose_q <= cmd_transpose;
      relu_q      <= cmd_relu;
      scale16_q   <= tfa_bf16(cmd_scale);
    end
    if (par_rd_d) begin
      prm[par_idx_d] <= par_rd_data;
    end
    if (state == S_QRUN && q_out_v[0] && transpose_q) begin
      tbuf[produced[$clog2(N)-1:0]] <= q_row;
    end
  end

  // bf16 of the scale, round to nearest even with saturation: the same rule
  // as tfa_fp_cvt's F2BF, done once per command.
  function automatic logic [15:0] tfa_bf16(input logic [31:0] f);
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] r;   // only its upper half is the result
    /* verilator lint_on UNUSEDSIGNAL */
    if (f[30:23] == 8'd0) begin
      tfa_bf16 = {f[31], 15'd0};
    end else if (f[30:23] == 8'hFF) begin
      tfa_bf16 = {f[31], 15'h7F7F};
    end else begin
      r = f + 32'h7FFF + {31'd0, f[16]};
      tfa_bf16 = (r[30:23] == 8'hFF) ? {f[31], 15'h7F7F} : r[31:16];
    end
  endfunction

endmodule

`default_nettype wire
