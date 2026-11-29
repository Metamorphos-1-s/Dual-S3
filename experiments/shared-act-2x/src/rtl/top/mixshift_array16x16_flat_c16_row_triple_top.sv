// Flat 16x16 C8-Fused-v3 RowTriple experiment.
//
// CLUSTER_COLS equals COLS, so there is one logical cluster and no internal
// cluster-boundary register.  Each decoded activation basis and 3v value is
// shared by all 16 PEs in its row; each decoded weight control is shared by
// all 16 PEs in its column.
module mixshift_array16x16_flat_c16_row_triple_top #(
  parameter int GROUP_SIZE = 32,
  parameter int GACC_W     = 16,
  parameter bit S3_GACC_SPLIT = 1'b0,
  parameter bit S3_GACC_NARROW = 1'b0
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic [63:0]              act_code_i,
  input  logic [15:0]              act_mode_i,
  input  logic [63:0]              weight_code_i,
  output logic                     cluster_valid_o,
  output logic [16*16*GACC_W-1:0] cluster_data_o
);
  mixshift_array_boundary_pipeline #(
    .ROWS             (16),
    .COLS             (16),
    .CLUSTER_COLS     (16),
    .GROUP_SIZE       (GROUP_SIZE),
    .GACC_W           (GACC_W),
    .ROW_TRIPLE_FUSED (1'b1),
    .S3_GACC_SPLIT    (S3_GACC_SPLIT),
    .S3_GACC_NARROW   (S3_GACC_NARROW)
  ) u_array (.*);
endmodule
