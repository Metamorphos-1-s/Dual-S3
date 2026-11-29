// C8-Fused-v2 PE core: one primary shift selector plus a wired half-primary
// secondary term.  The proven original signed accumulator is retained.
module mixshift_single_select_pe_core #(
  parameter int GACC_W = 16
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic                     group_last_i,

  input  logic                     act_sign_i,
  input  logic [7:0]               shift0_i,
  input  logic [7:0]               shift1_i,
  input  logic [7:0]               shift2_i,
  input  logic [7:0]               shift3_i,

  input  logic                     weight_sign_i,
  input  logic                     term0_en_i,
  input  logic [1:0]               term0_sel_i,
  input  logic                     term1_en_i,

  output logic signed [GACC_W-1:0] acc_o,
  output logic                     group_valid_o,
  output logic signed [GACC_W-1:0] group_sum_o
);

  logic [7:0] term0;
  logic [7:0] term1;
  logic       product_sign;

  single_shift_pair_select u_pair_select (
    .shift0_i       (shift0_i),
    .shift1_i       (shift1_i),
    .shift2_i       (shift2_i),
    .shift3_i       (shift3_i),
    .primary_en_i   (term0_en_i),
    .primary_sel_i  (term0_sel_i),
    .secondary_en_i (term1_en_i),
    .term0_o        (term0),
    .term1_o        (term1)
  );

  assign product_sign = act_sign_i ^ weight_sign_i;

  signed_shift_accum #(
    .GACC_W (GACC_W)
  ) u_accum (
    .clk            (clk),
    .rst_n          (rst_n),
    .clear_i        (clear_i),
    .valid_i        (valid_i),
    .group_last_i   (group_last_i),
    .product_sign_i (product_sign),
    .term0_i        (term0),
    .term1_i        (term1),
    .acc_o          (acc_o),
    .group_valid_o  (group_valid_o),
    .group_sum_o    (group_sum_o)
  );

endmodule
