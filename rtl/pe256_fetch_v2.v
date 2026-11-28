// The SRAM holds Q on idle and writes. Track the tags alongside Q and the
// mandatory landing flop. Preserve one displaced instruction pair so the
// current PC and its sequential successor can both be served without a bubble.
module pe256_fetch_v2(
    input clk, input clear, input run, input [7:0] pc, code_top,
    output request, output [8:0] addr, input grant, input [31:0] landed,
    output valid, output [15:0] insn, input stage_cfg1, output [31:0] shadow1,
    input port_read, input advance, input [7:0] predicted_pc
);
    reg [31:0] saved_word;
    reg [6:0] saved_tag,q_tag,landed_tag;
    reg saved_valid,q_valid,landed_valid;
    wire [6:0] current_word=pc[7:1];
    wire [6:0] next_word=current_word+1'b1;
    wire landed_slot=landed_valid && landed_tag[0]==current_word[0];
    wire here=landed_valid && landed_tag==current_word;
    wire saved=!landed_slot && saved_valid && saved_tag==current_word;
    wire coming=q_valid && q_tag==current_word;
    wire next_available=(landed_valid && landed_tag==next_word) ||
                        ((!landed_valid || landed_tag[0]!=next_word[0]) && saved_valid && saved_tag==next_word) ||
                        (q_valid && q_tag==next_word);
    wire need_current=!(here || saved || coming);
    assign addr={2'b0,need_current ? current_word : next_word};
    assign request=run && {1'b0,current_word}<code_top &&
        (need_current || (current_word!=127 && {1'b0,next_word}<code_top && !next_available));
    reg [15:0] instruction;
    reg [7:0] instruction_pc;
    reg instruction_valid;
    assign valid=instruction_valid && instruction_pc==pc;
    assign insn=instruction;
    wire [7:0] lookup_pc=valid ? predicted_pc : pc;
    wire [6:0] lookup_word=lookup_pc[7:1];
    wire lookup_landed=landed_valid && landed_tag[0]==lookup_word[0];
    wire [31:0] lookup_data=lookup_landed ? landed : saved_word;
    wire lookup_hit=(landed_valid && landed_tag==lookup_word) ||
                    (!lookup_landed && saved_valid && saved_tag==lookup_word);
    always @(posedge clk) begin
        if(clear) begin instruction_valid<=0; instruction<=0; instruction_pc<=0; end
        else if(!valid || advance) begin
            instruction<=lookup_pc[0] ? lookup_data[31:16] : lookup_data[15:0];
            instruction_pc<=lookup_pc;
            instruction_valid<=lookup_hit;
        end
    end
    assign shadow1=saved_word;
    wire displaced=landed_valid && (!q_valid || q_tag!=landed_tag);
    wire keep_pair=displaced && (!saved_valid || here || (!saved && landed_tag==next_word));
    always @(posedge clk) begin
        if(clear) begin
            q_valid<=0;landed_valid<=0;saved_valid<=0;
            q_tag<=0;landed_tag<=0;saved_tag<=0;saved_word<=0;
        end else begin
            if(port_read) q_valid<=grant;
            if(grant) q_tag<=addr[6:0];
            landed_valid<=q_valid;
            landed_tag<=q_tag;
            if(stage_cfg1) begin
                saved_word<=landed;saved_valid<=0;
            end else if(keep_pair) begin
                saved_word<=landed;saved_tag<=landed_tag;saved_valid<=1;
            end
        end
    end
endmodule
