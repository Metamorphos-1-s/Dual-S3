// Compact column-shared decode for the row-triple product family.
// A weight selects either v or 3v, followed by a power-of-two wiring shift.
module fp4_e2m1_weight_row_triple_decode (
  input  logic [3:0] weight_code_i,
  output logic       weight_sign_o,
  output logic       weight_zero_o,
  output logic       use_triple_o,
  output logic [1:0] scale_sel_o
);

  always_comb begin
    weight_sign_o = weight_code_i[3];
    weight_zero_o = 1'b0;
    use_triple_o  = 1'b0;
    scale_sel_o   = 2'd0;

    unique case (weight_code_i[2:0])
      3'd0: weight_zero_o = 1'b1;                // 0
      3'd1: begin use_triple_o = 1'b0; scale_sel_o = 2'd0; end // 1*v
      3'd2: begin use_triple_o = 1'b0; scale_sel_o = 2'd1; end // 2*v
      3'd3: begin use_triple_o = 1'b1; scale_sel_o = 2'd0; end // 1*(3v)
      3'd4: begin use_triple_o = 1'b0; scale_sel_o = 2'd2; end // 4*v
      3'd5: begin use_triple_o = 1'b1; scale_sel_o = 2'd1; end // 2*(3v)
      3'd6: begin use_triple_o = 1'b0; scale_sel_o = 2'd3; end // 8*v
      3'd7: begin use_triple_o = 1'b1; scale_sel_o = 2'd2; end // 4*(3v)
      default: weight_zero_o = 1'b1;
    endcase
  end

endmodule
