// Connects a CAcc result stream to a one-cycle synchronous RHS read port.
// On a request, RHS memory captures the address at this rising edge and
// presents the corresponding RHS word before the next rising edge.
module dual_s3_simd_epilogue #(
  parameter int LANES = 8,
  parameter int INDEX_W = 8
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  clear_i,
  input  logic [1:0]            op_i,
  input  logic                  cacc_result_valid_i,
  input  logic [LANES*16-1:0]   cacc_result_fp16_i,
  input  logic [INDEX_W-1:0]    cacc_result_base_index_i,
  input  logic                  cacc_result_last_i,
  input  logic                  cacc_result_final_kgroup_i,
  output logic                  rhs_read_o,
  output logic [INDEX_W-1:0]    rhs_base_index_o,
  input  logic [LANES*16-1:0]   rhs_fp16_i,
  output logic                  result_valid_o,
  output logic [LANES*16-1:0]   result_fp16_o,
  output logic [INDEX_W-1:0]    result_base_index_o,
  output logic                  result_last_o,
  output logic                  result_final_kgroup_o
);
  logic a_valid_q;
  logic [LANES*16-1:0] a_q;
  logic [INDEX_W-1:0] index_q;
  logic [1:0] op_q;
  logic last_q, final_q;

  assign rhs_read_o = rst_n && !clear_i && cacc_result_valid_i && (op_i != 2'b00);
  assign rhs_base_index_o = cacc_result_base_index_i;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)
      a_valid_q <= 1'b0;
    else
      a_valid_q <= !clear_i && cacc_result_valid_i;
  end

  always_ff @(posedge clk) begin
    if (rst_n && !clear_i && cacc_result_valid_i) begin
      a_q <= cacc_result_fp16_i;
      index_q <= cacc_result_base_index_i;
      op_q <= op_i;
      last_q <= cacc_result_last_i;
      final_q <= cacc_result_final_kgroup_i;
    end
  end

  dual_s3_fp16_simd #(.LANES(LANES), .INDEX_W(INDEX_W)) u_simd (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i),
    .in_valid_i(a_valid_q), .op_i(op_q),
    .a_fp16_i(a_q), .b_fp16_i(rhs_fp16_i),
    .base_index_i(index_q), .last_i(last_q), .final_kgroup_i(final_q),
    .out_valid_o(result_valid_o), .result_fp16_o(result_fp16_o),
    .base_index_o(result_base_index_o), .last_o(result_last_o),
    .final_kgroup_o(result_final_kgroup_o)
  );
endmodule
