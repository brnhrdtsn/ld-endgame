// Test-only bit-level register/EDID model. Not an analog transmitter model.
`timescale 1ns/1ps
module adv7513_model(inout wire scl,sda,output wire irq_n);
 reg drive_sda=0;reg stretch=0,stuck_sda=0;
 assign sda=(drive_sda || stuck_sda)?1'b0:1'bz;
 assign scl=stretch?1'b0:1'bz;
 reg hpd=0,monitor=1,pll_ok=1,edid_ready=1,corrupt_readback=0;
 reg [7:0] corrupt_address=8'h16;
 reg [7:0] registers[0:255],edid[0:255];
 reg [7:0] interrupts=0;
 assign irq_n=!(|(interrupts & registers[8'h94] & 8'hc0));
 integer phase=0,next_phase=0,bits=0,received=0,nack_at=-1,starts=0,stops=0,reads=0,writes=0,master_nacks=0;
 reg ack_driven=0,ack_clock=0,accept_byte=0;
 reg [7:0] shift=0,tx=0,pointer=0;
 reg [6:0] device=0;
 // phases: 0 idle, 1 address, 2 register offset, 3 write data,
 // 4 transmit read byte, 5 master terminal NACK.
 initial begin
  for(integer i=0;i<256;i++) registers[i]=0;
  $readmemh("edid.hex",edid);
 end
 always @(hpd) begin
  interrupts=interrupts|8'h80;
  if(!hpd) begin registers[8'h41]=8'h50;registers[8'h44]=8'h79;end
 end
 always @(monitor) interrupts=interrupts|8'h40;
 function automatic [7:0] reg_value(input [7:0] a);
  if(device==7'h3f) reg_value=edid[a];
  else case(a)
   8'h42:reg_value={1'b1,hpd,monitor,5'b10000};
   8'h96:reg_value=interrupts;
   8'h9e:reg_value=pll_ok?8'h10:0;
   default:reg_value=registers[a]^((corrupt_readback && a==corrupt_address)?8'h01:8'h00);
  endcase
 endfunction
 always @(negedge sda) if(scl===1'b1) begin
  starts++;phase=1;bits=0;shift=0;ack_driven=0;ack_clock=0;drive_sda=0;
 end
 always @(posedge sda) if(scl===1'b1) begin stops++;phase=0;drive_sda=0;end
 always @(posedge scl) begin
  if(phase>=1 && phase<=3) begin
   if(bits<8) begin
    shift={shift[6:0],sda};bits++;
    if(bits==8) begin
     received++;accept_byte=(received!=nack_at);
     case(phase)
      1:begin device=shift[7:1];accept_byte=accept_byte && (device==7'h39 || device==7'h3f);
        next_phase=shift[0]?4:2;if(shift[0])begin tx=reg_value(pointer);reads++;end end
      2:begin pointer=shift;next_phase=3;end
      3:begin
       next_phase=3;
       if(accept_byte && device==7'h39) begin
        writes++;
        if(pointer==8'h96) interrupts=interrupts & ~shift;
        else registers[pointer]=shift;
        if(pointer==8'hc4 && edid_ready && hpd) interrupts=interrupts|4;
       end
      end
     endcase
    end
   end else ack_clock=1;
  end else if(phase==4) bits++;
  else if(phase==5) begin
   if(sda!==1) $fatal(1,"Master must NACK final read byte");master_nacks++;next_phase=0;
  end
 end
 always @(negedge scl) begin
  #1;
  if(phase>=1 && phase<=3 && bits==8) begin
   if(!ack_driven) begin drive_sda=accept_byte;ack_driven=1;end
   else if(ack_clock) begin
    drive_sda=0;phase=accept_byte?next_phase:0;bits=0;ack_driven=0;ack_clock=0;
    if(phase==4) drive_sda=!tx[7];
   end
  end else if(phase==4) begin
   if(bits==8) begin drive_sda=0;phase=5;end
   else drive_sda=!tx[7-bits];
  end else if(phase==5 && next_phase==0) begin drive_sda=0;phase=0;end
 end
endmodule
