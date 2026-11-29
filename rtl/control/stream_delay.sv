// Fixed-cycle stream delay used to construct input skew networks.
module stream_delay #(
  parameter int WIDTH = 1,
  parameter int DEPTH = 0
) (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             clear_i,
  input  logic [WIDTH-1:0] data_i,
  input  logic             valid_i,
  input  logic             last_i,
  output logic [WIDTH-1:0] data_o,
  output logic             valid_o,
  output logic             last_o
);

  generate
    if (DEPTH == 0) begin : gen_bypass
      always_comb begin
        if (clear_i) begin
          data_o  = '0;
          valid_o = 1'b0;
          last_o  = 1'b0;
        end else begin
          data_o  = data_i;
          valid_o = valid_i;
          last_o  = last_i;
        end
      end
    end else begin : gen_delay
      logic [WIDTH-1:0] data_q [0:DEPTH-1];
      logic             valid_q[0:DEPTH-1];
      logic             last_q [0:DEPTH-1];

      always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
          for (int i = 0; i < DEPTH; i++) begin
            data_q[i]  <= '0;
            valid_q[i] <= 1'b0;
            last_q[i]  <= 1'b0;
          end
        end else if (clear_i) begin
          for (int i = 0; i < DEPTH; i++) begin
            data_q[i]  <= '0;
            valid_q[i] <= 1'b0;
            last_q[i]  <= 1'b0;
          end
        end else begin
          data_q[0]  <= data_i;
          valid_q[0] <= valid_i;
          last_q[0]  <= last_i;
          for (int i = 1; i < DEPTH; i++) begin
            data_q[i]  <= data_q[i-1];
            valid_q[i] <= valid_q[i-1];
            last_q[i]  <= last_q[i-1];
          end
        end
      end

      always_comb begin
        data_o  = data_q[DEPTH-1];
        valid_o = valid_q[DEPTH-1];
        last_o  = last_q[DEPTH-1];
      end
    end
  endgenerate

endmodule
