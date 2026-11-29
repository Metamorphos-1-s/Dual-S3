// Local wrapper for exhaustive C8-Fused-v3 operand verification.
module mixshift_row_triple_pe #(
  parameter int GACC_W = 16
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic                     group_last_i,
  input  logic [3:0]               act_code_i,
  input  logic                     act_mode_i,
  input  logic [3:0]               weight_code_i,
  output logic signed [GACC_W-1:0] acc_o,
  output logic                     group_valid_o,
  output logic signed [GACC_W-1:0] group_sum_o
);

  logic       act_sign;
  logic [4:0] act_basis;
  logic       act_zero_unused;
  logic [6:0] act_triple;
  logic       weight_sign;
  logic       weight_zero;
  logic       use_triple;
  logic [1:0] scale_sel;

  fp4_act_basis_decode u_act_decode (
    .act_code_i  (act_code_i),
    .act_mode_i  (act_mode_i),
    .act_sign_o  (act_sign),
    .act_basis_o (act_basis),
    .act_zero_o  (act_zero_unused)
  );

  row_triple_gen u_triple_gen (
    .act_basis_i  (act_basis),
    .act_triple_o (act_triple)
  );

  fp4_e2m1_weight_row_triple_decode u_weight_decode (
    .weight_code_i (weight_code_i),
    .weight_sign_o (weight_sign),
    .weight_zero_o (weight_zero),
    .use_triple_o  (use_triple),
    .scale_sel_o   (scale_sel)
  );

  mixshift_row_triple_pe_core #(
    .GACC_W (GACC_W)
  ) u_core (
    .clk            (clk),
    .rst_n          (rst_n),
    .clear_i        (clear_i),
    .valid_i        (valid_i),
    .group_last_i   (group_last_i),
    .act_sign_i     (act_sign),
    .act_basis_i    (act_basis),
    .act_triple_i   (act_triple),
    .weight_sign_i  (weight_sign),
    .weight_zero_i  (weight_zero),
    .use_triple_i   (use_triple),
    .scale_sel_i    (scale_sel),
    .acc_o          (acc_o),
    .group_valid_o  (group_valid_o),
    .group_sum_o    (group_sum_o)
  );

endmodule
