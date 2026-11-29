module dual_fht_fp16_to_q24(input logic[15:0] fp16_i,
  output logic signed[40:0] q24_o, output logic special_o);
  logic[39:0] mag;
  always_comb begin
    special_o=(fp16_i[14:10]==31);
    if(special_o)mag={11'h7ff,29'b0};
    else if(fp16_i[14:10]==0)mag={30'b0,fp16_i[9:0]};
    else mag={29'b0,1'b1,fp16_i[9:0]} << (fp16_i[14:10]-1);
    q24_o=fp16_i[15] ? -$signed({1'b0,mag}) : $signed({1'b0,mag});
  end
endmodule

// Single RTNE conversion after exact butterfly sums. Even log2(N): exact
// power-of-two normalization. Odd log2(N): round(2^48/sqrt(2)) coefficient.
// Overflow -> Inf and status; caller must not silently claim no overflow.
module dual_fht_q24_to_fp16 #(parameter integer WIDTH=53)(
  input logic signed[WIDTH-1:0] value_i,
  input logic[4:0] log2_n_i,
  output logic[15:0] fp16_o,output logic overflow_o);
  localparam integer W=WIDTH+49;
  logic signed[W-1:0] expanded;
  logic [W-1:0] mag,kept,lost,half,rounded;
  logic sign;
  integer e,msb,shift,j,scale;
  always_comb begin
    expanded={{49{value_i[WIDTH-1]}},value_i};
    scale=-24-(log2_n_i>>1);
    if(log2_n_i[0])begin
      expanded=$signed(value_i)*49'sd199032864766430;scale=scale-48;
    end
    sign=expanded[W-1];mag=sign ? -expanded : expanded;
    msb=0;for(j=0;j<W;j=j+1)if(mag[j])msb=j;
    e=msb+scale;shift=0;kept=0;lost=0;half=0;rounded=0;
    fp16_o=0;overflow_o=0;
    if(mag!=0)begin
      shift=(e < -14) ? -(scale+24) : msb-10;
      if(shift>0 && shift<W)begin
        kept=mag>>shift;lost=mag-((mag>>shift)<<shift);
        half={{(W-1){1'b0}},1'b1}<<(shift-1);
        rounded=kept+((lost>half)||((lost==half)&&kept[0]));
      end else if(shift>=W)rounded=0;
      else rounded=mag<<(-shift);
      if(e < -14)begin
        if(rounded>=1024)fp16_o={sign,5'd1,10'd0};
        else if(rounded!=0)fp16_o={sign,5'd0,rounded[9:0]};
      end else begin
        if(rounded>=2048)begin rounded=rounded>>1;e=e+1;end
        if(e>15)begin fp16_o={sign,5'd31,10'd0};overflow_o=1;end
        else begin fp16_o[15]=sign;fp16_o[14:10]=e+15;fp16_o[9:0]=rounded[9:0];end
      end
    end
  end
endmodule
