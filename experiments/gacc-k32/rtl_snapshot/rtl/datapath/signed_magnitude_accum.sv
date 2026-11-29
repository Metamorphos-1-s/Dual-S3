// Exact GAcc update for one already-reduced unsigned product magnitude.
module signed_magnitude_accum #(
  parameter int GACC_W = 16,
  parameter int MAG_W  = 9,
  parameter bit SPLIT_UPDATE = 1'b0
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

  logic signed [GACC_W-1:0] acc_next;

  initial begin
    if (GACC_W <= MAG_W)
      $error("GACC_W must be greater than MAG_W");
  end

  generate
    if (SPLIT_UPDATE) begin : gen_split_update
      localparam int HI_W = GACC_W - MAG_W;
      logic [MAG_W:0] low_sum;
      logic [HI_W-1:0] high_acc, propagate;
      logic step_high;

      // For a subtraction, the carry out of the low bits means no borrow.
      assign low_sum = {1'b0, acc_o[MAG_W-1:0]}
                     + {1'b0, magnitude_i ^ {MAG_W{product_sign_i}}}
                     + {{MAG_W{1'b0}}, product_sign_i};
      assign step_high = low_sum[MAG_W] ^ product_sign_i;
      assign high_acc = acc_o[GACC_W-1:MAG_W];
      // Increment propagates through ones. Decrement propagates through zeros.
      assign propagate = high_acc ^ {HI_W{product_sign_i}};
      assign acc_next[MAG_W-1:0] = low_sum[MAG_W-1:0];
      assign acc_next[MAG_W] = high_acc[0] ^ step_high;
      for (genvar bit_idx = 1; bit_idx < HI_W; bit_idx++) begin : gen_high_bit
        assign acc_next[MAG_W+bit_idx] =
            high_acc[bit_idx] ^ (step_high & (&propagate[bit_idx-1:0]));
      end
    end else begin : gen_original_update
      logic signed [GACC_W-1:0] magnitude_s, delta_s;
      assign magnitude_s = $signed({{(GACC_W-MAG_W){1'b0}}, magnitude_i});
      assign delta_s = product_sign_i ? -magnitude_s : magnitude_s;
      assign acc_next = acc_o + delta_s;
    end
  endgenerate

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
