module group_counter #(
  parameter int GROUP_SIZE = 32
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               clear_i,
  input  logic               valid_i,
  output logic               group_last_o,
  output logic [((GROUP_SIZE <= 1) ? 1 : $clog2(GROUP_SIZE))-1:0] count_o
);

  assign group_last_o = valid_i && (count_o == GROUP_SIZE-1);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      count_o <= '0;
    end else if (clear_i) begin
      count_o <= '0;
    end else if (valid_i) begin
      if (group_last_o)
        count_o <= '0;
      else
        count_o <= count_o + 1'b1;
    end
  end

endmodule
