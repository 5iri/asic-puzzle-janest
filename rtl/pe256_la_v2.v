// Five physical FIFO entries: four normal records plus room for a trigger
// at any occupancy. A stop tag follows the final record through the writer.
module pe256_la_v2(
    input clk,input rst_n,input ena,input hvalid,input [4:0] hcmd,
    input [8:0] haddr,input [31:0] hdata,input [7:0] pins,
    input [3:0] core_live,input [7:0] marks,input core_attn,
    output reg hdone,output reg [31:0] hresult,output reg error,output reg triggered,
    output reg cmd_rejected
);
    reg [21:0] cfg0;
    reg [31:0] cfg1;
    reg [8:0] post;
    reg running,capturing,wrapped,overflow,delta_sent,stop_next,trig_seen;
    reg [8:0] ptr,trigger_ptr,post_left;
    reg [7:0] lost;
    reg [14:0] elapsed;
    reg [15:0] prescaler;
    reg [13:0] previous;
    reg [2:0] front,back,count;
    reg [33:0] fifo[0:4];
    reg [1:0] read_pipe;
    wire [1:0] mark=marks >> {cfg0[21:20],1'b0};
    wire [13:0] sample={mark,core_live,pins};
    wire [15:0] probe={1'b0,triggered,sample};
    wire condition=cfg0[19:18]==0 ? 1'b1 : cfg0[19:18]==1 ?
        ((probe & cfg1[15:0])==(cfg1[31:16] & cfg1[15:0])) :
        cfg0[19:18]==2 ? core_attn : mark!=previous[13:12];
    wire periodic=cfg0[1:0]==1;
    wire fire=!trig_seen && condition;
    wire record=capturing && (periodic ? prescaler==0 : (sample!=previous || fire));
    wire gap=capturing && !periodic && elapsed==15'h7ffe && !record;
    wire [33:0] first=fifo[front];
    wire write=running && count!=0 && ena && !(hvalid && hcmd==8);
    wire write_delta=!periodic && !delta_sent;
    wire pop=write && (!write_delta || first[33]);
    wire accept=(record || gap) && (count<4 || (count==4 && pop) || (record && fire && count<5));
    wire final_record=(fire && post==0) || (trig_seen && post_left==1);
    wire [15:0] out_word=write_delta ? {1'b1,first[30:16]} : first[15:0];
    wire host_read=hvalid && hcmd==3 && !running && ena;
    wire [15:0] landed;
    pe256_sram_512x16 ram(.clk(clk),.we(write),.re(host_read),
       .addr(write ? ptr : haddr),.din(out_word),.landed(landed));
    wire [31:0] status={10'b0,overflow,wrapped,triggered,running,trigger_ptr,ptr};
    genvar slot;
    generate for (slot=0;slot<5;slot=slot+1) begin: fifo_slots
        always @(posedge clk) begin
            if(!rst_n) fifo[slot]<=0;
            else if(running && ena && !(hvalid && hcmd==8) && accept && back==slot)
                fifo[slot]<={gap,record && final_record,record && fire,
                    elapsed==15'h7fff ? elapsed : elapsed+15'd1,1'b0,trig_seen || fire,sample};
        end
    end endgenerate
    always @(posedge clk) begin
        if(!rst_n) begin
            cfg0<=0;cfg1<=0;post<=0;running<=0;capturing<=0;triggered<=0;trig_seen<=0;
            ptr<=0;trigger_ptr<=0;post_left<=0;wrapped<=0;overflow<=0;lost<=0;count<=0;
            front<=0;back<=0;delta_sent<=0;stop_next<=0;error<=0;hdone<=0;cmd_rejected<=0;
            hresult<=0;read_pipe<=0;previous<=0;elapsed<=0;prescaler<=0;
        end else begin
            hdone<=hvalid && !host_read;
            cmd_rejected<=hvalid && hcmd==3 && running;
            read_pipe<={read_pipe[0],host_read};
            if(read_pipe[1]) begin hresult<={16'd0,landed};hdone<=1;end
            if(running && ena && !(hvalid && hcmd==8)) begin
                if (!periodic || prescaler==0) previous<=sample;
                if(prescaler==0) prescaler<=cfg0[17:2]; else prescaler<=prescaler-1'b1;
                if(elapsed!=15'h7fff) elapsed<=elapsed+1'b1;
                case ({accept,pop})
                    2'b10:count<=count+1'b1;
                    2'b01:count<=count-1'b1;
                endcase
                if(accept) begin
                    back<=back==4 ? 0 : back+1'b1;
                    elapsed<=0;
                    if(record) begin
                        if(fire) begin trig_seen<=1;post_left<=post;end
                        else if(trig_seen) post_left<=post_left-1'b1;
                        if(final_record) capturing<=0;
                    end
                end else if(record || gap) begin
                    overflow<=1;if(lost!=255) lost<=lost+1'b1;
                end
                if(write) begin
                    ptr<=ptr+1'b1;if(ptr==511) wrapped<=1;
                    if(pop) begin
                        front<=front==4 ? 0 : front+1'b1;
                        if(!first[33] && first[31]) begin trigger_ptr<=ptr; triggered<=1; end
                        if(first[32]) stop_next<=1;
                        delta_sent<=0;
                    end else delta_sent<=1;
                end
                if(stop_next) begin running<=0;stop_next<=0;end
            end
            if(!ena || (hvalid && hcmd==8)) begin
                running<=0;capturing<=0;count<=0;delta_sent<=0;stop_next<=0;
            end
            if(hvalid) case(hcmd)
                3:if(running) error<=1;
                4:if(running) error<=1;
                  else case(haddr[3:0])
                    0:if(|hdata[31:22] || hdata[1:0]==3 || (hdata[1:0]==1 && hdata[17:2]==0)) error<=1;
                      else cfg0<=hdata[21:0];
                    1:cfg1<=hdata;
                    2:if(|hdata[31:9]) error<=1;else post<=hdata[8:0];
                    default:error<=1;
                  endcase
                5:case(haddr[3:0])
                    0:hresult<={10'd0,cfg0};1:hresult<=cfg1;2:hresult<={23'd0,post};
                    6:hresult<=status;7:hresult<={24'd0,lost};default:error<=1;
                  endcase
                7:if(running || cfg0[1:0]==0 || !ena) error<=1;
                  else begin
                    ptr<=0;trigger_ptr<=0;wrapped<=0;overflow<=0;lost<=0;front<=0;back<=0;
                    triggered<=0;trig_seen<=0;capturing<=1;running<=1;count<=0;elapsed<=0;delta_sent<=0;
                    stop_next<=0;prescaler<=0;previous<=sample;
                  end
                8: ;
                11:hresult<=status;
                12:error<=0;
                default:error<=1;
            endcase
        end
    end
endmodule
