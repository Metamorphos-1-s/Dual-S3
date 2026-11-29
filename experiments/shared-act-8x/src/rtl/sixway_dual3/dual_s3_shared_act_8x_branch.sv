// A registered broadcast branch serves four 16x16 tiles without changing initiation interval.
module dual_s3_shared_act_8x_branch (
  input  logic          clk, rst_n, clear_i,
  input  logic          valid_i, group_last_i, final_kgroup_i,
  input  logic [63:0]   act_code_i,
  input  logic [15:0]   act_mode_i,
  input  logic [127:0]  act_scale_exp_i,
  input  logic [255:0]  weight_code_i,
  input  logic [511:0]  weight_scale_exp_i,
  output logic [3:0]    result_valid_o,
  output logic [511:0]  result_fp16_o,
  output logic [31:0]   result_base_index_o,
  output logic [3:0]    result_last_o, result_final_kgroup_o, dequant_busy_o,
  output logic [3:0]    metadata_error_o, dequant_overflow_o,
  output logic [3:0]    cacc_precision_lost_o, cacc_saturated_o
);
  logic valid_q, group_last_q, final_kgroup_q;
  logic [63:0] act_code_q;
  logic [15:0] act_mode_q;
  logic [127:0] act_scale_exp_q;
  logic [255:0] weight_code_q;
  logic [511:0] weight_scale_exp_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid_q <= 1'b0;
      {group_last_q, final_kgroup_q} <= '0;
      {act_code_q, act_mode_q, act_scale_exp_q, weight_code_q, weight_scale_exp_q} <= '0;
    end else if (clear_i) begin
      valid_q <= 1'b0;
      {group_last_q, final_kgroup_q} <= '0;
      {act_code_q, act_mode_q, act_scale_exp_q, weight_code_q, weight_scale_exp_q} <= '0;
    end else begin
      valid_q <= valid_i;
      group_last_q <= valid_i && group_last_i;
      final_kgroup_q <= valid_i && final_kgroup_i;
      if (valid_i) begin
        act_code_q         <= act_code_i;
        act_mode_q         <= act_mode_i;
        act_scale_exp_q    <= act_scale_exp_i;
        weight_code_q      <= weight_code_i;
        weight_scale_exp_q <= weight_scale_exp_i;
      end
    end
  end

  for (genvar tile = 0; tile < 4; tile++) begin : gen_tiles
    dual_s3_shared_narrow_tile u_tile (
      .clk(clk), .rst_n(rst_n), .clear_i(clear_i),
      .quant_valid_q(valid_q), .quant_group_last_q(group_last_q),
      .quant_final_kgroup_q(final_kgroup_q), .quant_act_code_q(act_code_q),
      .quant_act_mode_q(act_mode_q), .quant_act_scale_exp_q(act_scale_exp_q),
      .quant_weight_code_q(weight_code_q[tile*64 +: 64]),
      .quant_weight_scale_exp_q(weight_scale_exp_q[tile*128 +: 128]),
      .result_valid_o(result_valid_o[tile]), .result_fp16_o(result_fp16_o[tile*128 +: 128]),
      .result_base_index_o(result_base_index_o[tile*8 +: 8]), .result_last_o(result_last_o[tile]),
      .result_final_kgroup_o(result_final_kgroup_o[tile]), .dequant_busy_o(dequant_busy_o[tile]),
      .metadata_error_o(metadata_error_o[tile]), .dequant_overflow_o(dequant_overflow_o[tile]),
      .cacc_precision_lost_o(cacc_precision_lost_o[tile]), .cacc_saturated_o(cacc_saturated_o[tile])
    );
  end
endmodule
