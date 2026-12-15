// RF common FIR + shared video timing -> coherent DMA endpoint. Three domains.
// Board generation/pin binding is separate; keep the existing installed path unchanged.
// Endpoint state survives warm reset. Cold reset requires external AXI isolation.
module analog_rf_timed_hps_writer #(parameter bit PROBE_ENABLE=0,parameter bit EFM_MODE=0,RUNTIME_MODE=0)(
 input wire [258:0] probe_snapshot,output wire [63:0] probe_cycles,
 output wire [63:0] observer_epoch,output wire observer_active,observer_reset,
 input wire fast_clk,clk,core_clk,pixel_clk,reset,bridge_reset,warm_request_n,replay_ack_n,
 output logic warm_ack_n,output wire replay_request_n,
 input wire rf_valid,rf_good,rf_last,rf_break,input wire [9:0] rf_sample,
 // video_done is a core-domain, epoch-qualified pipeline drain indication.
 input wire video_done,edge_valid,edge_good,edge_locked,input wire [63:0] edge_rf,input wire [7:0] edge_phase,
 input wire field_valid,field_good,input wire [63:0] field_rf,
 input wire signal_lost,display_idle,display_start,hdmi_de,display_parity,input wire [63:0] display_rf,
 input wire [5:0] csr_address,input wire csr_read,csr_write,
 input wire [31:0] csr_writedata,input wire [3:0] csr_byteenable,
 output wire [31:0] csr_readdata,output wire csr_waitrequest,
 output wire fault,quiesced,front_ready,output wire [3:0] fault_code,
 output wire [31:0] awaddr,output wire [7:0] awlen,output wire [2:0] awsize,
 output wire [1:0] awburst,output wire [4:0] awid,
 output wire [3:0] awcache,awqos,output wire [2:0] awprot,
 output wire awlock,output wire [7:0] awuser,wuser,
 output wire awvalid,input wire awready,
 output wire [255:0] wdata,output wire [31:0] wstrb,
 output wire wlast,wvalid,input wire wready,
 input wire [4:0] bid,input wire [1:0] bresp,input wire bvalid,output wire bready
);
 wire start_accepted,writer_running,ep_fault,ep_quiesced,ep_wait;wire [3:0] ep_code;wire [31:0] ep_data;
 logic [1:0] flush_state;wire flush=flush_state==1;
 wire core_flush,pixel_flush,bus_flush;
 reset_sync core_release(.clk(core_clk),.async_reset(reset||flush),.reset(core_flush));
 reset_sync pixel_release(.clk(pixel_clk),.async_reset(reset||flush),.reset(pixel_flush));
 reset_sync bus_release(.clk,.async_reset(reset||flush),.reset(bus_flush));
 (* async_reg="true",altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] core_ack,pixel_ack,warm_sync,core_active_sync,pixel_active_sync,front_fault_sync,finished_sync,empty_sync,closed_sync,drained_sync;
 (* async_reg="true",altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] core_run_sync,pixel_run_sync;
 logic run_request,core_active,pixel_active;
 wire front_fault,front_finished,front_empty,stream_core_fault,stream_bus_fault,timing_closed,core_drained;
 logic [63:0] session_stage,epoch_stage,origin_stage,session,epoch,origin;
 // Preserve CE-held bundle boundaries for physical CDC analysis.
 (* preserve *) logic [63:0] core_session,core_origin;
 // Active epoch changes only on accepted START under the coordinated flush.
 // Two free-running stages settle before reset release/positive READY; the
 // handshake (not individual-bit synchronizers alone) guarantees bus coherence.
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [63:0] epoch_meta,core_epoch,pixel_meta,pixel_synced;
 (* preserve *) logic [63:0] pixel_epoch;
 always_ff @(posedge core_clk)begin epoch_meta<=epoch;core_epoch<=epoch_meta;end
 logic closed_registered,drained_registered;
 (* preserve *) logic front_fault_registered,front_finished_registered,front_empty_registered;
 always_ff @(posedge core_clk or posedge core_flush)begin
  if(core_flush)begin
   closed_registered<=0;drained_registered<=0;
   front_fault_registered<=0;front_finished_registered<=0;front_empty_registered<=0;
  end else begin
   closed_registered<=timing_closed;drained_registered<=core_drained;
   front_fault_registered<=front_fault;front_finished_registered<=front_finished;front_empty_registered<=front_empty;
  end
 end
 logic metadata_fault,ever_started;
 logic mode_stage,mode_active;
 (* async_reg="true",preserve,altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic mode_meta,mode_sync;
 always_ff @(posedge core_clk)begin mode_meta<=mode_active;mode_sync<=mode_meta;end
 wire core_mode=RUNTIME_MODE?mode_sync:EFM_MODE;
 // A stopped core can acknowledge async reset before the mode synchronizer runs.
 // Keep sources/packetizer reset after release, then acknowledge readiness to bus.
 logic [2:0] mode_settle;
 always_ff @(posedge core_clk or posedge core_flush)begin
  if(core_flush)mode_settle<=0;else mode_settle<={mode_settle[1:0],1'b1};
 end
 wire mode_ready=!RUNTIME_MODE||mode_settle[2];
 wire source_flush=core_flush||(RUNTIME_MODE&&!mode_ready);
 (* async_reg="true",altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] mode_ready_sync;
 always_ff @(posedge clk or posedge reset)begin
  if(reset)mode_ready_sync<=0;else mode_ready_sync<={mode_ready_sync[0],mode_ready};
 end
 always_ff @(posedge core_clk)if(core_flush)begin core_session<=session;core_origin<=origin;end
 // Separate the synchronizer from the CE-held FIFO payload boundary.
 always_ff @(posedge pixel_clk)begin
  pixel_meta<=epoch;pixel_synced<=pixel_meta;
  if(!pixel_active)pixel_epoch<=pixel_synced;
 end
 always_ff @(posedge core_clk or posedge core_flush)begin
  if(core_flush)begin core_run_sync<=0;core_active<=0;end
  else begin core_run_sync<={core_run_sync[0],run_request};core_active<=core_run_sync[1];end
 end
 always_ff @(posedge pixel_clk or posedge pixel_flush)begin
  if(pixel_flush)begin pixel_run_sync<=0;pixel_active<=0;end
  else begin pixel_run_sync<={pixel_run_sync[0],run_request};pixel_active<=pixel_run_sync[1];end
 end
 always_ff @(posedge clk or posedge reset)begin
  if(reset)begin core_ack<=3;pixel_ack<=3;warm_sync<=0;core_active_sync<=0;pixel_active_sync<=0;front_fault_sync<=0;finished_sync<=0;empty_sync<=0;closed_sync<=0;drained_sync<=0;end
  else begin
   core_ack<={core_ack[0],core_flush};pixel_ack<={pixel_ack[0],pixel_flush};warm_sync<={warm_sync[0],warm_request_n};
   core_active_sync<={core_active_sync[0],core_active};pixel_active_sync<={pixel_active_sync[0],pixel_active};
   front_fault_sync<={front_fault_sync[0],front_fault_registered};finished_sync<={finished_sync[0],front_finished_registered};empty_sync<={empty_sync[0],front_empty_registered};
   closed_sync<={closed_sync[0],closed_registered};drained_sync<={drained_sync[0],drained_registered};
  end
 end
 always_ff @(posedge clk)begin
  if(reset)begin flush_state<=1;run_request<=0;end
  else begin
   if(start_accepted)flush_state<=1;
   else case(flush_state)
    1:if(core_ack[1]&&pixel_ack[1])flush_state<=2;
    2:if(!core_ack[1]&&!pixel_ack[1]&&!bus_flush)flush_state<=0;
    default:;
   endcase
   run_request<=writer_running&&(!RUNTIME_MODE||mode_ready_sync[1])&&flush_state==0&&!start_accepted&&warm_sync[1]&&!bridge_reset&&!fault;
  end
 end
 wire start_command=csr_write&&!csr_read&&csr_address==1&&csr_writedata==1&&csr_byteenable==15;
 wire mode_address=RUNTIME_MODE&&csr_address==20;
 wire metadata_address=(csr_address>=16&&csr_address<=19)||mode_address;
 wire configuration_address=metadata_address||(csr_address>=2&&csr_address<=4);
 wire bad_config=csr_write&&configuration_address&&(!quiesced||csr_read||csr_byteenable!=15||(mode_address&&csr_writedata>1));
 wire stale_epoch=ever_started&&epoch_stage<=epoch;
 assign csr_waitrequest=ep_wait||(start_command&&(flush_state!=0||core_active_sync[1]||pixel_active_sync[1]));
 always_ff @(posedge clk)begin
  if(reset)begin mode_stage<=EFM_MODE;mode_active<=EFM_MODE;session_stage<=0;epoch_stage<=0;origin_stage<=0;session<=0;epoch<=0;origin<=0;metadata_fault<=0;ever_started<=0;end
  else begin
   if(csr_write&&!csr_read&&csr_byteenable==15&&quiesced&&!bad_config)case(csr_address)
    3:session_stage[31:0]<=csr_writedata;4:session_stage[63:32]<=csr_writedata;
    16:epoch_stage[31:0]<=csr_writedata;17:epoch_stage[63:32]<=csr_writedata;
    18:origin_stage[31:0]<=csr_writedata;19:origin_stage[63:32]<=csr_writedata;
    20:if(RUNTIME_MODE)mode_stage<=csr_writedata[0];
    default:;
   endcase
   if(bad_config||(start_command&&!csr_waitrequest&&stale_epoch))metadata_fault<=1;
   if(start_accepted)begin mode_active<=mode_stage;session<=session_stage;epoch<=epoch_stage;origin<=origin_stage;metadata_fault<=0;ever_started<=1;end
  end
 end
 logic [1:0] front_status;logic [7:0] source_status;
 wire stream_valid,stream_ready;wire [63:0] stream_word;
 always_ff @(posedge clk)begin
  if(reset)begin front_status<=2;source_status<=0;end
  else begin
   front_status[0]<=writer_running&&core_active_sync[1]&&pixel_active_sync[1]&&flush_state==0&&!start_accepted&&warm_sync[1]&&!bridge_reset&&!fault;
   front_status[1]<=start_accepted||flush_state!=0;
   source_status<={stream_valid,drained_sync[1],closed_sync[1],pixel_active_sync[1],core_active_sync[1],front_fault_sync[1]||stream_bus_fault,empty_sync[1],finished_sync[1]};
  end
 end
 assign front_ready=front_status[0];
 assign csr_readdata=RUNTIME_MODE&&csr_address==0?32'h31545355:
  RUNTIME_MODE&&csr_address==20?{30'd0,mode_active,mode_stage}:
  RUNTIME_MODE&&csr_address==21?32'h00010003:csr_address==1?{ep_data[31:8],fault_code,fault,quiesced,ep_data[1:0]}:
  csr_address==12?{30'd0,front_status}:csr_address==14?{24'd0,source_status}:csr_address==15?((RUNTIME_MODE?mode_active:EFM_MODE)?32'h00010002:32'h00010001):
  csr_address==16?epoch_stage[31:0]:csr_address==17?epoch_stage[63:32]:
  csr_address==18?origin_stage[31:0]:csr_address==19?origin_stage[63:32]:ep_data;
 assign fault=ep_fault||metadata_fault||stream_bus_fault||front_fault_sync[1];
 assign fault_code=ep_fault?ep_code:metadata_fault?4'd12:(stream_bus_fault||front_fault_sync[1])?4'd13:4'd0;
 assign quiesced=ep_quiesced&&!core_active_sync[1]&&!pixel_active_sync[1]&&flush_state==0&&!start_accepted;
 assign replay_request_n=warm_request_n;
 always_ff @(posedge clk)if(reset)warm_ack_n<=1;else warm_ack_n<=replay_ack_n||!quiesced;
 wire [19:0] common_data;wire common_valid;
 wire [63:0] efm_word;wire efm_valid,efm_ready;
 generate if(RUNTIME_MODE)begin: selected_source
 wire a_fault,a_finished,a_empty,d_fault,d_finished,d_empty;
 analog_rf_front analog_front(.fast_clk,.clk(core_clk),.reset(source_flush||core_mode),.active(core_active&&!core_mode),
  .rf_valid,.rf_good,.rf_last,.rf_break,.rf_sample,.out_data(common_data),.out_valid(common_valid),
  .out_ready(!stream_core_fault),.fault(a_fault),.finished(a_finished),.empty(a_empty));
 efm_rf_finite digital_front(.fast_clk,.clk(core_clk),.reset(source_flush||!core_mode),.active(core_active&&core_mode),
  .rf_valid,.rf_good,.rf_last,.rf_break,.rf_sample,.source_start(core_origin),
  .out_word(efm_word),.out_valid(efm_valid),.out_ready(efm_ready),.fault(d_fault),.finished(d_finished),.empty(d_empty));
 assign front_fault=core_mode?d_fault:a_fault;
 assign front_finished=core_mode?d_finished:a_finished;
 assign front_empty=core_mode?d_empty:a_empty;
 end else if(!EFM_MODE)begin: analog_source
 analog_rf_front front(.fast_clk,.clk(core_clk),.reset(core_flush),.active(core_active),.rf_valid,.rf_good,.rf_last,.rf_break,.rf_sample,
  .out_data(common_data),.out_valid(common_valid),.out_ready(!stream_core_fault),.fault(front_fault),.finished(front_finished),.empty(front_empty));
 assign efm_word=0;assign efm_valid=0;
 end else begin: digital_source
 efm_rf_finite front(.fast_clk,.clk(core_clk),.reset(core_flush),.active(core_active),.rf_valid,.rf_good,.rf_last,.rf_break,.rf_sample,
  .source_start(core_origin),.out_word(efm_word),.out_valid(efm_valid),.out_ready(efm_ready),.fault(front_fault),.finished(front_finished),.empty(front_empty));
 assign common_data=0;assign common_valid=0;
 end endgenerate
 analog_timed_capture_stream #(.PROBE_ENABLE(PROBE_ENABLE),.EFM_MODE(EFM_MODE),.RUNTIME_MODE(RUNTIME_MODE)) stream(.probe_snapshot,.probe_cycles,
  .source_efm(core_mode),
  .efm_word,.efm_valid,.efm_ready,.efm_done(front_finished&&core_mode),
  .aclr(reset||flush),.core_clk,.pixel_clk,.bus_clk(clk),.core_reset(source_flush),.pixel_reset(pixel_flush),.bus_reset(bus_flush),
  .session(core_session),.epoch(core_epoch),.pixel_epoch,.source_origin(core_origin),
  .source_break(front_fault||front_empty),.close_request(core_active&&front_finished&&!front_empty&&video_done),
  .in_valid(common_valid),.in_good(common_data[18]),.in_last(common_valid&&common_data[19]),.in_sample(common_data[17:0]),
  .edge_valid(edge_valid&&core_active),.edge_good,.edge_locked,.edge_rf,.edge_phase,
  .field_valid(field_valid&&core_active),.field_good,.field_rf,
  .signal_lost,.display_idle(display_idle||!pixel_active),.display_start(display_start&&pixel_active),.hdmi_de(hdmi_de&&pixel_active),.display_parity,.display_rf,
  .out_word(stream_word),.out_valid(stream_valid),.out_ready(stream_ready),.core_fault(stream_core_fault),.bus_fault(stream_bus_fault),.timing_closed,.core_drained);
 wire transfer_enable=flush_state==0&&!start_accepted&&!bus_flush&&writer_running&&!fault&&warm_sync[1]&&!bridge_reset;
 wire ep_ready;
 assign stream_ready=ep_ready&&transfer_enable;
 wire source_stop=fault&&!ep_quiesced&&flush_state==0&&!start_accepted;
 efm_dma_endpoint #(.IDENTIFIER(EFM_MODE?32'h31545345:32'h31545341)) endpoint(.clk,.reset,
  .stop_request(!warm_sync[1]||source_stop),.bridge_live(!bridge_reset),
  .csr_address,.csr_read,.csr_write(csr_write&&!csr_waitrequest&&!metadata_address&&!bad_config&&!(start_command&&stale_epoch)),.csr_writedata,.csr_byteenable,
  .csr_readdata(ep_data),.csr_waitrequest(ep_wait),.in_valid(stream_valid&&transfer_enable),.in_word(stream_word),.in_ready(ep_ready),
  .stream_reset(start_accepted),.quiesced(ep_quiesced),.fault(ep_fault),.fault_code(ep_code),.running(writer_running),
  .awaddr,.awlen,.awsize,.awburst,.awid,.awcache,.awqos,.awprot,.awlock,.awuser,.wuser,.awvalid,.awready,
  .wdata,.wstrb,.wlast,.wvalid,.wready,.bid,.bresp,.bvalid,.bready);
assign observer_epoch=pixel_epoch;assign observer_active=pixel_active;assign observer_reset=pixel_flush;
endmodule

