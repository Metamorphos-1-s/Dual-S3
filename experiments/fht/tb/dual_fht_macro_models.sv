// FUNCTIONAL TEST STUBS ONLY. No timing, power or foundry characterization.
module TEM5N28HPCPLVTA64X32M4SWSO(
  input logic SLP,SD,input logic[5:0] A,input logic[31:0] D,BWEB,
  input logic WEB,CEB,CLK,output logic[31:0] Q);
  logic[31:0] mem[0:63];
  always @(posedge CLK)if(!CEB&&!SLP&&!SD)begin
    if(!WEB)mem[A]<=(mem[A]&BWEB)|(D&~BWEB);
    else Q<=mem[A];
  end
endmodule
module TEM5N28HPCPLVTA64X64M4SWSO(
  input logic SLP,SD,input logic[5:0] A,input logic[63:0] D,BWEB,
  input logic WEB,CEB,CLK,output logic[63:0] Q);
  logic[63:0] mem[0:63];
  always @(posedge CLK)if(!CEB&&!SLP&&!SD)begin
    if(!WEB)mem[A]<=(mem[A]&BWEB)|(D&~BWEB);
    else Q<=mem[A];
  end
endmodule
