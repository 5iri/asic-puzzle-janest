// Each directed link has its own two-entry queue. Simultaneous pop/push
// replaces the vacated tail, including when both entries were occupied.
module pe256_mail_link_v2(
    input clk, input clear, input push, input pop, input [7:0] value,
    output [7:0] head, output present, output accepted
);
    reg [7:0] first,second;
    reg [1:0] count;
    assign head=first;
    assign present=count!=0;
    wire take=pop && present && !clear;
    assign accepted=push && !clear && (count!=2 || take);
    always @(posedge clk) begin
        if(clear) begin count<=0;first<=0;second<=0;end
        else begin
            case ({accepted,take})
                2'b10: count<=count+1'b1;
                2'b01: count<=count-1'b1;
            endcase
            if(take && count==2) first<=second;
            if(accepted) begin
                if(count==0 || (count==1 && take)) first<=value;
                else second<=value;
            end
        end
    end
endmodule

module pe256_mailboxes_v2(
    input clk,input rst_n,input [1:0] flush,send,recv,
    input [5:0] sources,dests,input [15:0] values,
    input [1:0] hsend,hconsume,input [7:0] host_data,
    output [1:0] send_ok,recv_ok,mrx,host_err,mbv,
    output [15:0] read_values,mbox
);
    wire [3:0] channel_valid,channel_accept,channel_pop;
    wire [31:0] channel_heads;
    genvar s,d;
    generate for(s=0;s<2;s=s+1) begin: links
        for(d=0;d<2;d=d+1) begin: to_core
            if(s!=d) begin: connected
                wire clear=!rst_n || flush[s] || flush[d];
                wire pop=recv[d] && sources[d*3+:3]==s;
                pe256_mail_link_v2 queue(clk,clear,send[s] && dests[s*3+:3]==d,pop,
                    values[s*8+:8],channel_heads[(d*2+s)*8+:8],channel_valid[d*2+s],
                    channel_accept[s*2+d]);
                assign channel_pop[d*2+s]=pop && channel_valid[d*2+s] && !clear;
            end else begin: absent
                assign channel_heads[(d*2+s)*8+:8]=0;
                assign channel_valid[d*2+s]=0;
                assign channel_accept[s*2+d]=0;
                assign channel_pop[d*2+s]=0;
            end
        end
    end
    for(d=0;d<2;d=d+1) begin: host_links
        reg [7:0] hin,hout;
        reg hin_valid,hout_valid;
        wire clear=!rst_n || flush[d];
        wire from_host=recv[d] && sources[d*3+:3]==4 && hin_valid && !clear;
        wire to_host=send[d] && dests[d*3+:3]==4 && (!hout_valid || hconsume[d]) && !clear;
        wire host_push=hsend[d] && rst_n && (!hin_valid || from_host || flush[d]);
        assign host_err[d]=hsend[d] && !host_push;
        assign send_ok[d]=to_host || (|channel_accept[d*2+:2]);
        assign recv_ok[d]=from_host || (|channel_pop[d*2+:2]);
        assign mrx[d]=hin_valid || (|channel_valid[d*2+:2]);
        wire [15:0] heads=channel_heads[d*16+:16];
        wire [2:0] src=sources[d*3+:3];
        assign read_values[d*8+:8]=src==4 ? hin : src<2 ? heads >> {src[0],3'b0} : 8'd0;
        assign mbox[d*8+:8]=hout;
        assign mbv[d]=hout_valid;
        always @(posedge clk) begin
            if(!rst_n) begin hin_valid<=0; hout_valid<=0; hin<=0; hout<=0; end
            else if(flush[d]) begin
                hout_valid<=0; hout<=0;
                if(hsend[d]) begin hin<=host_data; hin_valid<=1; end
                else begin hin_valid<=0; hin<=0; end
            end
            else begin
                if(from_host) hin_valid<=0;
                if(hconsume[d]) hout_valid<=0;
                if(host_push) begin hin<=host_data; hin_valid<=1; end
                if(to_host) begin hout<=values[d*8+:8]; hout_valid<=1; end
            end
        end
    end endgenerate
endmodule
