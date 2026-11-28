// Whole ticks covered by an 8-bit raw-clock qualifier. Saturating the
// quotient at 31 is exact here: the longest legal bit is 25 ticks.
// Split the restoring division so activation needs only a 5-bit comparison.
module pe256_qual_bound_v2(input clk, input [15:0] div, input [7:0] qual,
                           output reg [4:0] tick_limit);
    wire [8:0] d = div >= 255 ? 9'd256 : {1'b0,div[7:0]} + 9'd1;
    wire q4 = div < 15 && {4'b0,qual[7:4]} >= d;
    wire [7:0] r4 = q4 ? qual - {d[3:0],4'b0} : qual;
    wire q3 = div < 31 && {3'b0,r4[7:3]} >= d;
    wire [7:0] r3 = q3 ? r4 - {d[4:0],3'b0} : r4;
    reg [1:0] upper;
    reg [7:0] rem3;
    reg [8:0] divisor;
    always @(posedge clk) begin
        upper <= {q4,q3}; rem3 <= r3; divisor <= d;
    end
    wire q2 = {3'b0,rem3[7:2]} >= divisor;
    wire [7:0] r2 = q2 ? rem3 - {divisor[5:0],2'b0} : rem3;
    wire q1 = {2'b0,r2[7:1]} >= divisor;
    wire [7:0] r1 = q1 ? r2 - {divisor[6:0],1'b0} : r2;
    wire q0 = {1'b0,r1} >= divisor;
    // The second stage settles during ARM or the instruction refill after
    // atomic LOADCFG, before a pending SHIFT can activate.
    always @(posedge clk) tick_limit <= {upper,q2,q1,q0};
endmodule
