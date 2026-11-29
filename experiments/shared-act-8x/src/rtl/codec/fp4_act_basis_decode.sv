module fp4_act_basis_decode (
  input  logic [3:0] act_code_i,
  input  logic       act_mode_i,  // 0: E1M2, 1: E2M1
  output logic       act_sign_o,
  output logic [4:0] act_basis_o,
  output logic       act_zero_o
);

  logic [2:0] mag_code;
  logic [3:0] e2m1_basis;

  always_comb begin
    act_sign_o = act_code_i[3];
    mag_code   = act_code_i[2:0];

    // E2M1 magnitude represented as b in value=b/2.
    unique case (mag_code)
      3'd0: e2m1_basis = 4'd0;
      3'd1: e2m1_basis = 4'd1;
      3'd2: e2m1_basis = 4'd2;
      3'd3: e2m1_basis = 4'd3;
      3'd4: e2m1_basis = 4'd4;
      3'd5: e2m1_basis = 4'd6;
      3'd6: e2m1_basis = 4'd8;
      3'd7: e2m1_basis = 4'd12;
      default: e2m1_basis = 4'd0;
    endcase

    if (act_mode_i == 1'b0) begin
      // E1M2 value = sign * magnitude_code / 4.
      act_basis_o = {2'b00, mag_code};
    end else begin
      // E2M1 value = sign * e2m1_basis / 2
      //             = sign * (2*e2m1_basis) / 4.
      act_basis_o = {e2m1_basis, 1'b0};
    end

    act_zero_o = (mag_code == 3'd0);
  end

endmodule
