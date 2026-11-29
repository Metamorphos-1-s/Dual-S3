// Select one exact magnitude from the shared v/3v row bases.
module rowfactor_product_select (
  input  logic [4:0] act_basis_i,
  input  logic [6:0] act_triple_i,
  input  logic       weight_zero_i,
  input  logic       use_triple_i,
  input  logic [1:0] scale_sel_i,
  output logic [8:0] product_magnitude_o
);

  logic [6:0] selected_base;

  always_comb begin
    // Keep the factorization explicit for synthesis: one narrow v/3v mux,
    // followed by one power-of-two wiring-shift mux.  The scale-3 code is
    // valid only for v, whose 5-bit range still fits the 9-bit result.
    selected_base = use_triple_i ? act_triple_i : {2'b00, act_basis_i};
    product_magnitude_o = 9'd0;
    if (!weight_zero_i) begin
      unique case (scale_sel_i)
        2'd0: product_magnitude_o = {2'b00, selected_base};
        2'd1: product_magnitude_o = {1'b0, selected_base, 1'b0};
        2'd2: product_magnitude_o = {selected_base, 2'b00};
        2'd3: product_magnitude_o = {1'b0, act_basis_i, 3'b000};
        default: product_magnitude_o = 9'd0;
      endcase
    end
  end

endmodule
