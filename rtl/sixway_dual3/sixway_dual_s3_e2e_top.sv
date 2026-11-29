// Matched FP16/E2M1 end-to-end wrapper for DUAL-S3.
// 1x narrow GAcc with 28-bit CAcc and a 2**-12 accumulator quantum.
//
// Input per accepted beat:
//   - 16 FP16 activations (one per row)
//   - 16 pre-quantized E2M1 weights (one per column)
//   - one signed power-of-two weight scale exponent per column
//
// A 32-beat K-group is buffered in two 320-bit-wide replay banks.  Each bank
// maps to five 64x64 SRAM macros, for ten SRAM macros total.  The final group
// drains eight row-major FP16 results per cycle after one registered CAcc-to-
// FP16 pipeline cut; terminal overlap sustains one completed 256-result group
// every 32 cycles.
module sixway_dual_s3_e2e_top #(
  parameter int GROUP_SIZE = 32,
  parameter int GACC_W = 16,
  parameter int CACC_W = 28,
  parameter int CACC_LSB_EXP = -12,
  parameter int SCALE_W = 8,
  parameter int DEQUANT_LANES = 8,
  parameter int RATIO_NUM = 2,
  parameter int RATIO_DEN = 1,
  parameter bit S3_GACC_SPLIT = 1'b0,
  parameter bit S3_GACC_NARROW = 1'b1
) (
  input  logic                             clk,
  input  logic                             rst_n,
  input  logic                             clear_i,

  input  logic                             in_valid_i,
  output logic                             in_ready_o,
  input  logic [16*16-1:0]                 act_fp16_i,
  input  logic [16*4-1:0]                  weight_code_i,
  input  logic [16*SCALE_W-1:0]            weight_scale_exp_i,
  input  logic                             final_kgroup_i,

  output logic                             result_valid_o,
  output logic [DEQUANT_LANES*16-1:0]      result_fp16_o,
  output logic [7:0]                       result_base_index_o,
  output logic                             result_last_o,
  output logic                             result_final_kgroup_o,
  output logic                             dequant_busy_o,
  output logic                             special_input_seen_o,
  output logic                             metadata_error_o,
  output logic                             dequant_overflow_o,
  output logic                             cacc_precision_lost_o,
  output logic                             cacc_saturated_o
);
  localparam int ROWS = 16;
  localparam int COLS = 16;
  localparam int PES = ROWS * COLS;

  logic                         quant_valid;
  logic [ROWS*4-1:0]            quant_act_code;
  logic [ROWS-1:0]              quant_act_mode;
  logic [COLS*4-1:0]            quant_weight_code;
  logic [ROWS*SCALE_W-1:0]      quant_act_scale_exp;
  logic [COLS*SCALE_W-1:0]      quant_weight_scale_exp;
  logic                         quant_group_first;
  logic                         quant_group_last;
  logic                         quant_final_kgroup;

  logic                         quant_valid_q;
  logic [ROWS*4-1:0]            quant_act_code_q;
  logic [ROWS-1:0]              quant_act_mode_q;
  logic [COLS*4-1:0]            quant_weight_code_q;
  logic [ROWS*SCALE_W-1:0]      quant_act_scale_exp_q;
  logic [COLS*SCALE_W-1:0]      quant_weight_scale_exp_q;
  logic                         quant_group_last_q;
  logic                         quant_final_kgroup_q;

  logic                         array_group_valid;
  logic [PES*GACC_W-1:0]        array_group_data;

  logic [ROWS*SCALE_W-1:0]      pending_act_scale_exp;
  logic [COLS*SCALE_W-1:0]      pending_weight_scale_exp;
  logic                         pending_final_kgroup;
  logic                         metadata_pending;

  initial begin
    if ((GROUP_SIZE != 32) || (DEQUANT_LANES != 8))
      $error("16x16 SRAM E2E paper configuration requires GROUP_SIZE=32 and DEQUANT_LANES=8");
  end

  fp16_dual_codebook_frontend_sram #(
    .ROWS       (ROWS),
    .COLS       (COLS),
    .GROUP_SIZE (GROUP_SIZE),
    .SCALE_W    (SCALE_W),
    .BANKS      (2),
    .RATIO_NUM  (RATIO_NUM),
    .RATIO_DEN  (RATIO_DEN)
  ) u_frontend (
    .clk                    (clk),
    .rst_n                  (rst_n),
    .clear_i                (clear_i),
    .in_valid_i             (in_valid_i),
    .in_ready_o             (in_ready_o),
    .act_fp16_i             (act_fp16_i),
    .weight_code_i          (weight_code_i),
    .weight_scale_exp_i     (weight_scale_exp_i),
    .final_kgroup_i         (final_kgroup_i),
    .out_valid_o            (quant_valid),
    .out_ready_i            (1'b1),
    .act_code_o             (quant_act_code),
    .act_mode_o             (quant_act_mode),
    .weight_code_o          (quant_weight_code),
    .act_scale_exp_o        (quant_act_scale_exp),
    .weight_scale_exp_o     (quant_weight_scale_exp),
    .out_group_first_o      (quant_group_first),
    .out_group_last_o       (quant_group_last),
    .out_final_kgroup_o     (quant_final_kgroup),
    .special_input_seen_o   (special_input_seen_o)
  );

  // Isolate FP16 quantization and selection from the DUAL-S3 array path.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      quant_valid_q            <= 1'b0;
      quant_act_code_q         <= '0;
      quant_act_mode_q         <= '0;
      quant_weight_code_q      <= '0;
      quant_act_scale_exp_q    <= '0;
      quant_weight_scale_exp_q <= '0;
      quant_group_last_q       <= 1'b0;
      quant_final_kgroup_q     <= 1'b0;
    end else if (clear_i) begin
      quant_valid_q            <= 1'b0;
      quant_act_code_q         <= '0;
      quant_act_mode_q         <= '0;
      quant_weight_code_q      <= '0;
      quant_act_scale_exp_q    <= '0;
      quant_weight_scale_exp_q <= '0;
      quant_group_last_q       <= 1'b0;
      quant_final_kgroup_q     <= 1'b0;
    end else begin
      quant_valid_q <= quant_valid;
      if (quant_valid) begin
        quant_act_code_q         <= quant_act_code;
        quant_act_mode_q         <= quant_act_mode;
        quant_weight_code_q      <= quant_weight_code;
        quant_act_scale_exp_q    <= quant_act_scale_exp;
        quant_weight_scale_exp_q <= quant_weight_scale_exp;
        quant_group_last_q       <= quant_group_last;
        quant_final_kgroup_q     <= quant_final_kgroup;
      end else begin
        quant_group_last_q   <= 1'b0;
        quant_final_kgroup_q <= 1'b0;
      end
    end
  end

  mixshift_array16x16_flat_c16_row_triple_top #(
    .GROUP_SIZE     (GROUP_SIZE),
    .GACC_W         (GACC_W),
    .S3_GACC_SPLIT  (S3_GACC_SPLIT),
    .S3_GACC_NARROW (S3_GACC_NARROW)
  ) u_array (
    .clk             (clk),
    .rst_n           (rst_n),
    .clear_i         (clear_i),
    .valid_i         (quant_valid_q),
    .act_code_i      (quant_act_code_q),
    .act_mode_i      (quant_act_mode_q),
    .weight_code_i   (quant_weight_code_q),
    .cluster_valid_o (array_group_valid),
    .cluster_data_o  (array_group_data)
  );

  // One group of scale metadata is sufficient: the array produces its group
  // packet one cycle after the final quantized beat, and the CAcc accepts the
  // successor on the current group's terminal drain edge.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pending_act_scale_exp    <= '0;
      pending_weight_scale_exp <= '0;
      pending_final_kgroup     <= 1'b0;
      metadata_pending         <= 1'b0;
      metadata_error_o         <= 1'b0;
    end else if (clear_i) begin
      pending_act_scale_exp    <= '0;
      pending_weight_scale_exp <= '0;
      pending_final_kgroup     <= 1'b0;
      metadata_pending         <= 1'b0;
      metadata_error_o         <= 1'b0;
    end else begin
      if (quant_valid_q && quant_group_last_q) begin
        if (metadata_pending)
          metadata_error_o <= 1'b1;
        pending_act_scale_exp    <= quant_act_scale_exp_q;
        pending_weight_scale_exp <= quant_weight_scale_exp_q;
        pending_final_kgroup     <= quant_final_kgroup_q;
        metadata_pending         <= 1'b1;
      end
      if (array_group_valid) begin
        if (!metadata_pending)
          metadata_error_o <= 1'b1;
        metadata_pending <= 1'b0;
      end
    end
  end

  pow2_cacc_dequant_stream #(
    .ROWS         (ROWS),
    .COLS         (COLS),
    .GACC_W       (GACC_W),
    .CACC_W       (CACC_W),
    .SCALE_W      (SCALE_W),
    .LANES        (DEQUANT_LANES),
    .CACC_LSB_EXP (CACC_LSB_EXP)
  ) u_dequant (
    .clk                   (clk),
    .rst_n                 (rst_n),
    .clear_i               (clear_i),
    .group_valid_i         (array_group_valid && metadata_pending),
    .group_data_i          (array_group_data),
    .act_scale_exp_i       (pending_act_scale_exp),
    .weight_scale_exp_i    (pending_weight_scale_exp),
    .final_kgroup_i        (pending_final_kgroup),
    .result_valid_o        (result_valid_o),
    .result_fp16_o         (result_fp16_o),
    .result_base_index_o   (result_base_index_o),
    .result_last_o         (result_last_o),
    .result_final_kgroup_o (result_final_kgroup_o),
    .busy_o                (dequant_busy_o),
    .overflow_o            (dequant_overflow_o),
    .precision_lost_o      (cacc_precision_lost_o),
    .saturated_o           (cacc_saturated_o)
  );
endmodule
