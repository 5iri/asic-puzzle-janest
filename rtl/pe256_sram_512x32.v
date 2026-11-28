// The read port holds its last value across writes and idle cycles.
// A second register isolates the macro's clock-to-Q from all consumers.
module pe256_sram_512x32 (
    input clk,
    input we,
    input re,
    input [8:0] addr,
    input [31:0] din,
    output reg [31:0] landed
);
`ifdef USE_IHP_SRAM_MACRO
    wire [31:0] q;
    RM_IHPSG13_1P_512x32_c2_bm_bist macro (
        .A_CLK(clk), .A_MEN(we | re), .A_WEN(we), .A_REN(re & ~we),
        .A_ADDR(addr), .A_DIN(din), .A_DOUT(q), .A_BM(32'hffffffff),
        .A_DLY(1'b1), .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0),
        .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(9'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0)
    );
`else
    reg [31:0] words [0:511];
    reg [31:0] q;
    always @(posedge clk) begin
        if (we)
            words[addr] <= din;
        else if (re)
            q <= words[addr];
    end
`endif
    always @(posedge clk)
        landed <= q;
endmodule
