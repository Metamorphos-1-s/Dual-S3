// C8-Fused-v3 PE core.  v and 3v are row/cluster shared, so each PE performs
// only one exact family/scale selection before its signed accumulator.
module mixshift_row_triple_pe_core #(
  parameter int GACC_W = 16,
  parameter int LOCAL_GACC_W = GACC_W,
  parameter bit GACC_SPLIT_UPDATE = 1'b0
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic                     group_last_i,
  input  logic                     act_sign_i,
  input  logic [4:0]               act_basis_i,
  input  logic [6:0]               act_triple_i,
  input  logic                     weight_sign_i,
  input  logic                     weight_zero_i,
  input  logic                     use_triple_i,
  input  logic [1:0]               scale_sel_i,
  output logic signed [GACC_W-1:0] acc_o,
  output logic                     group_valid_o,
  output logic signed [GACC_W-1:0] group_sum_o
);

  logic [8:0] product_magnitude;
  logic       product_sign;
  logic signed [LOCAL_GACC_W-1:0] local_acc, local_group_sum;

  assign acc_o = {{(GACC_W-LOCAL_GACC_W){local_acc[LOCAL_GACC_W-1]}}, local_acc};
  assign group_sum_o =
      {{(GACC_W-LOCAL_GACC_W){local_group_sum[LOCAL_GACC_W-1]}}, local_group_sum};

  rowfactor_product_select u_product_select (
    .act_basis_i         (act_basis_i),
    .act_triple_i        (act_triple_i),
    .weight_zero_i       (weight_zero_i),
    .use_triple_i        (use_triple_i),
    .scale_sel_i         (scale_sel_i),
    .product_magnitude_o (product_magnitude)
  );

  assign product_sign = act_sign_i ^ weight_sign_i;

  signed_magnitude_accum #(
    .GACC_W       (LOCAL_GACC_W),
    .MAG_W        (9),
    .SPLIT_UPDATE (GACC_SPLIT_UPDATE)
  ) u_accum (
    .clk            (clk),
    .rst_n          (rst_n),
    .clear_i        (clear_i),
    .valid_i        (valid_i),
    .group_last_i   (group_last_i),
    .product_sign_i (product_sign),
    .magnitude_i    (product_magnitude),
    .acc_o          (local_acc),
    .group_valid_o  (group_valid_o),
    .group_sum_o    (local_group_sum)
  );

endmodule
