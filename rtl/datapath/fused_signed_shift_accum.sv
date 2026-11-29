// Exact fused accumulation for the two-term MixShift product.
//
// Instead of materializing
//   term_sum = term0 + term1;
//   delta    = sign ? -term_sum : term_sum;
//   acc_next = acc + delta;
// this block directly evaluates
//   acc_next = acc +/- term0 +/- term1
// with one carry-save compression layer followed by one carry-propagate add.
//
// For a negative product, two's-complement arithmetic gives
//   acc - t0 - t1 = acc + ~t0 + ~t1 + 2  (modulo 2**GACC_W).
// The +2 correction is injected as the carry-in at bit 1 of the final adder.
module fused_signed_shift_accum #(
  parameter int GACC_W = 16,
  parameter int TERM_W = 8
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     clear_i,
  input  logic                     valid_i,
  input  logic                     group_last_i,
  input  logic                     product_sign_i,
  input  logic [TERM_W-1:0]        term0_i,
  input  logic [TERM_W-1:0]        term1_i,
  output logic signed [GACC_W-1:0] acc_o,
  output logic                     group_valid_o,
  output logic signed [GACC_W-1:0] group_sum_o
);

  logic [GACC_W-1:0] acc_u;
  logic [GACC_W-1:0] operand0;
  logic [GACC_W-1:0] operand1;
  logic [GACC_W-1:0] csa_sum;
  logic [GACC_W-1:0] csa_carry;
  logic [GACC_W-1:0] acc_next_u;
  logic [GACC_W:0]   ripple_carry;
  logic signed [GACC_W-1:0] acc_next;

  initial begin
    if (GACC_W <= TERM_W)
      $error("GACC_W must be greater than TERM_W");
    if (GACC_W < 2)
      $error("GACC_W must be at least 2 for the negative-term correction");
  end

  assign acc_u = acc_o;

  // Positive product: zero-extended term.
  // Negative product: one's complement of the zero-extended term.  The two
  // missing +1 corrections are combined into +2 below.
  assign operand0 = {
    {(GACC_W-TERM_W){product_sign_i}},
    term0_i ^ {TERM_W{product_sign_i}}
  };
  assign operand1 = {
    {(GACC_W-TERM_W){product_sign_i}},
    term1_i ^ {TERM_W{product_sign_i}}
  };

  // 3:2 carry-save compression.  csa_carry bit i has weight 2**i and is
  // shifted left by one when consumed by the final adder.
  assign csa_sum = acc_u ^ operand0 ^ operand1;
  assign csa_carry = (acc_u & operand0)
                   | (acc_u & operand1)
                   | (operand0 & operand1);

  // Final carry-propagate add of csa_sum + (csa_carry << 1).
  // With product_sign_i=1, ripple_carry[1] injects value 2 and completes
  // acc + ~term0 + ~term1 + 2 exactly in two's-complement arithmetic.
  assign acc_next_u[0] = csa_sum[0];
  assign ripple_carry[0] = 1'b0;
  assign ripple_carry[1] = product_sign_i;
  generate
    for (genvar bit_index = 1; bit_index < GACC_W; bit_index++) begin : gen_final_cpa
      assign {ripple_carry[bit_index+1], acc_next_u[bit_index]} =
        {1'b0, csa_sum[bit_index]}
        + {1'b0, csa_carry[bit_index-1]}
        + {1'b0, ripple_carry[bit_index]};
    end
  endgenerate

  assign acc_next = $signed(acc_next_u);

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
          // The group result includes the current (32nd by default) product.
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
