// CRC-16/CCITT-FALSE. Each word is serialized from bit 31 down to bit 0.
module pe256_walker_v2(
    input clk, input clear, input start, input [15:0] expected,
    input [7:0] code_top, output [2:0] config_index, input [31:0] cfg_word,
    output request, output [8:0] addr, input grant, input [31:0] landed,
    output walking, output done, output match
);
    localparam IDLE=0, READ=1, LAND=2, TAKE=3, SHIFT=4, CONFIG=5;
    reg [2:0] state, cfg_index;
    reg [7:0] word_index;
    reg [4:0] bit_no;
    reg [15:0] crc, reference;
    reg [31:0] shift_word;
    wire [15:0] after_bit = {crc[14:0],1'b0} ^ ({16{crc[15] ^ shift_word[31]}} & 16'h1021);
    assign walking = state != IDLE;
    assign request = state == READ;
    assign addr = {1'b0,word_index};
    assign config_index = cfg_index - 1'b1;
    assign done = state == SHIFT && bit_no == 31 && cfg_index == 6;
    assign match = reference == after_bit;
    always @(posedge clk) begin
        if (clear) begin
            state <= IDLE;
            cfg_index <= 0;
            word_index <= 0;
            bit_no <= 0;
            crc <= 16'hffff;
            reference <= 0;
            shift_word <= 0;
        end
        else case (state)
            IDLE: if (start) begin
                crc <= 16'hffff; reference <= expected; word_index <= 0; cfg_index <= 0; state <= READ;
            end
            READ: if (grant) state <= LAND;
            LAND: state <= TAKE;
            TAKE: begin shift_word <= landed; bit_no <= 0; state <= SHIFT; end
            CONFIG: begin
                shift_word <= cfg_word;
                bit_no <= 0; state <= SHIFT;
            end
            SHIFT: begin
                crc <= after_bit; shift_word <= {shift_word[30:0],1'b0}; bit_no <= bit_no+1'b1;
                if (bit_no == 31) begin
                    if (done) state <= IDLE;
                    else if (cfg_index != 0 || word_index+1'b1 == code_top) begin
                        cfg_index <= cfg_index+1'b1; state <= CONFIG;
                    end else begin word_index <= word_index+1'b1; state <= READ; end
                end
            end
            default: state <= IDLE;
        endcase
    end
endmodule
