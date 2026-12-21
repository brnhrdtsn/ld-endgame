// ASH1 analog/timing packetizer; single core clock, fixed 16KiB ownership blocks.
// Timing input is ready/valid. RF is unthrottled (8MSPS at 80MHz), buffered 64 samples.
// stream_end is a sticky request only AFTER the timing producer is quiescent/drained.
module analog_timed_packetizer #(parameter integer FLUSH_CYCLES=80000)(
 input wire clk,reset,enable,source_break,timing_fault,
 input wire [63:0] session,epoch,source_origin,
 input wire in_valid,in_good,in_last,input wire signed [17:0] in_sample,
 input wire timing_valid,input wire [447:0] timing_data,output wire timing_ready,
 input wire stream_end,
 output wire [63:0] out_word,output wire out_valid,input wire out_ready,
 output logic fault,output logic [3:0] fault_code,
 output logic ended,output wire drained,output wire [1:0] occupied
);
 audio_timed_packetizer #(.FLUSH_CYCLES(FLUSH_CYCLES)) shared_packetizer(
  .*,.source_efm(1'b0),.efm_valid(1'b0),.efm_dword(32'd0),.efm_ready(),.efm_end(1'b0));
endmodule

// One packet engine: legacy ASH1 samples or ESH1 EFM records.
// RUNTIME_MODE opts into source_efm, sampled during reset and held for the session.
// A live mode change quarantines output until reset, even when enable is low.
// Production CSR/CDC/session ownership remain the responsibility of the caller.
// ASH1 analog/timing packetizer; single core clock, fixed 16KiB ownership blocks.
// Timing input is ready/valid. RF is unthrottled (8MSPS at 80MHz), buffered 64 samples.
// stream_end is a sticky request only AFTER the timing producer is quiescent/drained.
module audio_timed_packetizer #(parameter integer FLUSH_CYCLES=80000,parameter bit EFM_MODE=0,RUNTIME_MODE=0)(
 input wire clk,reset,enable,source_break,timing_fault,
 input wire source_efm,
 input wire [63:0] session,epoch,source_origin,
 input wire in_valid,in_good,in_last,input wire signed [17:0] in_sample,
 input wire efm_valid,input wire [31:0] efm_dword,output wire efm_ready,input wire efm_end,
 input wire timing_valid,input wire [447:0] timing_data,output wire timing_ready,
 input wire stream_end,
 output wire [63:0] out_word,output wire out_valid,input wire out_ready,
 output logic fault,output logic [3:0] fault_code,
 output logic ended,output wire drained,output wire [1:0] occupied
);
 logic mode_latched,mode_fault;
 wire selected_efm=RUNTIME_MODE?mode_latched:EFM_MODE;
 wire mode_mismatch=RUNTIME_MODE&&(source_efm!=mode_latched);
 wire mode_bad=mode_fault||mode_mismatch;
 always_ff @(posedge clk)begin
  if(reset)begin mode_latched<=source_efm;mode_fault<=0;end
  else if(mode_mismatch)mode_fault<=1;
 end
 logic packet_fault;logic [3:0] packet_fault_code;
 assign fault=packet_fault||mode_bad;
 assign fault_code=mode_bad?4'd14:packet_fault_code;
 localparam IDLE=0,SAMPLES=1,TIMING=2;
 logic [1:0] state,ready;
 logic wb,rb;logic [11:0] used,bank_used[0:1],records,bank_records[0:1],bank_samples[0:1],samples;
 logic bank_last[0:1];logic [63:0] accepted,current_rf;
 logic [63:0] output_sequence,output_first_sample;
 // Synchronous 128x32 M20K sample/EFM-dword FIFO (1 M20K instead of 64x128 = 4 M20Ks).
 (* ramstyle="M20K, no_rw_check" *) logic [((RUNTIME_MODE||EFM_MODE)?32:17)-1:0] fifo[0:127];
 logic [((RUNTIME_MODE||EFM_MODE)?32:17)-1:0] fifo_q;
 logic [6:0] wp,rp;
 logic [7:0] dw_level;
 logic [6:0] rec_level,remaining;
 logic [1:0] efm_in_sub,efm_out_sub;
 logic [31:0] low;logic half;logic [2:0] event_word;
 logic rf_seen,rf_written,end_pending;logic [$clog2(FLUSH_CYCLES+1)-1:0] age;
 wire active=enable&&!fault&&!reset;
 wire bad_sample=in_sample < -18'sd27153 || in_sample > 18'sd27153;
 wire bad_coordinate=accepted==64'hffffffffffffffff || source_origin>64'hfffffffffffffffb || current_rf>64'hfffffffffffffffa&&!in_last;
 wire pop_dw=active&&state==SAMPLES;
 wire pop_rec=pop_dw&&(!selected_efm||efm_out_sub==2'd3);
 assign efm_ready=selected_efm&&active&&!rf_seen&&(dw_level<8'd128||pop_dw);
 wire push_dw=selected_efm ? efm_valid&&efm_ready : active&&in_valid&&!rf_seen&&!bad_sample&&!bad_coordinate&&(rec_level<7'd64||pop_rec);
 wire push_rec=selected_efm ? (push_dw&&efm_in_sub==2'd3) : push_dw;
 wire boundary=active&&state==IDLE&&!ready[wb]&&!ended;
 wire flush=used!=0&&(age>=FLUSH_CYCLES-1||used>2023);
 // Hold upstream timing_data stable across all 7 TIMING words, eliminating 448-FF event_data copy.
 assign timing_ready=active&&state==TIMING&&event_word==3'd6;
 logic mem_write;logic [11:0] mem_address;logic [63:0] mem_data;
 wire [6:0] chunk_limit=selected_efm?7'd8:7'd32;
 wire [6:0] chunk=rec_level>=chunk_limit?chunk_limit:rec_level;
 // All subrecords are complete before a bank is published.
 always_comb begin
  mem_write=0;mem_address={wb,11'(used)};mem_data=0;
  if(boundary&&!flush)begin
   if(timing_valid&&used<=2032)begin mem_write=1;mem_data={32'd56,16'd0,16'd2};end
   else if(!timing_valid&&rec_level!=0&&(rec_level>=chunk_limit||rf_seen||age>=FLUSH_CYCLES-1))begin
    mem_write=1;mem_data=selected_efm ? {21'd0,chunk,4'd0,16'd0,16'd5} : {23'd0,chunk,2'd0,16'd0,16'd1};
   end else if(!timing_valid&&rec_level==0&&(!selected_efm||efm_in_sub==2'd0)&&rf_seen&&!rf_written)begin mem_write=1;mem_data=64'd3;end
   else if(!timing_valid&&rec_level==0&&(!selected_efm||efm_in_sub==2'd0)&&rf_written&&end_pending)begin mem_write=1;mem_data=64'd4;end
  end else if(active&&state==SAMPLES)begin
   if(selected_efm)begin
    mem_write=efm_out_sub[0];
    mem_data={32'(fifo_q),low};
   end else begin
    mem_write=half||remaining==1;
    mem_data=half?{15'd0,17'(fifo_q),low}:{32'd0,15'd0,17'(fifo_q)};
   end
  end else if(active&&state==TIMING)begin
   mem_write=1;
   case(event_word)
    3'd0: mem_data=timing_data[63:0];
    3'd1: mem_data=timing_data[127:64];
    3'd2: mem_data=timing_data[191:128];
    3'd3: mem_data=timing_data[255:192];
    3'd4: mem_data=timing_data[319:256];
    3'd5: mem_data=timing_data[383:320];
    default: mem_data=timing_data[447:384];
   endcase
  end
 end
 (* ramstyle="M20K, no_rw_check" *) logic [63:0] memory[0:4095];
 logic [11:0] rd_address;logic [63:0] ram_q;
 wire [6:0] next_rp=rp+7'(pop_dw);
 always_ff @(posedge clk)begin
  if(mem_write)memory[mem_address]<=mem_data;
  ram_q<=memory[rd_address];
  if(push_dw)fifo[wp]<=selected_efm ? efm_dword : ((RUNTIME_MODE||EFM_MODE)?32:17)'({in_good,in_sample[15:0]});
  fifo_q<=fifo[next_rp];
 end
 logic [1:0] out_state;logic [11:0] out_index;logic [63:0] held;logic valid;
 wire slot=!valid||out_ready;
 assign out_word=held;assign out_valid=valid&&active;
 assign occupied=ready;assign drained=ended&&ready==0&&!valid&&out_state==0&&!fault;
 task automatic publish(input logic last);
  ready[wb]<=1;bank_used[wb]<=used;bank_records[wb]<=records;bank_samples[wb]<=samples;
  bank_last[wb]<=last;
  wb<=!wb;used<=0;records<=0;samples<=0;age<=0;
 endtask
 always_ff @(posedge clk)begin
  if(reset)begin
   state<=IDLE;ready<=0;wb<=0;rb<=0;used<=0;records<=0;samples<=0;output_sequence<=0;output_first_sample<=0;accepted<=0;current_rf<=source_origin+64'd4;
   wp<=0;rp<=0;dw_level<=0;rec_level<=0;efm_in_sub<=0;efm_out_sub<=0;remaining<=0;low<=0;half<=0;event_word<=0;
   rf_seen<=0;rf_written<=0;end_pending<=0;age<=0;ended<=0;packet_fault<=0;packet_fault_code<=0;
   out_state<=0;out_index<=0;held<=0;valid<=0;rd_address<=0;
   for(integer n=0;n<2;n++)begin bank_used[n]<=0;bank_records[n]<=0;bank_samples[n]<=0;bank_last[n]<=0;end
  end else if(active)begin
   if(source_break||timing_fault||(!selected_efm&&((in_last&&!in_valid)||(in_valid&&rf_seen)))||(selected_efm&&efm_valid&&rf_seen)||(ended&&timing_valid)||(stream_end&&!rf_seen)||((state==TIMING)&&!timing_valid))begin packet_fault<=1;packet_fault_code<=12;end
   else if(!selected_efm&&in_valid&&bad_sample)begin packet_fault<=1;packet_fault_code<=9;end
   else if((!selected_efm&&in_valid&&bad_coordinate)||(selected_efm&&push_rec&&accepted==64'hffffffffffffffff))begin packet_fault<=1;packet_fault_code<=11;end
   else if(!selected_efm&&in_valid&&!push_dw)begin packet_fault<=1;packet_fault_code<=8;end
   if(stream_end)end_pending<=1;
   if(selected_efm&&efm_end)rf_seen<=1;
   if(push_dw)begin
    wp<=wp+1'b1;
    if(selected_efm)efm_in_sub<=efm_in_sub+2'd1;
   end
   if(push_rec)begin
    accepted<=accepted+1'b1;
    if(!selected_efm)begin current_rf<=current_rf+64'd5;if(in_last)rf_seen<=1;end
   end
   if(pop_dw)rp<=rp+1'b1;
   if(pop_rec)samples<=samples+1'b1;
   case({push_dw,pop_dw})2'b10:dw_level<=dw_level+1'b1;2'b01:dw_level<=dw_level-1'b1;default:;endcase
   case({push_rec,pop_rec})2'b10:rec_level<=rec_level+1'b1;2'b01:rec_level<=rec_level-1'b1;default:;endcase
   if((used!=0||rec_level!=0)&&age<FLUSH_CYCLES)age<=age+1'b1;
   if(boundary)begin
    if(flush)publish(0);
    else if(timing_valid)begin
     if(used>2032)publish(0);
     else begin event_word<=0;state<=TIMING;used<=used+1'b1;records<=records+1'b1;end
    end else if(rec_level!=0&&(rec_level>=chunk_limit||rf_seen||age>=FLUSH_CYCLES-1))begin
     remaining<=chunk;half<=0;efm_out_sub<=0;state<=SAMPLES;used<=used+1'b1;records<=records+1'b1;
    end else if(rec_level==0&&(!selected_efm||efm_in_sub==2'd0)&&rf_seen&&!rf_written)begin used<=used+1'b1;records<=records+1'b1;rf_written<=1;end
    else if(rec_level==0&&(!selected_efm||efm_in_sub==2'd0)&&rf_written&&end_pending)begin
     // Include the terminal word written on this edge in the published length.
     publish(1);bank_used[wb]<=used+1'b1;bank_records[wb]<=records+1'b1;ended<=1;
    end
   end
   if(state==SAMPLES)begin
    if(selected_efm)begin
     efm_out_sub<=efm_out_sub+2'd1;
     if(!efm_out_sub[0])low<=32'(fifo_q);
    end else begin
     half<=!half;low<={15'd0,17'(fifo_q)};
    end
    if(pop_rec)remaining<=remaining-1'b1;
    if(mem_write)used<=used+1'b1;
    if(remaining==1&&pop_rec)begin state<=IDLE;half<=0;efm_out_sub<=0;end
   end
   if(state==TIMING)begin
    used<=used+1'b1;event_word<=event_word+1'b1;
    if(event_word==6)state<=IDLE;
   end
   if(valid&&out_ready)valid<=0;
   case(out_state)
    0:if(ready[rb]&&slot)begin out_index<=0;out_state<=1;end
    1:if(slot)begin
     if(out_index<8)begin
      valid<=1;
      case(out_index)
       0:held<={14'd0,bank_last[rb],output_sequence==0,16'd1,(selected_efm?32'h31485345:32'h31485341)};
       1:held<=session;2:held<=output_sequence;3:held<=epoch;4:held<=output_first_sample;5:held<=source_origin;
       6:held<={(selected_efm?32'h00010002:32'h00010001),17'd0,bank_used[rb],3'd0};
       7:begin
        held<={20'd0,bank_samples[rb],20'd0,bank_records[rb]};
        // Banks drain in publication order. This header slot is issued once,
        // even when the output subsequently stalls with word 7 held.
        output_sequence<=output_sequence+1'b1;
        output_first_sample<=output_first_sample+64'(bank_samples[rb]);
       end
      endcase
      out_index<=out_index+1'b1;
     end else if(out_index-8>=bank_used[rb])begin
      held<=0;valid<=1;
      if(out_index==2047)begin ready[rb]<=0;rb<=!rb;out_state<=0;end else out_index<=out_index+1'b1;
     end else begin rd_address<={rb,11'(out_index-8)};out_state<=2;end
    end
    2:out_state<=3;
    3:begin held<=ram_q;valid<=1;
     if(out_index==2047)begin ready[rb]<=0;rb<=!rb;out_state<=0;end
     else begin out_index<=out_index+1'b1;out_state<=1;end
    end
   endcase
  end
 end
endmodule
