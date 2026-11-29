// One narrow K32 tile downstream of the shared quantization boundary.
module dual_s3_shared_narrow_tile (
  input  logic         clk, rst_n, clear_i,
  input  logic         quant_valid_q, quant_group_last_q, quant_final_kgroup_q,
  input  logic [63:0]  quant_act_code_q, quant_weight_code_q,
  input  logic [15:0]  quant_act_mode_q,
  input  logic [127:0] quant_act_scale_exp_q, quant_weight_scale_exp_q,
  output logic         result_valid_o,
  output logic [127:0] result_fp16_o,
  output logic [7:0]   result_base_index_o,
  output logic         result_last_o, result_final_kgroup_o,
  output logic         dequant_busy_o, metadata_error_o, dequant_overflow_o,
  output logic         cacc_precision_lost_o, cacc_saturated_o
);
  localparam int ROWS = 16;
  localparam int COLS = 16;
  localparam int PES = ROWS * COLS;
  localparam int GROUP_SIZE = 32;
  localparam int GACC_W = 16;
  localparam int CACC_W = 32;
  localparam int SCALE_W = 8;
  localparam int DEQUANT_LANES = 8;
  localparam int CACC_LSB_EXP = -16;

  logic                         array_group_valid;
  logic [PES*GACC_W-1:0]        array_group_data;

  logic [ROWS*SCALE_W-1:0]      pending_act_scale_exp;
  logic [COLS*SCALE_W-1:0]      pending_weight_scale_exp;
  logic                         pending_final_kgroup;
  logic                         metadata_pending;

  mixshift_array16x16_flat_c16_row_triple_top #(
    .GROUP_SIZE     (GROUP_SIZE),
    .GACC_W         (GACC_W),
    .S3_GACC_SPLIT  (1'b0),
    .S3_GACC_NARROW (1'b1)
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
