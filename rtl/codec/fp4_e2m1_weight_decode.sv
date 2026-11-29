module fp4_e2m1_weight_decode (
  input  logic [3:0] weight_code_i,
  output logic       weight_sign_o,
  output logic       weight_zero_o,
  output logic       term0_en_o,
  output logic [1:0] term0_sel_o,
  output logic       term1_en_o,
  output logic [1:0] term1_sel_o
);

  always_comb begin
    weight_sign_o = weight_code_i[3];
    weight_zero_o = 1'b0;
    term0_en_o    = 1'b0;
    term0_sel_o   = 2'd0;
    term1_en_o    = 1'b0;
    term1_sel_o   = 2'd0;

    // Shift candidate index j means v_a << j.
    unique case (weight_code_i[2:0])
      3'd0: begin // b_w = 0
        weight_zero_o = 1'b1;
      end
      3'd1: begin // b_w = 1 = 1
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd0;
      end
      3'd2: begin // b_w = 2
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd1;
      end
      3'd3: begin // b_w = 3 = 2 + 1
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd1;
        term1_en_o  = 1'b1;
        term1_sel_o = 2'd0;
      end
      3'd4: begin // b_w = 4
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd2;
      end
      3'd5: begin // b_w = 6 = 4 + 2
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd2;
        term1_en_o  = 1'b1;
        term1_sel_o = 2'd1;
      end
      3'd6: begin // b_w = 8
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd3;
      end
      3'd7: begin // b_w = 12 = 8 + 4
        term0_en_o  = 1'b1;
        term0_sel_o = 2'd3;
        term1_en_o  = 1'b1;
        term1_sel_o = 2'd2;
      end
      default: begin
        weight_zero_o = 1'b1;
      end
    endcase
  end

endmodule
