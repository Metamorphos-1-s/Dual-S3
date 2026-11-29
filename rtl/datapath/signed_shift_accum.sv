module signed_shift_accum #(
  parameter int GACC_W = 16
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic                     group_last_i,
  input  logic                     product_sign_i,
  input  logic [7:0]               term0_i,
  input  logic [7:0]               term1_i,
  output logic signed [GACC_W-1:0] acc_o,
  output logic                     group_valid_o,
  output logic signed [GACC_W-1:0] group_sum_o
);

  logic [8:0] term_sum_u;
  logic signed [GACC_W-1:0] term_sum_s;
  logic signed [GACC_W-1:0] delta_s;
  logic signed [GACC_W-1:0] acc_next;

  always_comb begin
    term_sum_u = {1'b0, term0_i} + {1'b0, term1_i};
    term_sum_s = $signed({{(GACC_W-9){1'b0}}, term_sum_u});
    delta_s    = product_sign_i ? -term_sum_s : term_sum_s;
    acc_next   = acc_o + delta_s;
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
          // group_sum includes the current cycle's term.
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
