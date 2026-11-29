module shift_term_select (
  input  logic [7:0] shift0_i,
  input  logic [7:0] shift1_i,
  input  logic [7:0] shift2_i,
  input  logic [7:0] shift3_i,
  input  logic       term0_en_i,
  input  logic [1:0] term0_sel_i,
  input  logic       term1_en_i,
  input  logic [1:0] term1_sel_i,
  output logic [7:0] term0_o,
  output logic [7:0] term1_o
);

  function automatic logic [7:0] select_shift(
    input logic [1:0] sel,
    input logic [7:0] s0,
    input logic [7:0] s1,
    input logic [7:0] s2,
    input logic [7:0] s3
  );
    unique case (sel)
      2'd0: select_shift = s0;
      2'd1: select_shift = s1;
      2'd2: select_shift = s2;
      2'd3: select_shift = s3;
      default: select_shift = 8'd0;
    endcase
  endfunction

  always_comb begin
    term0_o = term0_en_i ? select_shift(term0_sel_i, shift0_i, shift1_i,
                                        shift2_i, shift3_i) : 8'd0;
    term1_o = term1_en_i ? select_shift(term1_sel_i, shift0_i, shift1_i,
                                        shift2_i, shift3_i) : 8'd0;
  end

endmodule
