// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51
//
// Author: Chen Wu <chenwu@iis.ee.ethz.ch>
//
// axi_memory_island_wrap with the hardened (relaxi) AXI ports of the dora interconnect, so the
// interconnect needs no codec for the memory island.
//
// - Each port decodes the requests and encodes the responses in a rel_axi_sbr_codec.
// - An optional axi_cut after each codec registers the plain port (CutNarrow, CutWide). The codecs
//   are combinational, so the cuts break the paths that leave the block and return in one cycle.
// - Faults are not reported yet: simulation prints them as errors.

`include "rel_axi/typedef.svh"

module rel_axi_memory_island_wrap #(
  /// Address Width
  parameter int unsigned AddrWidth       = 0,
  /// Data Width for the Narrow Ports
  parameter int unsigned NarrowDataWidth = 0,
  /// Data Width for the Wide Ports
  parameter int unsigned WideDataWidth   = 0,
  /// AXI User Width of all ports
  parameter int unsigned UserWidth       = 0,

  parameter int unsigned AxiNarrowIdWidth = 0,
  parameter int unsigned AxiWideIdWidth   = 0,

  /// Plain channels of the narrow ports (AxiNarrowIdWidth, NarrowDataWidth)
  parameter type axi_narrow_aw_chan_t = logic,
  parameter type axi_narrow_w_chan_t  = logic,
  parameter type axi_narrow_b_chan_t  = logic,
  parameter type axi_narrow_ar_chan_t = logic,
  parameter type axi_narrow_r_chan_t  = logic,
  parameter type axi_narrow_req_t     = logic,
  parameter type axi_narrow_rsp_t     = logic,

  /// Plain channels of the wide ports (AxiWideIdWidth, WideDataWidth)
  parameter type axi_wide_aw_chan_t = logic,
  parameter type axi_wide_w_chan_t  = logic,
  parameter type axi_wide_b_chan_t  = logic,
  parameter type axi_wide_ar_chan_t = logic,
  parameter type axi_wide_r_chan_t  = logic,
  parameter type axi_wide_req_t     = logic,
  parameter type axi_wide_rsp_t     = logic,

  /// Number of Narrow Ports
  parameter int unsigned NumNarrowReq = 0,
  /// Number of Wide Ports
  parameter int unsigned NumWideReq   = 0,

  /// Register the plain narrow ports after their codecs
  parameter bit CutNarrow = 1'b0,
  /// Register the plain wide ports after their codecs
  parameter bit CutWide   = 1'b0,

  /// See axi_memory_island_wrap for the parameters below
  parameter bit [NumNarrowReq-1:0] NarrowRW = '1,
  parameter bit [  NumWideReq-1:0] WideRW   = '1,

  parameter bit          AccumEnabled  = 1'b0,
  parameter int unsigned NumRMWCuts    = 0,
  parameter bit          HwInitEnabled = 1'b0,
  parameter int unsigned ScrubInterval = 0,

  parameter int unsigned SpillNarrowReqEntry  = 0,
  parameter int unsigned SpillNarrowRspEntry  = 0,
  parameter int unsigned SpillNarrowReqRouted = 0,
  parameter int unsigned SpillNarrowRspRouted = 0,
  parameter int unsigned SpillWideReqEntry    = 0,
  parameter int unsigned SpillWideRspEntry    = 0,
  parameter int unsigned SpillWideReqRouted   = 0,
  parameter int unsigned SpillWideRspRouted   = 0,
  parameter int unsigned SpillWideReqSplit    = 0,
  parameter int unsigned SpillWideRspSplit    = 0,
  parameter int unsigned SpillReqBank         = 0,
  parameter int unsigned SpillRspBank         = 0,

  parameter int unsigned WidePriorityWait = 1,

  parameter int unsigned NumWideBanks      = (1 << $clog2(NumWideReq)) * 2 * 2,
  parameter int unsigned NarrowExtraBF     = 1,
  parameter int unsigned WordsPerBank      = 1024,
  // verilog_lint: waive explicit-parameter-storage-type
  parameter              MemorySimInit     = "none",
  parameter int unsigned BankAccessLatency = 1,

  /// Derived, do not override: codeword layouts and protected types of the ports
  parameter rel_pkg::axi_layout_t NarrowLayout = rel_pkg::axi_layout(
      AddrWidth, AxiNarrowIdWidth, NarrowDataWidth, UserWidth
  ),
  parameter rel_pkg::axi_layout_t WideLayout = rel_pkg::axi_layout(
      AddrWidth, AxiWideIdWidth, WideDataWidth, UserWidth
  ),
  parameter type rel_narrow_req_t = `REL_AXI_REQ_T(NarrowLayout),
  parameter type rel_narrow_rsp_t = `REL_AXI_RESP_T(NarrowLayout),
  parameter type rel_wide_req_t = `REL_AXI_REQ_T(WideLayout),
  parameter type rel_wide_rsp_t = `REL_AXI_RESP_T(WideLayout)
) (
  input logic clk_i,
  input logic rst_ni,

  // Synchronous active-high init of the banks (HwInitEnabled): they are zeroed after it falls.
  input logic bank_init_i,

  // Per bank: high while it is zeroed after bank_init_i and grants nothing. 0 if HwInitEnabled is 0.
  output logic [NumWideBanks-1:0][WideDataWidth/NarrowDataWidth-1:0] bank_init_busy_o,

  input  rel_narrow_req_t [NumNarrowReq-1:0] rel_narrow_req_i,
  output rel_narrow_rsp_t [NumNarrowReq-1:0] rel_narrow_rsp_o,

  input  rel_wide_req_t [NumWideReq-1:0] rel_wide_req_i,
  output rel_wide_rsp_t [NumWideReq-1:0] rel_wide_rsp_o
);

  //////////////////
  // Narrow ports //
  //////////////////

  axi_narrow_req_t [NumNarrowReq-1:0] narrow_req, narrow_req_cut;
  axi_narrow_rsp_t [NumNarrowReq-1:0] narrow_rsp, narrow_rsp_cut;
  logic [NumNarrowReq-1:0] narrow_ce, narrow_ue;

  for (genvar i = 0; i < NumNarrowReq; i++) begin : gen_narrow
    rel_axi_sbr_codec #(
      .aw_chan_t(axi_narrow_aw_chan_t),
      .w_chan_t (axi_narrow_w_chan_t),
      .b_chan_t (axi_narrow_b_chan_t),
      .ar_chan_t(axi_narrow_ar_chan_t),
      .r_chan_t (axi_narrow_r_chan_t),
      .req_t    (axi_narrow_req_t),
      .rsp_t    (axi_narrow_rsp_t),
      .rel_req_t(rel_narrow_req_t),
      .rel_rsp_t(rel_narrow_rsp_t),
      .Layout   (NarrowLayout)
    ) i_codec (
      .rel_req_i(rel_narrow_req_i[i]),
      .rel_rsp_o(rel_narrow_rsp_o[i]),
      .req_o    (narrow_req[i]),
      .rsp_i    (narrow_rsp[i]),
      .ce_o     (narrow_ce[i]),
      .ue_o     (narrow_ue[i])
    );

    axi_cut #(
      .Bypass    (!CutNarrow),
      .aw_chan_t (axi_narrow_aw_chan_t),
      .w_chan_t  (axi_narrow_w_chan_t),
      .b_chan_t  (axi_narrow_b_chan_t),
      .ar_chan_t (axi_narrow_ar_chan_t),
      .r_chan_t  (axi_narrow_r_chan_t),
      .axi_req_t (axi_narrow_req_t),
      .axi_resp_t(axi_narrow_rsp_t)
    ) i_cut (
      .clk_i,
      .rst_ni,
      .slv_req_i (narrow_req[i]),
      .slv_resp_o(narrow_rsp[i]),
      .mst_req_o (narrow_req_cut[i]),
      .mst_resp_i(narrow_rsp_cut[i])
    );
  end

  ////////////////
  // Wide ports //
  ////////////////

  axi_wide_req_t [NumWideReq-1:0] wide_req, wide_req_cut;
  axi_wide_rsp_t [NumWideReq-1:0] wide_rsp, wide_rsp_cut;
  logic [NumWideReq-1:0] wide_ce, wide_ue;

  for (genvar i = 0; i < NumWideReq; i++) begin : gen_wide
    rel_axi_sbr_codec #(
      .aw_chan_t(axi_wide_aw_chan_t),
      .w_chan_t (axi_wide_w_chan_t),
      .b_chan_t (axi_wide_b_chan_t),
      .ar_chan_t(axi_wide_ar_chan_t),
      .r_chan_t (axi_wide_r_chan_t),
      .req_t    (axi_wide_req_t),
      .rsp_t    (axi_wide_rsp_t),
      .rel_req_t(rel_wide_req_t),
      .rel_rsp_t(rel_wide_rsp_t),
      .Layout   (WideLayout)
    ) i_codec (
      .rel_req_i(rel_wide_req_i[i]),
      .rel_rsp_o(rel_wide_rsp_o[i]),
      .req_o    (wide_req[i]),
      .rsp_i    (wide_rsp[i]),
      .ce_o     (wide_ce[i]),
      .ue_o     (wide_ue[i])
    );

    axi_cut #(
      .Bypass    (!CutWide),
      .aw_chan_t (axi_wide_aw_chan_t),
      .w_chan_t  (axi_wide_w_chan_t),
      .b_chan_t  (axi_wide_b_chan_t),
      .ar_chan_t (axi_wide_ar_chan_t),
      .r_chan_t  (axi_wide_r_chan_t),
      .axi_req_t (axi_wide_req_t),
      .axi_resp_t(axi_wide_rsp_t)
    ) i_cut (
      .clk_i,
      .rst_ni,
      .slv_req_i (wide_req[i]),
      .slv_resp_o(wide_rsp[i]),
      .mst_req_o (wide_req_cut[i]),
      .mst_resp_i(wide_rsp_cut[i])
    );
  end

  ///////////////////
  // Memory island //
  ///////////////////

  axi_memory_island_wrap #(
    .AddrWidth           (AddrWidth),
    .NarrowDataWidth     (NarrowDataWidth),
    .WideDataWidth       (WideDataWidth),
    .AxiNarrowIdWidth    (AxiNarrowIdWidth),
    .AxiWideIdWidth      (AxiWideIdWidth),
    .axi_narrow_req_t    (axi_narrow_req_t),
    .axi_narrow_rsp_t    (axi_narrow_rsp_t),
    .axi_wide_req_t      (axi_wide_req_t),
    .axi_wide_rsp_t      (axi_wide_rsp_t),
    .NumNarrowReq        (NumNarrowReq),
    .NumWideReq          (NumWideReq),
    .NarrowRW            (NarrowRW),
    .WideRW              (WideRW),
    .AccumEnabled        (AccumEnabled),
    .NumRMWCuts          (NumRMWCuts),
    .HwInitEnabled       (HwInitEnabled),
    .ScrubInterval       (ScrubInterval),
    .SpillNarrowReqEntry (SpillNarrowReqEntry),
    .SpillNarrowRspEntry (SpillNarrowRspEntry),
    .SpillNarrowReqRouted(SpillNarrowReqRouted),
    .SpillNarrowRspRouted(SpillNarrowRspRouted),
    .SpillWideReqEntry   (SpillWideReqEntry),
    .SpillWideRspEntry   (SpillWideRspEntry),
    .SpillWideReqRouted  (SpillWideReqRouted),
    .SpillWideRspRouted  (SpillWideRspRouted),
    .SpillWideReqSplit   (SpillWideReqSplit),
    .SpillWideRspSplit   (SpillWideRspSplit),
    .SpillReqBank        (SpillReqBank),
    .SpillRspBank        (SpillRspBank),
    .WidePriorityWait    (WidePriorityWait),
    .NumWideBanks        (NumWideBanks),
    .NarrowExtraBF       (NarrowExtraBF),
    .WordsPerBank        (WordsPerBank),
    .MemorySimInit       (MemorySimInit),
    .BankAccessLatency   (BankAccessLatency)
  ) i_axi_memory_island (
    .clk_i,
    .rst_ni,
    .bank_init_i,
    .bank_init_busy_o,
    .axi_narrow_req_i(narrow_req_cut),
    .axi_narrow_rsp_o(narrow_rsp_cut),
    .axi_wide_req_i  (wide_req_cut),
    .axi_wide_rsp_o  (wide_rsp_cut)
  );

  ////////////
  // Faults //
  ////////////

  // Not reported yet. Without injected faults none may rise.
  // TODO: later into RERI in memory island
`ifndef SYNTHESIS
  logic codec_ce, codec_ue, codec_ce_q, codec_ue_q;
  assign codec_ce = |{narrow_ce, wide_ce};
  assign codec_ue = |{narrow_ue, wide_ue};
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      codec_ce_q <= 1'b0;
      codec_ue_q <= 1'b0;
    end else begin
      codec_ce_q <= codec_ce;
      codec_ue_q <= codec_ue;
      if (codec_ce && !codec_ce_q) $error("[rel_axi_memory_island_wrap] corrected ECC error");
      if (codec_ue && !codec_ue_q) $error("[rel_axi_memory_island_wrap] uncorrectable ECC error");
    end
  end
`endif

endmodule
