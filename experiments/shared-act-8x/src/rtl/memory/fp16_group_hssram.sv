module hssram_64xw_1rw #(
  parameter integer WIDTH = 64
) (
  input  logic             clk,
  input  logic             en_i,
  input  logic             we_i,
  input  logic [5:0]       addr_i,
  input  logic [WIDTH-1:0] wdata_i,
  output logic [WIDTH-1:0] rdata_o
);

`ifdef TSMC_HSSRAM
  generate
    if (WIDTH == 32) begin : gen_32
      TEM5N28HPCPLVTA64X32M4SWSO u_sram (
        .SLP  (1'b0),
        .SD   (1'b0),
        .A    (addr_i),
        .D    (wdata_i),
        .BWEB (we_i ? {32{1'b0}} : {32{1'b1}}),
        .WEB  (~we_i),
        .CEB  (~en_i),
        .CLK  (clk),
        .Q    (rdata_o)
      );
    end else if (WIDTH == 64) begin : gen_64
      TEM5N28HPCPLVTA64X64M4SWSO u_sram (
        .SLP  (1'b0),
        .SD   (1'b0),
        .A    (addr_i),
        .D    (wdata_i),
        .BWEB (we_i ? {64{1'b0}} : {64{1'b1}}),
        .WEB  (~we_i),
        .CEB  (~en_i),
        .CLK  (clk),
        .Q    (rdata_o)
      );
    end
  endgenerate
`else
  logic [WIDTH-1:0] mem [0:63];

  always_ff @(posedge clk) begin
    if (en_i) begin
      if (we_i)
        mem[addr_i] <= wdata_i;
      else
        rdata_o <= mem[addr_i];
    end
  end
`endif
endmodule

// One replay bank.  The physical packing is deliberately restricted to the
// supported paper configurations so synthesis cannot silently infer flip-flops:
//
//   8x8:   {8 FP4 weights,  8 FP16 activations} = 160 bits
//          2 x 64-bit macros + 1 x 32-bit macro
//   16x16: {16 FP4 weights, 16 FP16 activations} = 320 bits
//          5 x 64-bit macros
//   16x32: {two 64-bit weight streams, shared 256-bit FP16 activation}
//          4 x 64-bit activation + 2 x 64-bit weight macros
module fp16_group_sram_bank #(
  parameter integer ROWS = 8,
  parameter integer COLS = 8
) (
  input  logic                       clk,
  input  logic                       en_i,
  input  logic                       we_i,
  input  logic [4:0]                 addr_i,
  input  logic [ROWS*16+COLS*4-1:0]  wdata_i,
  output logic [ROWS*16+COLS*4-1:0]  rdata_o
);
  localparam integer PAYLOAD_W = ROWS*16 + COLS*4;
  logic [5:0]  macro_addr;

  assign macro_addr = {1'b0, addr_i};

  initial begin
    if (!(((ROWS == 8) && (COLS == 8))
          || ((ROWS == 16) && ((COLS == 16) || (COLS == 32) || (COLS == 128)))))
      $error("physical replay bank supports 8x8, 16x16, or shared 16x32/16x128 payloads");
  end

  generate
    if (PAYLOAD_W == 160) begin : gen_payload_160
      logic [63:0] word0_q;
      logic [63:0] word1_q;
      logic [31:0] word2_q;

      assign rdata_o = {word2_q, word1_q, word0_q};

      hssram_64xw_1rw #(.WIDTH(64)) u_word0 (
        .clk(clk), .en_i(en_i), .we_i(we_i), .addr_i(macro_addr),
        .wdata_i(wdata_i[63:0]), .rdata_o(word0_q)
      );
      hssram_64xw_1rw #(.WIDTH(64)) u_word1 (
        .clk(clk), .en_i(en_i), .we_i(we_i), .addr_i(macro_addr),
        .wdata_i(wdata_i[127:64]), .rdata_o(word1_q)
      );
      hssram_64xw_1rw #(.WIDTH(32)) u_word2 (
        .clk(clk), .en_i(en_i), .we_i(we_i), .addr_i(macro_addr),
        .wdata_i(wdata_i[159:128]), .rdata_o(word2_q)
      );
    end else if (PAYLOAD_W == 320) begin : gen_payload_320
      for (genvar word = 0; word < 5; word = word + 1) begin : gen_words
        hssram_64xw_1rw #(.WIDTH(64)) u_word (
          .clk     (clk),
          .en_i    (en_i),
          .we_i    (we_i),
          .addr_i  (macro_addr),
          .wdata_i (wdata_i[word*64 +: 64]),
          .rdata_o (rdata_o[word*64 +: 64])
        );
      end
    end else if (PAYLOAD_W == 384) begin : gen_payload_384
      // Words 0--3 are shared activations. Words 4 and 5 are tile-private weights.
      for (genvar word = 0; word < 6; word = word + 1) begin : gen_words
        hssram_64xw_1rw #(.WIDTH(64)) u_word (
          .clk     (clk),
          .en_i    (en_i),
          .we_i    (we_i),
          .addr_i  (macro_addr),
          .wdata_i (wdata_i[word*64 +: 64]),
          .rdata_o (rdata_o[word*64 +: 64])
        );
      end
    end else if (PAYLOAD_W == 768) begin : gen_payload_768
      // Words 0--3 are shared activations. Words 4--11 are each private to a tile.
      for (genvar word = 0; word < 12; word = word + 1) begin : gen_words
        hssram_64xw_1rw #(.WIDTH(64)) u_word (
          .clk     (clk),
          .en_i    (en_i),
          .we_i    (we_i),
          .addr_i  (macro_addr),
          .wdata_i (wdata_i[word*64 +: 64]),
          .rdata_o (rdata_o[word*64 +: 64])
        );
      end
    end
  endgenerate
endmodule
