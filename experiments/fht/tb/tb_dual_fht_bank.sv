module tb_dual_fht_bank;
  logic clk=0;always #5 clk=~clk;
  logic en=0,we=0;logic[8:0] addr=0;logic[52:0] data=0;
  wire[52:0] q53;wire[15:0] q16;
  logic[52:0] refmem[0:511];logic[52:0] old53;logic[15:0] old16;
  integer i,idx;
  dual_fht_bank_1rw #(.WIDTH(53)) wide(.clk(clk),.en_i(en),.we_i(we),.addr_i(addr),.wdata_i(data),.rdata_o(q53));
  dual_fht_bank_1rw #(.WIDTH(16)) narrow(.clk(clk),.en_i(en),.we_i(we),.addr_i(addr),.wdata_i(data[15:0]),.rdata_o(q16));
  initial begin
    for(i=0;i<512;i=i+1)begin
      @(negedge clk);en=1;we=1;addr=i;data=(53'h123456789abcd^(53'h102030405*i));refmem[i]=data;
    end
    for(i=0;i<2048;i=i+1)begin
      @(negedge clk);en=1;we=0;idx=(i*137)&511;addr=idx;
      @(posedge clk);#1;
      if(q53!==refmem[idx]||q16!==refmem[idx][15:0])$fatal(1,"bank read mismatch address=%0d",idx);
      old53=q53;old16=q16;
      @(negedge clk);en=0;addr=~addr;
      @(posedge clk);#1;if(q53!==old53||q16!==old16)$fatal(1,"disabled bank did not hold");
    end
    $display("DUAL_FHT_BANK_PASS widths=16,53 depth=512");$finish;
  end
endmodule
