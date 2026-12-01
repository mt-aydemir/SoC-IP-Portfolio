//=============================================================================
// Module      : tfm_accel
// Category    : ml
// Description : The transformer accelerator: an AXI4-Lite register block, a
//               command sequencer, an AXI4 DMA master, the int8 matrix path
//               and the bf16 vector unit around five local memories
//               (docs/source/tfm_accel_spec.md).
//
//   axi4_lite_slave + tfa_csr   the registers of specification section 5.1
//   tfa_seq                     fetch, checks, dispatch and retirement
//   tfa_dma                     LOAD, STORE and the command fetch
//   tfa_gemm                    GEMM, DRAINQ, DRAINF
//   tfa_vu                      the vector and scalar commands
//
// Commands run one at a time, so every memory port is shared by plain
// multiplexing: only the unit executing the current command drives it.
//
//   ASPM, WSPM  tfa_spm8 (two 8-byte banks): DMA rows, array rows, DRAINQ
//               rows, the vector unit's 8-byte int8 accesses
//   VSPM        two ram_sdp copies written together, for the vector unit's
//               two read ports
//   PARAM, ACC  one ram_sdp each
//
// Every memory reads in one cycle, as each unit expects.
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfm_accel #(
    parameter int unsigned ARRAY_N    = 16,
    parameter int unsigned ASPM_KB    = 64,
    parameter int unsigned WSPM_KB    = 64,
    parameter int unsigned VSPM_KB    = 64,
    parameter int unsigned ACC_ROWS   = 256,
    parameter int unsigned PARAM_ROWS = 256,
    parameter int unsigned ADDR_W     = 40
) (
    input  wire               clk,
    input  wire               rst_n,

    // AXI4-Lite subordinate: registers
    input  wire               s_axil_awvalid,
    output logic              s_axil_awready,
    input  wire  [11:0]       s_axil_awaddr,
    input  wire  [2:0]        s_axil_awprot,
    input  wire               s_axil_wvalid,
    output logic              s_axil_wready,
    input  wire  [31:0]       s_axil_wdata,
    input  wire  [3:0]        s_axil_wstrb,
    output logic              s_axil_bvalid,
    input  wire               s_axil_bready,
    output logic [1:0]        s_axil_bresp,
    input  wire               s_axil_arvalid,
    output logic              s_axil_arready,
    input  wire  [11:0]       s_axil_araddr,
    input  wire  [2:0]        s_axil_arprot,
    output logic              s_axil_rvalid,
    input  wire               s_axil_rready,
    output logic [31:0]       s_axil_rdata,
    output logic [1:0]        s_axil_rresp,

    // AXI4 manager: DRAM
    output logic              m_axi_arvalid,
    input  wire               m_axi_arready,
    output logic [ADDR_W-1:0] m_axi_araddr,
    output logic [7:0]        m_axi_arlen,
    output logic [2:0]        m_axi_arsize,
    output logic [1:0]        m_axi_arburst,
    input  wire               m_axi_rvalid,
    output logic              m_axi_rready,
    input  wire  [127:0]      m_axi_rdata,
    input  wire  [1:0]        m_axi_rresp,
    input  wire               m_axi_rlast,
    output logic              m_axi_awvalid,
    input  wire               m_axi_awready,
    output logic [ADDR_W-1:0] m_axi_awaddr,
    output logic [7:0]        m_axi_awlen,
    output logic [2:0]        m_axi_awsize,
    output logic [1:0]        m_axi_awburst,
    output logic              m_axi_wvalid,
    input  wire               m_axi_wready,
    output logic [127:0]      m_axi_wdata,
    output logic [15:0]       m_axi_wstrb,
    output logic              m_axi_wlast,
    input  wire               m_axi_bvalid,
    output logic              m_axi_bready,
    input  wire  [1:0]        m_axi_bresp,

    output logic              irq
);

  localparam int unsigned N         = ARRAY_N;
  localparam int unsigned ASPM_AW   = $clog2(ASPM_KB * 1024 / 8);
  localparam int unsigned WSPM_AW   = $clog2(WSPM_KB * 1024 / 8);
  localparam int unsigned VSPM_ROWS = VSPM_KB * 64;
  localparam int unsigned VSPM_AW   = $clog2(VSPM_ROWS);
  localparam int unsigned PARAM_AW  = $clog2(PARAM_ROWS);
  localparam int unsigned ACC_AW    = $clog2(ACC_ROWS);
  localparam int unsigned WPR       = N / 8;      // 8-byte words per int8 row

  //---------------------------------------------------------------------------
  // Registers
  //---------------------------------------------------------------------------
  logic        reg_valid, reg_ready, reg_write, reg_error;
  logic [11:0] reg_addr;
  logic [31:0] reg_wdata, reg_rdata;
  logic [3:0]  reg_strb;
  logic [2:0]  reg_prot;

  axi4_lite_slave #(.ADDR_WIDTH(12), .DATA_WIDTH(32)) u_axil (
    .clk (clk), .rst_n (rst_n),
    .s_axi_awvalid (s_axil_awvalid), .s_axi_awready (s_axil_awready),
    .s_axi_awaddr (s_axil_awaddr), .s_axi_awprot (s_axil_awprot),
    .s_axi_wvalid (s_axil_wvalid), .s_axi_wready (s_axil_wready),
    .s_axi_wdata (s_axil_wdata), .s_axi_wstrb (s_axil_wstrb),
    .s_axi_bvalid (s_axil_bvalid), .s_axi_bready (s_axil_bready),
    .s_axi_bresp (s_axil_bresp),
    .s_axi_arvalid (s_axil_arvalid), .s_axi_arready (s_axil_arready),
    .s_axi_araddr (s_axil_araddr), .s_axi_arprot (s_axil_arprot),
    .s_axi_rvalid (s_axil_rvalid), .s_axi_rready (s_axil_rready),
    .s_axi_rdata (s_axil_rdata), .s_axi_rresp (s_axil_rresp),
    .reg_valid (reg_valid), .reg_ready (reg_ready), .reg_write (reg_write),
    .reg_addr (reg_addr), .reg_wdata (reg_wdata), .reg_strb (reg_strb),
    .reg_prot (reg_prot), .reg_rdata (reg_rdata), .reg_error (reg_error)
  );

  logic              enable, soft_reset, resume, doorbell;
  logic [ADDR_W-1:0] cmdq_base;
  logic [4:0]        cmdq_size_log2;
  logic [16:0]       cmdq_tail, cmdq_head, err_info;
  logic              busy, halted, ev_cmd_irq, ev_error, domain, domain_clear;
  logic [7:0]        err_code;
  logic [7:0][31:0]  sreg;
  logic              perf_gemm, perf_vu;
  logic [4:0]        perf_rd_bytes, perf_wr_bytes;

  tfa_csr #(
    .ARRAY_N (N), .ACC_ROWS_LOG2 (ACC_AW), .ASPM_KB (ASPM_KB), .WSPM_KB (WSPM_KB),
    .VSPM_KB (VSPM_KB), .ADDR_W (ADDR_W)
  ) u_csr (
    .clk (clk), .rst_n (rst_n),
    .reg_valid (reg_valid), .reg_ready (reg_ready), .reg_write (reg_write),
    .reg_addr (reg_addr), .reg_wdata (reg_wdata), .reg_strb (reg_strb),
    .reg_rdata (reg_rdata), .reg_error (reg_error),
    .enable (enable), .soft_reset (soft_reset), .resume (resume),
    .cmdq_base (cmdq_base), .cmdq_size_log2 (cmdq_size_log2), .cmdq_tail (cmdq_tail),
    .doorbell (doorbell),
    .busy (busy), .halted (halted), .err_code (err_code), .err_info (err_info),
    .cmdq_head (cmdq_head), .ev_cmd_irq (ev_cmd_irq), .ev_error (ev_error),
    .domain (domain), .sreg (sreg), .perf_gemm (perf_gemm), .perf_vu (perf_vu),
    .perf_rd_bytes (perf_rd_bytes), .perf_wr_bytes (perf_wr_bytes), .irq (irq)
  );

  //---------------------------------------------------------------------------
  // Sequencer and DMA
  //---------------------------------------------------------------------------
  logic [127:0]      cmd;
  logic              fetching;
  logic              job_valid, job_ready, job_write, job_done, job_err;
  logic [ADDR_W-1:0] job_addr;
  logic [15:0]       job_rows, job_stride;
  logic              rd_valid, wr_req;
  logic [15:0]       rd_index, wr_index;
  logic [127:0]      rd_data, wr_data;
  logic              gemm_valid, gemm_ready, gemm_done, vu_valid, vu_ready, vu_done;

  tfa_seq #(
    .ARRAY_N (N), .ASPM_KB (ASPM_KB), .WSPM_KB (WSPM_KB), .VSPM_KB (VSPM_KB),
    .ACC_ROWS (ACC_ROWS), .PARAM_ROWS (PARAM_ROWS), .ADDR_W (ADDR_W)
  ) u_seq (
    .clk (clk), .rst_n (rst_n),
    .enable (enable), .soft_reset (soft_reset), .resume (resume),
    .cmdq_base (cmdq_base), .cmdq_size_log2 (cmdq_size_log2), .cmdq_tail (cmdq_tail),
    .busy (busy), .halted (halted), .err_code (err_code), .err_info (err_info),
    .cmdq_head (cmdq_head), .ev_cmd_irq (ev_cmd_irq), .ev_error (ev_error),
    .domain_clear (domain_clear),
    .cmd_q (cmd), .fetching (fetching),
    .job_valid (job_valid), .job_ready (job_ready), .job_write (job_write),
    .job_addr (job_addr), .job_rows (job_rows), .job_stride (job_stride),
    .job_done (job_done), .job_err (job_err), .rd_valid (rd_valid), .rd_data (rd_data),
    .gemm_valid (gemm_valid), .gemm_ready (gemm_ready), .gemm_done (gemm_done),
    .vu_valid (vu_valid), .vu_ready (vu_ready), .vu_done (vu_done),
    .perf_gemm (perf_gemm), .perf_vu (perf_vu)
  );

  tfa_dma #(.ADDR_W (ADDR_W)) u_dma (
    .clk (clk), .rst_n (rst_n),
    .job_valid (job_valid), .job_ready (job_ready), .job_write (job_write),
    .job_addr (job_addr), .job_rows (job_rows), .job_stride (job_stride),
    .job_done (job_done), .job_err (job_err),
    .rd_valid (rd_valid), .rd_index (rd_index), .rd_data (rd_data),
    .wr_req (wr_req), .wr_index (wr_index), .wr_data (wr_data),
    .m_axi_arvalid (m_axi_arvalid), .m_axi_arready (m_axi_arready),
    .m_axi_araddr (m_axi_araddr), .m_axi_arlen (m_axi_arlen),
    .m_axi_arsize (m_axi_arsize), .m_axi_arburst (m_axi_arburst),
    .m_axi_rvalid (m_axi_rvalid), .m_axi_rready (m_axi_rready),
    .m_axi_rdata (m_axi_rdata), .m_axi_rresp (m_axi_rresp), .m_axi_rlast (m_axi_rlast),
    .m_axi_awvalid (m_axi_awvalid), .m_axi_awready (m_axi_awready),
    .m_axi_awaddr (m_axi_awaddr), .m_axi_awlen (m_axi_awlen),
    .m_axi_awsize (m_axi_awsize), .m_axi_awburst (m_axi_awburst),
    .m_axi_wvalid (m_axi_wvalid), .m_axi_wready (m_axi_wready),
    .m_axi_wdata (m_axi_wdata), .m_axi_wstrb (m_axi_wstrb), .m_axi_wlast (m_axi_wlast),
    .m_axi_bvalid (m_axi_bvalid), .m_axi_bready (m_axi_bready), .m_axi_bresp (m_axi_bresp)
  );

  assign perf_rd_bytes = (m_axi_rvalid && m_axi_rready) ? 5'd16 : 5'd0;
  assign perf_wr_bytes = (m_axi_wvalid && m_axi_wready) ? 5'd16 : 5'd0;

  //---------------------------------------------------------------------------
  // Command fields (the command register is stable while a command runs)
  //---------------------------------------------------------------------------
  logic [7:0]  op;
  logic        is_scalar;
  logic [2:0]  dma_region, q_region, v_region;
  logic [15:0] dma_row;
  assign op         = cmd[7:0];
  assign is_scalar  = (op >= 8'h50);
  assign dma_region = cmd[66:64];
  assign dma_row    = cmd[95:80];
  assign q_region   = cmd[34:32];
  assign v_region   = cmd[98:96];

  logic dma_load, dma_store;     // DMA rows of a LOAD / STORE (not the fetch)
  assign dma_load  = rd_valid && !fetching && (op == 8'h10);
  assign dma_store = wr_req && (op == 8'h11);

  // DMA row r of the command: 8-byte word of an int8 region, or a 16-byte row
  logic [19:0] dma_w8_rd, dma_w8_wr;
  logic [16:0] dma_r16_rd, dma_r16_wr;
  assign dma_w8_rd  = 20'(dma_row) * 20'(WPR) + {3'd0, rd_index, 1'b0};
  assign dma_w8_wr  = 20'(dma_row) * 20'(WPR) + {3'd0, wr_index, 1'b0};
  assign dma_r16_rd = 17'(dma_row) + 17'(rd_index);
  assign dma_r16_wr = 17'(dma_row) + 17'(wr_index);

  //---------------------------------------------------------------------------
  // Matrix path
  //---------------------------------------------------------------------------
  logic                 wsp_rd_en, asp_rd_en, par_rd_en, acc_rd_en, acc_wr_en;
  logic                 q_wr_en, v_wr_en;
  logic [15:0]          wsp_rd_addr, asp_rd_addr, par_rd_addr, acc_rd_addr, acc_wr_addr;
  logic [15:0]          q_wr_addr, v_wr_addr;
  logic [N*8-1:0]       q_wr_data;
  logic [127:0]         v_wr_data, par_rd_data;
  logic [N*32-1:0]      acc_rd_data, acc_wr_data;
  logic [127:0]         aspm_rd, wspm_rd;

  logic        g_gemm, g_drainq;
  assign g_gemm   = (op == 8'h20);
  assign g_drainq = (op == 8'h30);

  tfa_gemm #(.ARRAY_N (N)) u_gemm (
    .clk (clk), .rst_n (rst_n),
    .cmd_valid (gemm_valid), .cmd_ready (gemm_ready), .cmd_op (op),
    .cmd_w_row (g_gemm ? cmd[31:16] : 16'd0),
    .cmd_a_row (g_gemm ? cmd[47:32] : 16'd0),
    .cmd_acc_row (g_gemm ? cmd[63:48] : cmd[31:16]),
    .cmd_count (cmd[79:64]),
    .cmd_accumulate (g_gemm && cmd[80]),
    .cmd_dst_row (g_gemm ? 16'd0 : cmd[63:48]),
    .cmd_p_row (g_drainq ? cmd[95:80] : 16'd0),
    .cmd_transpose (g_drainq && cmd[96]),
    .cmd_relu (g_drainq && cmd[97]),
    .cmd_scale ((op == 8'h31) ? cmd[127:96] : 32'd0),
    .done (gemm_done),
    .wsp_rd_en (wsp_rd_en), .wsp_rd_addr (wsp_rd_addr), .wsp_rd_data (wspm_rd[N*8-1:0]),
    .asp_rd_en (asp_rd_en), .asp_rd_addr (asp_rd_addr), .asp_rd_data (aspm_rd[N*8-1:0]),
    .par_rd_en (par_rd_en), .par_rd_addr (par_rd_addr), .par_rd_data (par_rd_data),
    .acc_rd_en (acc_rd_en), .acc_rd_addr (acc_rd_addr), .acc_rd_data (acc_rd_data),
    .acc_wr_en (acc_wr_en), .acc_wr_addr (acc_wr_addr), .acc_wr_data (acc_wr_data),
    .q_wr_en (q_wr_en), .q_wr_addr (q_wr_addr), .q_wr_data (q_wr_data),
    .v_wr_en (v_wr_en), .v_wr_addr (v_wr_addr), .v_wr_data (v_wr_data)
  );

  //---------------------------------------------------------------------------
  // Vector unit
  //---------------------------------------------------------------------------
  logic         ra_en, rb_en, w_en, i8r_en, i8w_en;
  logic [15:0]  ra_addr, rb_addr, w_addr;
  logic [127:0] ra_data, rb_data, w_data;
  logic [19:0]  i8r_addr, i8w_addr;
  logic [63:0]  i8w_data;

  tfa_vu #(.ARRAY_N (N)) u_vu (
    .clk (clk), .rst_n (rst_n),
    .cmd_valid (vu_valid), .cmd_ready (vu_ready), .cmd_op (op),
    .cmd_d (is_scalar ? 16'd0 : cmd[31:16]),
    .cmd_a (is_scalar ? 16'd0 : cmd[47:32]),
    .cmd_b (is_scalar ? 16'd0 : cmd[63:48]),
    .cmd_len (is_scalar ? 16'd8 : cmd[79:64]),
    .cmd_sk (is_scalar ? cmd[18:16] : cmd[82:80]),
    .cmd_sj (is_scalar ? cmd[22:20] : cmd[86:84]),
    .cmd_sm (is_scalar ? cmd[26:24] : 3'd0),
    .cmd_zp (is_scalar ? 8'd0 : cmd[95:88]),
    .cmd_imm (is_scalar ? cmd[63:32] : 32'd0),
    .done (vu_done),
    .ra_en (ra_en), .ra_addr (ra_addr), .ra_data (ra_data),
    .rb_en (rb_en), .rb_addr (rb_addr), .rb_data (rb_data),
    .w_en (w_en), .w_addr (w_addr), .w_data (w_data),
    .i8r_en (i8r_en), .i8r_addr (i8r_addr), .i8r_data (v_region[0] ? wspm_rd[63:0]
                                                                     : aspm_rd[63:0]),
    .i8w_en (i8w_en), .i8w_addr (i8w_addr), .i8w_data (i8w_data),
    .sreg (sreg), .domain (domain), .domain_clear (domain_clear)
  );

  //---------------------------------------------------------------------------
  // ASPM and WSPM
  //---------------------------------------------------------------------------
  logic [1:0]        s8_we, s8_two, s8_re;
  logic [1:0][19:0]  s8_wa, s8_ra;
  logic [1:0][127:0] s8_wd;

  always_comb begin
    for (int r = 0; r < 2; r++) begin
      s8_we[r]  = 1'b0;
      s8_two[r] = 1'b0;
      s8_wa[r]  = '0;
      s8_wd[r]  = '0;
      s8_re[r]  = 1'b0;
      s8_ra[r]  = '0;
      if (dma_load && dma_region == 3'(r)) begin
        s8_we[r]  = 1'b1;
        s8_two[r] = 1'b1;
        s8_wa[r]  = dma_w8_rd;
        s8_wd[r]  = rd_data;
      end else if (q_wr_en && q_region == 3'(r)) begin
        s8_we[r]  = 1'b1;
        s8_two[r] = (N == 16);
        s8_wa[r]  = 20'(q_wr_addr) * 20'(WPR);
        s8_wd[r]  = 128'(q_wr_data);
      end else if (i8w_en && v_region == 3'(r)) begin
        s8_we[r]  = 1'b1;
        s8_wa[r]  = {3'd0, i8w_addr[19:3]};
        s8_wd[r]  = {64'd0, i8w_data};
      end
      if (dma_store && dma_region == 3'(r)) begin
        s8_re[r] = 1'b1;
        s8_ra[r] = dma_w8_wr;
      end else if (i8r_en && v_region == 3'(r)) begin
        s8_re[r] = 1'b1;
        s8_ra[r] = {3'd0, i8r_addr[19:3]};
      end
    end
    if (asp_rd_en) begin
      s8_re[0] = 1'b1;
      s8_ra[0] = 20'(asp_rd_addr) * 20'(WPR);
    end
    if (wsp_rd_en) begin
      s8_re[1] = 1'b1;
      s8_ra[1] = 20'(wsp_rd_addr) * 20'(WPR);
    end
  end

  tfa_spm8 #(.BYTES (ASPM_KB * 1024)) u_aspm (
    .clk (clk),
    .wr_en (s8_we[0]), .wr_two (s8_two[0]), .wr_addr (s8_wa[0][ASPM_AW-1:0]),
    .wr_data (s8_wd[0]),
    .rd_en (s8_re[0]), .rd_addr (s8_ra[0][ASPM_AW-1:0]), .rd_data (aspm_rd)
  );

  tfa_spm8 #(.BYTES (WSPM_KB * 1024)) u_wspm (
    .clk (clk),
    .wr_en (s8_we[1]), .wr_two (s8_two[1]), .wr_addr (s8_wa[1][WSPM_AW-1:0]),
    .wr_data (s8_wd[1]),
    .rd_en (s8_re[1]), .rd_addr (s8_ra[1][WSPM_AW-1:0]), .rd_data (wspm_rd)
  );

  //---------------------------------------------------------------------------
  // VSPM: two copies, one per read port
  //---------------------------------------------------------------------------
  logic         vs_we, vs_rea;
  logic [16:0]  vs_wa, vs_raa;
  logic [127:0] vs_wd;

  always_comb begin
    vs_we = 1'b1;
    vs_wa = '0;
    vs_wd = '0;
    if (dma_load && dma_region == 3'd2) begin
      vs_wa = dma_r16_rd;
      vs_wd = rd_data;
    end else if (v_wr_en) begin
      vs_wa = {1'b0, v_wr_addr};
      vs_wd = v_wr_data;
    end else if (w_en) begin
      vs_wa = {1'b0, w_addr};
      vs_wd = w_data;
    end else begin
      vs_we = 1'b0;
    end
    vs_rea = 1'b1;
    if (dma_store && dma_region == 3'd2) vs_raa = dma_r16_wr;
    else if (ra_en)                      vs_raa = {1'b0, ra_addr};
    else begin
      vs_rea = 1'b0;
      vs_raa = '0;
    end
  end

  ram_sdp #(.DATA_WIDTH (128), .DEPTH (VSPM_ROWS)) u_vspm_a (
    .wr_clk (clk), .wr_en (vs_we), .wr_be ('1), .wr_addr (vs_wa[VSPM_AW-1:0]),
    .wr_data (vs_wd),
    .rd_clk (clk), .rd_en (vs_rea), .rd_addr (vs_raa[VSPM_AW-1:0]), .rd_data (ra_data)
  );

  ram_sdp #(.DATA_WIDTH (128), .DEPTH (VSPM_ROWS)) u_vspm_b (
    .wr_clk (clk), .wr_en (vs_we), .wr_be ('1), .wr_addr (vs_wa[VSPM_AW-1:0]),
    .wr_data (vs_wd),
    .rd_clk (clk), .rd_en (rb_en), .rd_addr (rb_addr[VSPM_AW-1:0]), .rd_data (rb_data)
  );

  //---------------------------------------------------------------------------
  // PARAM and ACC
  //---------------------------------------------------------------------------
  logic        pa_we, pa_re;
  logic [16:0] pa_ra;
  assign pa_we = dma_load && dma_region == 3'd3;
  assign pa_re = par_rd_en || (dma_store && dma_region == 3'd3);
  assign pa_ra = par_rd_en ? {1'b0, par_rd_addr} : dma_r16_wr;

  ram_sdp #(.DATA_WIDTH (128), .DEPTH (PARAM_ROWS)) u_param (
    .wr_clk (clk), .wr_en (pa_we), .wr_be ('1), .wr_addr (dma_r16_rd[PARAM_AW-1:0]),
    .wr_data (rd_data),
    .rd_clk (clk), .rd_en (pa_re), .rd_addr (pa_ra[PARAM_AW-1:0]), .rd_data (par_rd_data)
  );

  ram_sdp #(.DATA_WIDTH (N * 32), .DEPTH (ACC_ROWS)) u_acc (
    .wr_clk (clk), .wr_en (acc_wr_en), .wr_be ('1), .wr_addr (acc_wr_addr[ACC_AW-1:0]),
    .wr_data (acc_wr_data),
    .rd_clk (clk), .rd_en (acc_rd_en), .rd_addr (acc_rd_addr[ACC_AW-1:0]),
    .rd_data (acc_rd_data)
  );

  //---------------------------------------------------------------------------
  // STORE data: the region's read port, one cycle after wr_req
  //---------------------------------------------------------------------------
  always_comb begin
    case (dma_region)
      3'd0:    wr_data = aspm_rd;
      3'd1:    wr_data = wspm_rd;
      3'd2:    wr_data = ra_data;
      default: wr_data = par_rd_data;
    endcase
  end

  // Unused: the register port's protection bits, the doorbell (the
  // sequencer compares HEAD with TAIL), the IRQ and reserved command bits
  // (tfa_seq's), address bits above each memory's depth, and the byte
  // offset within a vector-unit int8 word
  logic unused;
  assign unused = ^{reg_prot, doorbell, cmd[15:8], acc_rd_addr, acc_wr_addr, rb_addr,
                    i8r_addr[2:0], i8w_addr[2:0], vs_wa, vs_raa, pa_ra};

endmodule

`default_nettype wire
