// Exact GAcc update for one already-reduced unsigned product magnitude.
module signed_magnitude_accum #(
  parameter int GACC_W = 16,
  parameter int MAG_W  = 9
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic                     group_last_i,
  input  logic                     product_sign_i,
  input  logic [MAG_W-1:0]         magnitude_i,
  output logic signed [GACC_W-1:0] acc_o,
  output logic                     group_valid_o,
  output logic signed [GACC_W-1:0] group_sum_o
);

  logic signed [GACC_W-1:0] magnitude_s;
  logic signed [GACC_W-1:0] delta_s;
  logic signed [GACC_W-1:0] acc_next;

  initial begin
    if (GACC_W <= MAG_W)
      $error("GACC_W must be greater than MAG_W");
  end

  always_comb begin
    magnitude_s = $signed({{(GACC_W-MAG_W){1'b0}}, magnitude_i});
    delta_s     = product_sign_i ? -magnitude_s : magnitude_s;
    acc_next    = acc_o + delta_s;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      acc_o         <= '0;
      group_valid_o <= 1'b0;
      group_sum_o   <= '0;
    end else begin
      group_valid_o <= 1'b0;
      if (clear_i) begin
        acc_o <= '0;
      end else if (valid_i) begin
        if (group_last_i) begin
          group_sum_o   <= acc_next;
          group_valid_o <= 1'b1;
          acc_o         <= '0;
        end else begin
          acc_o <= acc_next;
        end
      end
    end
  end

endmodule
