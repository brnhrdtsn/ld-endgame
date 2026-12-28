// Bounded EDID profile: base block + exactly one CTA v3+ extension.
// Require digital input, valid checksums/header, HDMI VSDB and VIC4 SVD (or VIC 2/3/6/7 / base HDMI in DIRECT_480).
// DTD-only and multi-extension displays are reported unsupported, not guessed.
module edid_480p_check #(parameter integer AUDIO_RATE_HZ=48000, parameter bit DIRECT_480=1'b0, parameter bit PAL_MODE=1'b0)(
 input logic clk,reset,start,byte_valid,input logic [7:0] byte_data,
 output logic busy,done,valid_edid,supported,audio_supported
);
 // synthesis translate_off
 initial if(AUDIO_RATE_HZ!=48000 && AUDIO_RATE_HZ!=44100)$fatal(1,"unsupported EDID audio rate");
 // synthesis translate_on
 logic [7:0] index,sum,cta_end;
 logic invalid,base_ok,mode_seen,hdmi_seen,oui_match;
 logic [4:0] remain,position,length;
 logic [2:0] tag;
 logic basic_audio,sad_seen,sad_pcm,sad_rate,audio_invalid;
 logic [1:0] sad_position;
 wire [7:0] checksum=sum+byte_data;
 wire mode_ok = (DIRECT_480 || PAL_MODE) ? (mode_seen || hdmi_seen) : mode_seen;
 always_ff @(posedge clk or posedge reset) begin
  if(reset) begin
   busy<=0;done<=0;valid_edid<=0;supported<=0;index<=0;sum<=0;cta_end<=0;
   invalid<=0;base_ok<=0;mode_seen<=0;hdmi_seen<=0;oui_match<=0;remain<=0;position<=0;length<=0;tag<=0;
   audio_supported<=0;basic_audio<=0;sad_seen<=0;sad_pcm<=0;sad_rate<=0;audio_invalid<=0;sad_position<=0;
  end else begin
   done<=0;
   if(start) begin
    busy<=1;valid_edid<=0;supported<=0;index<=0;sum<=0;invalid<=0;base_ok<=0;
    mode_seen<=0;hdmi_seen<=0;cta_end<=0;remain<=0;position<=0;oui_match<=0;tag<=0;length<=0;
    audio_supported<=0;basic_audio<=0;sad_seen<=0;sad_pcm<=0;sad_rate<=0;audio_invalid<=0;sad_position<=0;
   end else if(busy && byte_valid) begin
    index<=index+1'b1;sum<=checksum;
    if(index<8 && byte_data!=((index==0 || index==7)?8'h00:8'hff)) invalid<=1;
    if(index==18 && byte_data!=1) invalid<=1;
    if(index==19 && (byte_data<3 || byte_data>4)) invalid<=1;
    if(index==20 && !byte_data[7]) invalid<=1;
    if(index==126 && byte_data==0) invalid<=1;
    if(index==127) begin base_ok<=checksum==0;sum<=0;end
    if(index==128 && byte_data!=2) invalid<=1;
    if(index==129 && byte_data<3) invalid<=1;
    if(index==130) begin
     cta_end<=byte_data;
     if(byte_data<4 || byte_data>127) invalid<=1;
    end
    if(index==131) basic_audio<=byte_data[6];
    if(index>=132 && {1'b0,index}<(9'd128+{1'b0,cta_end})) begin
     if(remain==0) begin
      tag<=byte_data[7:5];remain<=byte_data[4:0];length<=byte_data[4:0];position<=0;oui_match<=1;
      sad_position<=0;
      if(byte_data[7:5]==1 && !((32'h49249248 >> byte_data[4:0]) & 32'd1)) audio_invalid<=1;
      if({1'b0,index}+9'd1+{4'b0,byte_data[4:0]}>(9'd128+{1'b0,cta_end})) invalid<=1;
     end else begin
      remain<=remain-1'b1;position<=position+1'b1;
      if(tag==2 && (DIRECT_480 ? (PAL_MODE ? (byte_data[6:0]==7'd17 || byte_data[6:0]==7'd18 || byte_data[6:0]==7'd21 || byte_data[6:0]==7'd22)
                                           : (byte_data[6:0]==7'd2  || byte_data[6:0]==7'd3  || byte_data[6:0]==7'd6  || byte_data[6:0]==7'd7))
                               : (PAL_MODE ? (byte_data[6:0]==7'd19) : (byte_data[6:0]==7'd4)))) mode_seen<=1;
      if(tag==1) begin
       if(sad_position==0) sad_pcm<=byte_data[6:3]==1 && byte_data[2:0]>=1;
       if(sad_position==1) sad_rate<=(byte_data[1] || byte_data[2]);
       if(sad_position==2 && sad_pcm && sad_rate && byte_data[0]) sad_seen<=1;
       sad_position<=sad_position==2 ? 2'd0 : sad_position+1'b1;
      end
      if(tag==3) begin
       if(position==0 && byte_data!=8'h03) oui_match<=0;
       if(position==1 && byte_data!=8'h0c) oui_match<=0;
       if(position==2 && byte_data==0 && oui_match && length>=5) hdmi_seen<=1;
      end
     end
    end
    if(index==255) begin
     busy<=0;done<=1;valid_edid<=!invalid && base_ok && checksum==0 && remain==0;
     supported<=!invalid && base_ok && checksum==0 && remain==0 && mode_ok && hdmi_seen;
     audio_supported<=!invalid && !audio_invalid && base_ok && checksum==0 && remain==0 &&
                       mode_ok && hdmi_seen && (basic_audio || sad_seen);
    end
   end
  end
 end
endmodule
