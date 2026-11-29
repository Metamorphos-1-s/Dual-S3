// All valid beats are accepted. The downstream must accept every valid beat.
// Lane i is packed in bits 16*i +: 16. A single opcode applies to all lanes.
module dual_s3_fp16_simd #(
  parameter int LANES = 8,
  parameter int INDEX_W = 8
) (
  input  logic                   clk,
  input  logic                   rst_n,
  input  logic                   clear_i,
  input  logic                   in_valid_i,
  input  logic [1:0]             op_i,
  input  logic [LANES*16-1:0]    a_fp16_i,
  input  logic [LANES*16-1:0]    b_fp16_i,
  input  logic [INDEX_W-1:0]     base_index_i,
  input  logic                   last_i,
  input  logic                   final_kgroup_i,
  output logic                   out_valid_o,
  output logic [LANES*16-1:0]    result_fp16_o,
  output logic [INDEX_W-1:0]     base_index_o,
  output logic                   last_o,
  output logic                   final_kgroup_o
);
  logic [3:0] valid_q;
  logic [INDEX_W+1:0] meta_q [0:3];
  logic [3:0] lane_enables;

  assign lane_enables = {valid_q[2:0], in_valid_i};
  assign out_valid_o = valid_q[3] && !clear_i;
  assign {base_index_o, last_o, final_kgroup_o} = meta_q[3];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)
      valid_q <= '0;
    else if (clear_i)
      valid_q <= '0;
    else
      valid_q <= lane_enables;
  end

  always_ff @(posedge clk) begin
    if (rst_n && !clear_i) begin
      if (in_valid_i)
        meta_q[0] <= {base_index_i, last_i, final_kgroup_i};
      for (int stage = 1; stage < 4; stage++)
        if (valid_q[stage-1])
          meta_q[stage] <= meta_q[stage-1];
    end
  end

  for (genvar lane = 0; lane < LANES; lane++) begin : gen_lane
    dual_s3_fp16_simd_lane u_lane (
      .clk(clk), .rst_n(rst_n), .clear_i(clear_i), .valid_i(lane_enables), .op_i(op_i),
      .a_i(a_fp16_i[lane*16 +: 16]), .b_i(b_fp16_i[lane*16 +: 16]),
      .result_o(result_fp16_o[lane*16 +: 16])
    );
  end
endmodule
