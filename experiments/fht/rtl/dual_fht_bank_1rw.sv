// Logical synchronous single-port SRAM. No reset of payload storage.
// Replace ONLY this module with a verified foundry macro adapter for PPA.
module dual_fht_bank_1rw #(
  parameter integer WIDTH=53, DEPTH=512,
  parameter integer ADDR_W=(DEPTH>1 ? $clog2(DEPTH) : 1)
)(input logic clk, en_i, we_i,
  input logic [ADDR_W-1:0] addr_i,
  input logic [WIDTH-1:0] wdata_i,
  output logic [WIDTH-1:0] rdata_o);
`ifdef DUAL_FHT_TSMC_HSSRAM
  // The macro names/ports match the project-provided original SRAM adapter.
  // Logical banks deeper than 64 use depth slices and a registered read mux.
  localparam integer MW=(WIDTH<=32?32:64), SLICES=(DEPTH+63)/64;
  localparam integer SW=(SLICES>1?$clog2(SLICES):1);
  wire[31:0] address_ext=addr_i;
  wire[MW-1:0] macro_data={{(MW-WIDTH){1'b0}},wdata_i};
  wire[MW-1:0] q[0:SLICES-1];
  logic[SW-1:0] read_slice;
  always_ff @(posedge clk)if(en_i&&!we_i)read_slice<=address_ext>>6;
  assign rdata_o=q[read_slice][WIDTH-1:0];
  genvar s;
  generate for(s=0;s<SLICES;s=s+1)begin:slice
    wire selected=en_i&&((address_ext>>6)==s);
    if(MW==32)begin:w32
      TEM5N28HPCPLVTA64X32M4SWSO macro_inst(
        .SLP(1'b0),.SD(1'b0),.A(address_ext[5:0]),.D(macro_data),
        .BWEB(we_i?32'b0:32'hffffffff),.WEB(~we_i),.CEB(~selected),.CLK(clk),.Q(q[s]));
    end else begin:w64
      TEM5N28HPCPLVTA64X64M4SWSO macro_inst(
        .SLP(1'b0),.SD(1'b0),.A(address_ext[5:0]),.D(macro_data),
        .BWEB(we_i?64'b0:64'hffffffffffffffff),.WEB(~we_i),.CEB(~selected),.CLK(clk),.Q(q[s]));
    end
  end endgenerate
  initial if(WIDTH>64)$fatal(1,"SRAM macro adapter supports WIDTH<=64");
`else
  logic [WIDTH-1:0] mem[0:DEPTH-1];
  always_ff @(posedge clk) if(en_i) begin
    if(we_i) mem[addr_i]<=wdata_i;
    else rdata_o<=mem[addr_i];
  end
`endif
endmodule
