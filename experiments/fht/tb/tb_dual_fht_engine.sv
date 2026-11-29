module tb_dual_fht_engine;
  localparam integer IW=41,W=53;
  logic clk=0;always #5 clk=~clk;
  logic rst_n=0,clear=0,cv=0,cr,err,iv=0,ir,ov,orr=0,busy,done;
  logic[4:0] ln=0;logic bypass=0;
  logic[8*IW-1:0] din=0;wire[8*W-1:0] dout;
  wire[7:0] keep;wire[12:0] base;
  logic[IW-1:0] inputs[0:300000];logic[W-1:0] gold[0:300000];
  integer spec[0:500];integer case_count,c,offset,n,loaded,received,cycles,l,accepted;
  logic stalled;logic[8*W-1:0] previous;logic[7:0] pk;logic[12:0] pb;
  dual_fht_engine dut(.clk(clk),.rst_n(rst_n),.clear_i(clear),
    .cmd_valid_i(cv),.cmd_ready_o(cr),.cfg_log2_n_i(ln),.cfg_bypass_i(bypass),.config_error_o(err),
    .in_valid_i(iv),.in_ready_o(ir),.in_data_i(din),
    .out_valid_o(ov),.out_ready_i(orr),.out_data_o(dout),.out_keep_o(keep),
    .out_base_o(base),.busy_o(busy),.done_o(done));
  initial begin
    $readmemh("engine_input.mem",inputs);$readmemh("engine_gold.mem",gold);
    $readmemh("engine_spec.mem",spec);case_count=spec[0];
    repeat(3)@(negedge clk);rst_n=1;
    // Reject unsupported size without entering busy.
    @(negedge clk);ln=13;cv=1;@(negedge clk);cv=0;
    if(!err||busy)$fatal(1,"invalid configuration accepted");
    // Abort a partially loaded frame, then recover without resetting SRAM.
    @(negedge clk);ln=6;cv=1;@(negedge clk);cv=0;iv=1;
    repeat(2)@(negedge clk);iv=0;clear=1;@(negedge clk);clear=0;
    if(busy||ov)$fatal(1,"clear failed");
    // Clear while arithmetic is active, then while an output is stalled.
    @(negedge clk);ln=6;cv=1;@(negedge clk);cv=0;iv=1;
    repeat(8)@(negedge clk);iv=0;repeat(3)@(negedge clk);
    clear=1;@(negedge clk);clear=0;
    if(busy||ov)$fatal(1,"compute clear failed");
    @(negedge clk);ln=3;cv=1;@(negedge clk);cv=0;iv=1;
    @(negedge clk);iv=0;wait(ov);@(negedge clk);clear=1;
    @(negedge clk);clear=0;if(busy||ov)$fatal(1,"stalled-output clear failed");
    offset=0;
    for(c=0;c<case_count;c=c+1)begin
      @(negedge clk);ln=spec[1+2*c];bypass=spec[2+2*c];cv=1;
      @(negedge clk);cv=0;n=1<<ln;loaded=0;received=0;cycles=0;stalled=0;
      // Changes on config inputs after acceptance must be ignored.
      ln=0;bypass=!bypass;
      while(received<n)begin
        iv=(loaded<n)&&((cycles%5)!=1);orr=((cycles%7)!=2)&&((cycles%7)!=3);
        din=0;
        for(l=0;l<8;l=l+1)if(loaded+l<n)din[l*IW+:IW]=inputs[offset+loaded+l];
        @(posedge clk);
        if(stalled && (!ov || dout!==previous || keep!==pk || base!==pb))
          $fatal(1,"output changed under backpressure case %0d",c);
        stalled=ov&&!orr;previous=dout;pk=keep;pb=base;
        if(iv&&ir)loaded=loaded+8;
        if(ov&&orr)begin
          if(base!==received)$fatal(1,"bad natural-order base");
          for(l=0;l<8;l=l+1)begin
            if(keep[l] !== (received+l<n))$fatal(1,"bad lane keep");
            if(received+l<n && dout[l*W+:W]!==gold[offset+received+l])
              $fatal(1,"FHT mismatch case=%0d n=%0d i=%0d got=%0d want=%0d",c,n,received+l,$signed(dout[l*W+:W]),$signed(gold[offset+received+l]));
          end
          received=received+8;
        end
        cycles=cycles+1;if(cycles>200000)$fatal(1,"engine timeout");
        @(negedge clk);
      end
      iv=0;orr=0;offset=offset+n;
      $display("ENGINE_CASE_PASS case=%0d n=%0d cycles=%0d",c,n,cycles);
    end
    $display("DUAL_FHT_ENGINE_PASS cases=%0d",case_count);$finish;
  end
  initial begin #100000000;$fatal(1,"watchdog");end
endmodule
