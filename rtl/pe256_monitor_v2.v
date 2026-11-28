// Work in the masked domain so transitions on ignored pins never cancel a
// candidate. The countdown counts raw clocks from the first new sample.
module pe256_monitor_v2(
    input clk, input clear, input loadcfg_done, input [7:0] pins, input [25:0] cfg,
    output event_now, output unresolved, output candidate
);
    wire [1:0] value = {pins[cfg[2:0]],pins[cfg[5:3]]} & cfg[11:10];
    reg [1:0] previous, target;
    reg [7:0] left;
    reg armed;
    wire [1:0] old_value = cfg[7:6] & cfg[11:10];
    wire [1:0] new_value = cfg[9:8] & cfg[11:10];
    wire start = !loadcfg_done && cfg[23:22] != 0 && value != previous &&
         ((value == new_value && (cfg[13] || previous == old_value)) ||
          (cfg[12] && value == old_value && previous == new_value));
    wire pair_holds = armed && target == value;
    assign event_now = (start && cfg[21:14] == 0) || (pair_holds && left == 1);
    assign candidate = (start && cfg[21:14]!=0) || unresolved;
    assign unresolved = pair_holds && left > 1;
    always @(posedge clk) begin
        previous <= value;
        if (clear) begin
            armed <= 0;
            left <= 0;
            target <= 0;
        end else if (start) begin
            target <= value;
            left <= cfg[21:14];
            armed <= cfg[21:14] != 0;
        end else if (pair_holds && left > 1) left <= left - 1'b1;
        else armed <= 0;
    end
endmodule
