module tb_dual_rotating_frontend;
  logic clk=0;always #5 clk=~clk;
  logic rst_n=0,clear=0,cv=0,cr,enable=0,err,av=0,ar,flip=0,wv=0,wr,ov,orr=0;
  logic[4:0] ln=0;logic[255:0] act=0;logic[63:0] weight=0;logic[127:0] wexp=0;
  wire[12:0] wk;wire[63:0] ac,wc;wire[15:0] mode;wire[127:0] ae,we;
  wire first,last,finalg,busy,done,special,overflow;
  logic[255:0] input_mem[0:10000];logic flip_mem[0:10000];logic[255:0] rotated_gold[0:10000];logic[1:0] status_gold[0:100];
  logic[63:0] weight_mem[0:10000],quant_gold[0:10000];
  logic[127:0] wscale_mem[0:10000],scale_gold[0:10000];
  logic[15:0] mode_gold[0:10000];logic[4095:0] pe_gold[0:500];integer spec[0:100];
  wire[255:0] pe_valid;wire[4095:0] pe_sum;
  integer offset=0,frame=0,n,loaded,joined,received,cycles,i,r,c,pe_groups=0,frames,total_out=0;
  logic stalled=0;logic[402:0] old_output;
  wire[402:0] packed_output={ac,wc,mode,ae,we,first,last,finalg};
  dual_rotating_frontend_sram dut(.clk(clk),.rst_n(rst_n),.clear_i(clear),
    .cmd_valid_i(cv),.cmd_ready_o(cr),.cfg_log2_n_i(ln),.cfg_rotation_enable_i(enable),.config_error_o(err),
    .act_valid_i(av),.act_ready_o(ar),.act_fp16_i(act),.act_sign_flip_i(flip),
    .weight_valid_i(wv),.weight_ready_o(wr),.weight_code_i(weight),.weight_scale_exp_i(wexp),
    .weight_k_index_o(wk),.out_valid_o(ov),.out_ready_i(orr),.act_code_o(ac),.act_mode_o(mode),
    .weight_code_o(wc),.act_scale_exp_o(ae),.weight_scale_exp_o(we),
    .out_group_first_o(first),.out_group_last_o(last),.out_final_kgroup_o(finalg),
    .busy_o(busy),.done_o(done),.special_input_seen_o(special),.rotation_overflow_o(overflow));
  genvar rr,cc;
  generate for(rr=0;rr<16;rr=rr+1)begin:rows
    for(cc=0;cc<16;cc=cc+1)begin:cols
      mixshift_row_triple_pe pe(.clk(clk),.rst_n(rst_n),.clear_i(clear),
        .valid_i(ov&&orr),.group_last_i(last),.act_code_i(ac[rr*4+:4]),
        .act_mode_i(mode[rr]),.weight_code_i(wc[cc*4+:4]),.acc_o(),
        .group_valid_o(pe_valid[rr*16+cc]),.group_sum_o(pe_sum[(rr*16+cc)*16+:16]));
    end
  end endgenerate
  always @(posedge clk)if(rst_n&&!clear&&pe_valid[0])begin
    if(pe_valid!=={256{1'b1}})$fatal(1,"PE group valid skew");
    if(pe_sum!==pe_gold[pe_groups])$fatal(1,"PE group mismatch %0d",pe_groups);
    pe_groups=pe_groups+1;
  end
  initial begin
    $readmemh("integration_spec.mem",spec);frames=spec[0];
    $readmemh("tile_input.mem",input_mem);$readmemh("tile_flip.mem",flip_mem);
    $readmemh("rotated_gold.mem",rotated_gold);$readmemh("status_gold.mem",status_gold);
    $readmemh("tile_weight.mem",weight_mem);$readmemh("tile_wscale.mem",wscale_mem);
    $readmemh("quant_gold.mem",quant_gold);$readmemh("mode_gold.mem",mode_gold);
    $readmemh("scale_gold.mem",scale_gold);$readmemh("pe_gold.mem",pe_gold);
    repeat(3)@(negedge clk);rst_n=1;
    @(negedge clk);cv=1;ln=4;@(negedge clk);cv=0;
    if(!err||busy)$fatal(1,"partial K32 frame accepted");
    for(frame=0;frame<frames;frame=frame+1)begin
      @(negedge clk);if(!cr)$fatal(1,"previous frame not drained");
      ln=spec[1+2*frame];enable=spec[2+2*frame];n=1<<ln;cv=1;
      @(negedge clk);cv=0;loaded=0;joined=0;received=0;cycles=0;stalled=0;
      while(received<n)begin
        av=(loaded<n)&&((cycles%7)!=1);wv=(joined<n)&&((cycles%11)!=3);
        orr=((cycles%9)!=2)&&((cycles%9)!=3)&&((cycles%9)!=4);
        if(loaded<n)begin act=input_mem[offset+loaded];flip=flip_mem[offset+loaded];end
        if(joined<n)begin weight=weight_mem[offset+joined];wexp=wscale_mem[offset+joined];end
        @(posedge clk);
        if(cr)$fatal(1,"command reopened while frame active");
        if(stalled && (!ov || packed_output!==old_output))$fatal(1,"quantizer output changed under stall");
        stalled=ov&&!orr;old_output=packed_output;
        if(av&&ar)loaded=loaded+1;
        if(wv&&wr)begin
          if(wk!==joined)$fatal(1,"weight index mismatch %0d vs %0d",wk,joined);
          if(dut.rotated!==rotated_gold[offset+joined])$fatal(1,"raw rotated FP16 mismatch frame=%0d k=%0d",frame,joined);
          joined=joined+1;
        end
        if(ov&&orr)begin
          if(ac!==quant_gold[offset+received])$fatal(1,"activation codes mismatch frame=%0d k=%0d",frame,received);
          if(mode!==mode_gold[offset+received])$fatal(1,"mode mismatch");
          if(ae!==scale_gold[offset+received])$fatal(1,"activation scale mismatch");
          if(wc!==weight_mem[offset+received]||we!==wscale_mem[offset+received])$fatal(1,"weight mismatch");
          if(first!==(received%32==0)||last!==(received%32==31)||finalg!==(received>=n-32))$fatal(1,"group flags mismatch");
          received=received+1;total_out=total_out+1;
        end
        cycles=cycles+1;if(cycles>500000)$fatal(1,"integration timeout");
        @(negedge clk);
      end
      av=0;wv=0;orr=0;
      if(loaded!=n||joined!=n||overflow!==status_gold[frame][1]||special!==status_gold[frame][0]||err)$fatal(1,"frame status mismatch");
      offset=offset+n;
      $display("INTEGRATION_FRAME_PASS frame=%0d n=%0d rotation=%0d cycles=%0d",frame,n,enable,cycles);
    end
    repeat(3)@(negedge clk);
    if(pe_groups*32!=total_out)$fatal(1,"missing PE groups");
    $display("DUAL_ROTATING_FRONTEND_PASS frames=%0d pe_groups=%0d",frames,pe_groups);$finish;
  end
  initial begin #100000000;$fatal(1,"integration watchdog");end
endmodule
