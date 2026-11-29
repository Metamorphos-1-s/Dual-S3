// New DUAL-only wrapper around the unmodified DUAL group quantizer.
// Weight input is requested during replay, AFTER full activation rotation.
// Each accepted replay beat atomically joins activation[k] and weight[k].
// cmd_ready additionally waits for all previous quantized output to drain.
module dual_rotating_frontend_sram #(
  parameter integer ROWS=16,COLS=16,LOGN_MAX=12,SCALE_W=8
)(input logic clk,rst_n,clear_i,
  input logic cmd_valid_i,output logic cmd_ready_o,
  input logic[4:0] cfg_log2_n_i,input logic cfg_rotation_enable_i,
  output logic config_error_o,
  input logic act_valid_i,output logic act_ready_o,
  input logic[ROWS*16-1:0] act_fp16_i,input logic act_sign_flip_i,
  input logic weight_valid_i,output logic weight_ready_o,
  input logic[COLS*4-1:0] weight_code_i,
  input logic[COLS*SCALE_W-1:0] weight_scale_exp_i,
  output logic[LOGN_MAX:0] weight_k_index_o,
  output logic out_valid_o,input logic out_ready_i,
  output logic[ROWS*4-1:0] act_code_o,output logic[ROWS-1:0] act_mode_o,
  output logic[COLS*4-1:0] weight_code_o,
  output logic[ROWS*SCALE_W-1:0] act_scale_exp_o,
  output logic[COLS*SCALE_W-1:0] weight_scale_exp_o,
  output logic out_group_first_o,out_group_last_o,out_final_kgroup_o,
  output logic busy_o,done_o,special_input_seen_o,rotation_overflow_o);
  logic br_cmd_ready,br_valid,br_ready,br_error,br_special,fe_ready,fe_special;
  logic[ROWS*16-1:0] rotated;
  logic final_group,br_done,active;
  logic valid_config;
  assign valid_config=(cfg_log2_n_i>=5 && cfg_log2_n_i<=LOGN_MAX);
  assign cmd_ready_o=br_cmd_ready && !active && !clear_i;
  assign busy_o=active;
  assign br_ready=weight_valid_i && fe_ready && !clear_i;
  assign weight_ready_o=br_valid && fe_ready && !clear_i;
  assign special_input_seen_o=br_special || fe_special;
  dual_fht16_activation_bridge #(.ROWS(ROWS),.LOGN_MAX(LOGN_MAX)) bridge(
    .clk(clk),.rst_n(rst_n),.clear_i(clear_i),
    .cmd_valid_i(cmd_valid_i && cmd_ready_o && valid_config),.cmd_ready_o(br_cmd_ready),
    .cfg_log2_n_i(cfg_log2_n_i),.cfg_rotation_enable_i(cfg_rotation_enable_i),
    .config_error_o(br_error),.in_valid_i(act_valid_i),.in_ready_o(act_ready_o),
    .act_fp16_i(act_fp16_i),.act_sign_flip_i(act_sign_flip_i),
    .out_valid_o(br_valid),.out_ready_i(br_ready),.act_fp16_o(rotated),
    .k_index_o(weight_k_index_o),.final_kgroup_o(final_group),.frame_last_o(),
    .busy_o(),.done_o(br_done),.special_input_seen_o(br_special),
    .rotation_overflow_o(rotation_overflow_o));
  fp16_dual_codebook_frontend_sram #(.ROWS(ROWS),.COLS(COLS),.GROUP_SIZE(32),.SCALE_W(SCALE_W)) frontend(
    .clk(clk),.rst_n(rst_n),.clear_i(clear_i),
    .in_valid_i(br_valid && weight_valid_i && !clear_i),.in_ready_o(fe_ready),
    .act_fp16_i(rotated),.weight_code_i(weight_code_i),.weight_scale_exp_i(weight_scale_exp_i),
    .final_kgroup_i(final_group),.out_valid_o(out_valid_o),.out_ready_i(out_ready_i),
    .act_code_o(act_code_o),.act_mode_o(act_mode_o),.weight_code_o(weight_code_o),
    .act_scale_exp_o(act_scale_exp_o),.weight_scale_exp_o(weight_scale_exp_o),
    .out_group_first_o(out_group_first_o),.out_group_last_o(out_group_last_o),
    .out_final_kgroup_o(out_final_kgroup_o),.special_input_seen_o(fe_special));
  always_ff @(posedge clk or negedge rst_n)begin
    if(!rst_n)begin active<=0;done_o<=0;config_error_o<=0;end
    else if(clear_i)begin active<=0;done_o<=0;config_error_o<=0;end
    else begin
      done_o<=0;
      if(cmd_valid_i && cmd_ready_o)begin
        config_error_o<=!valid_config;
        if(valid_config)active<=1;
      end
      if(out_valid_o && out_ready_i && out_group_last_o && out_final_kgroup_o)begin
        active<=0;done_o<=1;
      end
    end
  end
endmodule
