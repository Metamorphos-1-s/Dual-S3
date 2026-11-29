// Three registered radix-2 layers, II=1. mode=1/2/3 selects H2/H4/H8.
// Each layer is eight add/sub operations; H2/H4 retain fixed latency.
module dual_fht8_pipe #(
  parameter integer WIDTH=53, TAG_W=12
)(input logic clk,rst_n,clear_i,valid_i,
  input logic [1:0] mode_i,
  input logic [8*WIDTH-1:0] data_i,
  input logic [TAG_W-1:0] tag_i,
  output logic valid_o,
  output logic [8*WIDTH-1:0] data_o,
  output logic [TAG_W-1:0] tag_o);
  logic [2:0] v;
  logic [1:0] m[0:2];
  logic [TAG_W-1:0] t[0:2];
  genvar a,j;
  generate for(j=0;j<3;j=j+1) begin:layer
    logic [8*WIDTH-1:0] q;
    wire [8*WIDTH-1:0] din;
    wire [1:0] active_mode;
    if(j==0)begin:first
      assign din=data_i;assign active_mode=mode_i;
    end else begin:later
      assign din=layer[j-1].q;assign active_mode=m[j-1];
    end
    for(a=0;a<8;a=a+1) begin:lane
      localparam integer D=1<<j;
      if((a&D)==0) begin:sum
        always_ff @(posedge clk)
          if(active_mode>j)
            q[a*WIDTH+:WIDTH]<=$signed(din[a*WIDTH+:WIDTH])+$signed(din[(a+D)*WIDTH+:WIDTH]);
          else q[a*WIDTH+:WIDTH]<=din[a*WIDTH+:WIDTH];
      end else begin:diff
        always_ff @(posedge clk)
          if(active_mode>j)
            q[a*WIDTH+:WIDTH]<=$signed(din[(a-D)*WIDTH+:WIDTH])-$signed(din[a*WIDTH+:WIDTH]);
          else q[a*WIDTH+:WIDTH]<=din[a*WIDTH+:WIDTH];
      end
    end
  end endgenerate
  assign data_o=layer[2].q;
  always_ff @(posedge clk or negedge rst_n) begin
    if(!rst_n) begin v<='0; m[0]<=0;m[1]<=0;m[2]<=0;t[0]<=0;t[1]<=0;t[2]<=0;end
    else if(clear_i) v<='0;
    else begin
      v<={v[1:0],valid_i};
      m[0]<=mode_i;m[1]<=m[0];m[2]<=m[1];
      t[0]<=tag_i;t[1]<=t[0];t[2]<=t[1];
    end
  end
  assign valid_o=v[2]; assign tag_o=t[2];
endmodule
