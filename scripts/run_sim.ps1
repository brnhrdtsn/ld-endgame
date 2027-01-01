param(
    [string]$QuestaBin = 'C:\altera_pro\26.1.1\questa_fse\win64',
    [switch]$ProductionOnly,
    [string]$Filter = ''
)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$buildDir = Join-Path $projectRoot 'sim/build'
New-Item -ItemType Directory -Force -Path $buildDir | Out-Null

$vlib = Join-Path $QuestaBin 'vlib.exe'
$vlog = Join-Path $QuestaBin 'vlog.exe'
$vsim = Join-Path $QuestaBin 'vsim.exe'
$quartusRoot = Split-Path (Split-Path $QuestaBin -Parent) -Parent
$ipmRst = (Join-Path $quartusRoot 'quartus/libraries/megafunctions/ipm_cdc_async_rst.sv') -replace '\\', '/'
$ipmSync = (Join-Path $quartusRoot 'quartus/libraries/megafunctions/ipm_cdc_1clk_sync.sv') -replace '\\', '/'
$alteraMf = (Join-Path (Split-Path $QuestaBin -Parent) 'intel/verilog/src/altera_mf.v') -replace '\\', '/'

Push-Location $buildDir
try {
    Write-Host '=== 1. Production fpga/rtl/ Questa regression suites ==='
    $prodDir = Join-Path $buildDir 'fpga_prod'
    if (Test-Path $prodDir) { Remove-Item -Recurse -Force $prodDir }
    New-Item -ItemType Directory -Force -Path $prodDir | Out-Null
    Copy-Item (Join-Path $projectRoot 'fpga/data/osd_font_8x16.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/burst_dft67.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/burst_dft67_pal.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/scale_h.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/scale_h_480.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/scale_h_pal720.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/analytic65_pal_i.bin') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/analytic65_pal_q.bin') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/analytic65_pal_outer_i.bin') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/analytic65_pal_outer_q.bin') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/fm_inv_pwl.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/fm_atan_pwl.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/sync_lowpass.bin') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/comb3d_recip.hex') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/coefficients.bin') $prodDir
    Copy-Item (Join-Path $projectRoot 'fpga/data/coefficients_pal.bin') $prodDir
    New-Item -ItemType Directory -Force -Path (Join-Path $prodDir 'sim') | Out-Null
    Copy-Item -Recurse -Force (Join-Path $projectRoot 'sim/vectors_pal_t3d') (Join-Path $prodDir 'sim/vectors_pal_t3d')
    Push-Location $prodDir
    try {
        $prodSuites = @(
            @{
                Name   = 'rf_stream_banks'
                Files  = @('../../../fpga/rtl/rf_stream_banks.sv', '../../../sim/tb_rf_stream_banks.sv')
                Top    = 'tb_rf_stream_banks'
                Args   = @()
                Marker = 'PASS: bounded RF bank wraps'
            },
            @{
                Name   = 'rf_stream_picture_probe'
                Files  = @('../../../fpga/rtl/rf_stream_picture_probe.sv', '../../../sim/tb_rf_stream_picture_probe.sv')
                Top    = 'tb_rf_stream_picture_probe'
                Args   = @()
                Marker = 'PASS: full raster CRC'
            },
            @{
                Name   = 'video_fifo_reset'
                Files  = @($ipmRst, '../../../fpga/rtl/video_cdc_fifo.sv', '../../../sim/tb_video_fifo_reset.sv')
                Top    = 'tb_video_fifo_reset'
                Args   = @('-L', 'altera_mf_ver', '-L', 'lpm_ver')
                Marker = 'PASS: FIFO reset release'
            },
            @{
                Name   = 'hps_pcm_ingress'
                Files  = @($alteraMf, '../../../fpga/rtl/reset_sync.sv', '../../../fpga/rtl/hps_pcm_ingress.sv', '../../../sim/tb_hps_pcm_ingress.sv')
                Top    = 'tb_hps_pcm_ingress'
                Args   = @('-gCORE_HALF=6.25')
                Marker = 'PASS HPS_PCM_INGRESS'
            },
            @{
                Name   = 'hps_pcm_presentation'
                Files  = @($alteraMf, '../../../fpga/rtl/reset_sync.sv', '../../../fpga/rtl/hps_pcm_ingress.sv', '../../../fpga/rtl/audio_presentation.sv', '../../../sim/tb_hps_pcm_presentation.sv')
                Top    = 'tb_hps_pcm_presentation'
                Args   = @('-gCORE_HALF=6.25')
                Marker = 'PASS HPS_PCM_PRESENTATION'
            },
            @{
                Name   = 'i2c_register_master'
                Files  = @('../../../fpga/rtl/i2c_register_master.sv', '../../../sim/adv7513_model.sv', '../../../sim/tb_i2c_register_master.sv')
                Top    = 'tb_i2c_register_master'
                Args   = @()
                Marker = 'PASS: I2C 13 commands'
            },
            @{
                Name   = 'hdmi_rgb_output'
                Files  = @($ipmRst, '../../../fpga/rtl/hdmi_rgb_output.sv', '../../../sim/tb_hdmi_rgb_output.sv')
                Top    = 'tb_hdmi_rgb_output'
                Args   = @()
                Marker = 'PASS: HDMI output all 256 levels'
            },
            @{
                Name   = 'ntsc_fm_analytic_conj'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/hilbert_native_mac.v',
                    '../../../fpga/rtl/ntsc_rf_analytic65.sv',
                    '../../../fpga/rtl/ntsc_fm_conj_phase.sv',
                    '../../../sim/tb_ntsc_fm_analytic_conj.sv'
                )
                Top    = 'tb_ntsc_fm_analytic_conj'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL ANALYTIC65 + CONJ_PHASE CHECKS'
            },
            @{
                Name   = 'rgb_iq17'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../sim/tb_rgb_iq17.sv'
                )
                Top    = 'tb_rgb_iq17'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL RGB IQ17 ZERO-RINGING CHECKS'
            },
            @{
                Name   = 'comb3d_temporal_doc'
                Files  = @(
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../sim/tb_comb3d_temporal_doc.sv'
                )
                Top    = 'tb_comb3d_temporal_doc'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL COMB3D TEMPORAL DOC CHECKS'
            },
            @{
                Name   = 'comb3d_luma_correction'
                Files  = @(
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../sim/tb_comb3d_luma_correction.sv'
                )
                Top    = 'tb_comb3d_luma_correction'
                Args   = @('-L', 'altera_mf_ver')
                Marker = 'PASS ALL COMB3D LUMA CORRECTION CHECKS'
            },
            @{
                Name   = 'comb3d_m20k_fifos'
                Files  = @(
                    '../../../fpga/rtl/comb3d_decision_writer.sv',
                    '../../../fpga/rtl/comb3d_decision_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../sim/tb_comb3d_m20k_fifos.sv'
                )
                Top    = 'tb_comb3d_m20k_fifos'
                Args   = @()
                Marker = 'PASS ALL COMB3D M20K FIFO CHECKS'
            },
            @{
                Name   = 'yiq_shadow_dnr'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/yiq_dnr_csr.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_yiq_shadow_dnr.sv'
                )
                Top    = 'tb_yiq_shadow_dnr'
                Args   = @()
                Marker = 'PASS ALL YIQ SHADOW BILATERAL + C-NR + CSR CHECKS'
            },
            @{
                Name   = 'vbi_philips'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/vbi_philips_decoder.sv',
                    '../../../fpga/rtl/vbi_philips_csr.sv',
                    '../../../sim/tb_vbi_philips.sv'
                )
                Top    = 'tb_vbi_philips'
                Args   = @()
                Marker = 'PASS ALL PHILIPS VBI DECODER + CSR CHECKS'
            },
            @{
                Name   = 'pack1_pq_fixes'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/fm_repair_eligibility.sv',
                    '../../../fpga/rtl/tbc_line_level.sv',
                    '../../../fpga/rtl/bwdif_component.sv',
                    '../../../fpga/rtl/burst32_phase.sv',
                    '../../../fpga/rtl/ivtc_relative_score.sv',
                    '../../../fpga/rtl/ivtc_metric_reader.sv',
                    '../../../sim/tb_pack1_pq_fixes.sv'
                )
                Top    = 'tb_pack1_pq_fixes'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL PACK 1 PQ & M20K CHECKS'
            },
            @{
                Name   = 'pack2_checks'
                Files  = @(
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_shared_difference.sv',
                    '../../../fpga/rtl/tbc_pixel_mask.sv',
                    '../../../fpga/rtl/tbc_pixel_repair.sv',
                    '../../../fpga/rtl/tbc_line_level.sv',
                    '../../../fpga/rtl/comb3d_board_preprocess.sv',
                    '../../../fpga/rtl/ivtc_relative_cadence.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_section.sv',
                    '../../../sim/tb_pack2.sv'
                )
                Top    = 'tb_pack2'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS: all Pack 2 checks passed'
            },
            @{
                Name   = 'pack3_pq'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/rf_dropout_mask.sv',
                    '../../../fpga/rtl/tbc_pixel_repair.sv',
                    '../../../fpga/rtl/comb3d_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/bwdif_component.sv',
                    '../../../sim/tb_pack3_pq.sv'
                )
                Top    = 'tb_pack3_pq'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS: all Pack 3 PQ checks passed'
            },
            @{
                Name   = 'adv7513_audio_mode'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/audio_mode_csr.sv',
                    '../../../fpga/rtl/edid_480p_check.sv',
                    '../../../fpga/rtl/i2c_register_master.sv',
                    '../../../fpga/rtl/adv7513_control.sv',
                    '../../../sim/adv7513_model.sv',
                    '../../../sim/tb_adv7513_audio_mode.sv'
                )
                Top    = 'tb_adv7513_audio_mode'
                Args   = @()
                Marker = 'PASS: ADV7513 runtime audio_mode_csr'
            },
            @{
                Name   = 'agc_calibration'
                Files  = @(
                    '../../../fpga/rtl/tbc_line_level.sv',
                    '../../../fpga/rtl/burst32_phase.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_agc_calibration.sv'
                )
                Top    = 'tb_agc_calibration'
                Args   = @()
                Marker = 'ALL AGC CALIBRATION TESTS PASS'
            },
            @{
                Name   = 'axi4_hps_bridges'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/axi4_replay_payload_bridge.sv',
                    '../../../fpga/rtl/axi4_lwhps_csr_bridge.sv',
                    '../../../sim/tb_axi4_hps_bridges.sv'
                )
                Top    = 'tb_axi4_hps_bridges'
                Args   = @()
                Marker = 'PASS: AXI4 HPS replay payload and 5-slave LWHPS CSR bridges'
            },
            @{
                Name   = 'axi4_f2sdram_write_arb'
                Files  = @(
                    '../../../fpga/rtl/axi4_f2sdram_write_arb.sv',
                    '../../../sim/tb_axi4_f2sdram_write_arb.sv'
                )
                Top    = 'tb_axi4_f2sdram_write_arb'
                Args   = @()
                Marker = 'PASS: axi4_f2sdram_write_arb'
            },
            @{
                Name   = 'pq_pack4'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../sim/tb_pq_pack4.sv'
                )
                Top    = 'tb_pq_pack4'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 4 CHECKS'
            },
            @{
                Name   = 'pq_pack5'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/yiq_dnr_csr.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_pq_pack5.sv'
                )
                Top    = 'tb_pq_pack5'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 5 CHECKS'
            },
            @{
                Name   = 'pq_pack6'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_pq_pack6.sv'
                )
                Top    = 'tb_pq_pack6'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 6 CHECKS'
            },
            @{
                Name   = 'pq_pack7'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_pq_pack7.sv'
                )
                Top    = 'tb_pq_pack7'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 7 CHECKS'
            },
            @{
                Name   = 'pq_pack8'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    $ipmSync,
                    '../../../fpga/rtl/yiq_dnr_csr.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../fpga/rtl/ivtc_relative_score.sv',
                    '../../../fpga/rtl/ivtc_metric_reader.sv',
                    '../../../fpga/rtl/ivtc_relative_cadence.sv',
                    '../../../sim/tb_pq_pack8.sv'
                )
                Top    = 'tb_pq_pack8'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 8 CHECKS'
            },
            @{
                Name   = 'pq_pack9'
                Files  = @(
                    '../../../fpga/rtl/rf_dropout_mask.sv',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../sim/tb_pq_pack9.sv'
                )
                Top    = 'tb_pq_pack9'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 9 CHECKS'
            },
            @{
                Name   = 'phase1_pq_fixes'
                Files  = @(
                    $ipmRst,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../fpga/rtl/hdmi_rgb_output.sv',
                    '../../../fpga/rtl/ntsc_fm_conj_phase.sv',
                    '../../../fpga/rtl/comb3d_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/ivtc_relative_score.sv',
                    '../../../fpga/rtl/ivtc_metric_reader.sv',
                    '../../../fpga/rtl/tbc_line_level.sv',
                    '../../../fpga/rtl/bwdif_component.sv',
                    '../../../sim/tb_phase1_pq_fixes.sv'
                )
                Top    = 'tb_phase1_pq_fixes'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PHASE 1 PQ BUGFIX CHECKS'
            },
            @{
                Name   = 'comb3d_ingest_scene_gate'
                Files  = @(
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../sim/tb_comb3d_ingest_scene_gate.sv'
                )
                Top    = 'tb_comb3d_ingest_scene_gate'
                Args   = @()
                Marker = 'PASS ALL COMB3D INGEST SCENE GATE CHECKS'
            },
            @{
                Name   = 'pq_pack10'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_pq_pack10.sv'
                )
                Top    = 'tb_pq_pack10'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PQ PACK 10 CHECKS'
            },
            @{
                Name   = 'tbc_predicted_pilot'
                Files  = @(
                    '../../../fpga/rtl/line_speed_guard.sv',
                    '../../../fpga/rtl/ntsc_setup_divider.sv',
                    '../../../fpga/rtl/burst_geometry_policy.sv',
                    '../../../fpga/rtl/ntsc_burst_measure.sv',
                    '../../../fpga/rtl/ntsc_burst_lock.sv',
                    '../../../fpga/rtl/ntsc_burst_tracker.sv',
                    '../../../fpga/rtl/ntsc_early_coordinates.sv',
                    '../../../sim/tb_tbc_predicted_pilot.sv'
                )
                Top    = 'tb_tbc_predicted_pilot'
                Args   = @()
                Marker = 'PASS: tb_tbc_predicted_pilot'
            },
            @{
                Name   = 'ntsc_sync_holdover'
                Files  = @(
                    '../../../fpga/rtl/ntsc_sync.sv',
                    '../../../sim/tb_ntsc_sync_holdover.sv'
                )
                Top    = 'tb_ntsc_sync_holdover'
                Args   = @()
                Marker = 'PASS: bounded sync holdover, recovery, budget, idle, discontinuity, pulse/field rejection, timeout, and Fix #3 VSYNC specks'
            },
            @{
                Name   = 'video_text_osd'
                Files  = @(
                    $alteraMf,
                    $ipmSync,
                    '../../../fpga/rtl/video_text_osd.sv',
                    '../../../sim/tb_video_text_osd.sv'
                )
                Top    = 'tb_video_text_osd'
                Args   = @()
                Marker = 'PASS VIDEO_TEXT_OSD'
            },
            @{
                Name   = 'fm_repair_1fsc_bridge'
                Files  = @(
                    '../../../fpga/rtl/fm_repair_1fsc_bridge.sv',
                    '../../../sim/tb_fm_repair_1fsc_bridge.sv'
                )
                Top    = 'tb_fm_repair_1fsc_bridge'
                Args   = @()
                Marker = 'PASS ALL (fm_repair_1fsc_bridge)'
            },
            @{
                Name   = 'axil_driver_calibration'
                Files  = @(
                    '../../../fpga/rtl/axil_driver_calibration.sv',
                    '../../../sim/tb_axil_driver_calibration.sv'
                )
                Top    = 'tb_axil_driver_calibration'
                Args   = @()
                Marker = 'PASS AXIL_DRIVER_CALIBRATION'
            },
            @{
                Name   = 'a1_rf_eq7'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/ntsc_rf_eq7.sv',
                    '../../../fpga/rtl/ntsc_rf_burst_telemetry.sv',
                    '../../../sim/tb_a1_rf_eq7.sv'
                )
                Top    = 'tb_a1_rf_eq7'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL A1 RF EQ7 + BURST TELEMETRY CHECKS'
            },
            @{
                Name   = 'd1_wideband_iir_and_csr'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/ntsc_fm_iir_section.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_block_pass.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_local.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_stream.sv',
                    '../../../fpga/rtl/yiq_dnr_csr.sv',
                    '../../../fpga/rtl/vbi_philips_csr.sv',
                    '../../../sim/tb_d1_wideband_iir_and_csr.sv'
                )
                Top    = 'tb_d1_wideband_iir_and_csr'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL D1 WIDEBAND IIR + A1 CSR CHECKS'
            },
            @{
                Name   = 'c4_yiq10_ddr_path'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../fpga/rtl/bwdif_component.sv',
                    '../../../fpga/rtl/reconstructed_pixel.sv',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../fpga/rtl/ycbcr10_to_rgb8_dither.sv',
                    '../../../sim/tb_c4_yiq10_ddr_path.sv'
                )
                Top    = 'tb_c4_yiq10_ddr_path'
                Args   = @('-L', 'tennm_ver')
                Marker = 'ALL PASS: tb_c4_yiq10_ddr_path (0 errors)'
            },
            @{
                Name   = 'a5a2_rf_audio_sic'
                Files  = @(
                    '../../../fpga/rtl/ntsc_rf_audio_sic.sv',
                    '../../../sim/tb_a5a2_rf_audio_sic.sv'
                )
                Top    = 'tb_a5a2_rf_audio_sic'
                Args   = @()
                Marker = 'PASS: A5a2 ntsc_rf_audio_sic verified'
            },
            @{
                Name   = 'b4_yc_align_asym_iq'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../fpga/rtl/yc_auto_align.sv',
                    '../../../sim/tb_b4_yc_align_asym_iq.sv'
                )
                Top    = 'tb_b4_yc_align_asym_iq'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS: B4a yc_auto_align + B4b asymmetric Wide-I/Narrow-Q verified!'
            },
            @{
                Name   = 'phase2_preview_b5_c3v2_cfl'
                Files  = @(
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_phase2_preview_b5_c3v2_cfl.sv'
                )
                Top    = 'tb_phase2_preview_b5_c3v2_cfl'
                Args   = @()
                Marker = 'PASS ALL PHASE 2 PREVIEW (C3v2 + B4c CfL + B5 f^2-WIENER) CHECKS!'
            },
            @{
                Name   = 'letterbox_zoom_scaler'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/reconstructed_pixel.sv',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../fpga/rtl/ycbcr10_to_rgb8_dither.sv',
                    '../../../fpga/rtl/neural_cached_raster.sv',
                    '../../../fpga/rtl/yiq_dnr_csr.sv',
                    '../../../fpga/rtl/vbi_philips_csr.sv',
                    '../../../sim/tb_letterbox_zoom_scaler.sv'
                )
                Top    = 'tb_letterbox_zoom_scaler'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL 3-MODE SCALER (4:3 + 16:9 LETTERBOX + 16:9 SQUEEZE LD) + ZOOM CSR CHECKS!'
            },
            @{
                Name   = 'vbi_cc_wss_and_mask'
                Files  = @(
                    $alteraMf,
                    $ipmSync,
                    '../../../fpga/rtl/vbi_cc_wss_decoder.sv',
                    '../../../fpga/rtl/vbi_philips_csr.sv',
                    '../../../fpga/rtl/video_text_osd.sv',
                    '../../../sim/tb_vbi_cc_wss_and_mask.sv'
                )
                Top    = 'tb_vbi_cc_wss_and_mask'
                Args   = @()
                Marker = 'PASS ALL VBI CC/WSS + BOTTOM CC OSD + OVERSCAN MASK CHECKS!'
            },
            @{
                Name   = 'audit_p2_rtl_fixes'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/reconstructed_pixel.sv',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../fpga/rtl/ycbcr10_to_rgb8_dither.sv',
                    '../../../fpga/rtl/neural_cached_raster.sv',
                    '../../../fpga/rtl/audio_video_events.sv',
                    '../../../fpga/qsys/analog_writer/analog_timed_return_bridge_10/efm_clock_recovery.sv',
                    '../../../fpga/qsys/analog_writer/analog_timed_return_bridge_10/efm_dma_endpoint.sv',
                    '../../../sim/tb_audit_p2_rtl_fixes.sv'
                )
                Top    = 'tb_audit_p2_rtl_fixes'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL AUDIT PHASE 2 RTL FIXES (R-1, R-2, R-12, R-13, R-14)!'
            },
            @{
                Name   = 'direct480_raster'
                Files  = @(
                    $alteraMf,
                    $ipmRst,
                    $ipmSync,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/reconstructed_pixel.sv',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../fpga/rtl/ycbcr10_to_rgb8_dither.sv',
                    '../../../fpga/rtl/direct480_raster.sv',
                    '../../../fpga/rtl/video_text_osd.sv',
                    '../../../fpga/rtl/hdmi_rgb_output.sv',
                    '../../../fpga/rtl/audio_video_events.sv',
                    '../../../fpga/rtl/rf_stream_picture_probe.sv',
                    '../../../fpga/rtl/edid_480p_check.sv',
                    '../../../fpga/rtl/i2c_register_master.sv',
                    '../../../fpga/rtl/adv7513_control.sv',
                    '../../../sim/adv7513_model.sv',
                    '../../../sim/tb_direct480_raster.sv'
                )
                Top    = 'tb_direct480_raster'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL DIRECT480 RASTER (480p + 1440x480i + 35:33 REC.601 + 1:1 4FSC + OSD/CC + ADV7513 VIC 2/3/6/7) CHECKS!'
            },
            @{
                Name   = 'pal_s1_rf_bridge'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/hilbert_native_mac.v',
                    '../../../fpga/rtl/ntsc_rf_analytic65.sv',
                    '../../../fpga/rtl/ntsc_rf_burst_telemetry.sv',
                    '../../../fpga/rtl/ntsc_rf_eq7.sv',
                    '../../../fpga/rtl/ntsc_fm_conj_phase.sv',
                    '../../../fpga/rtl/fm_repair_1fsc_bridge.sv',
                    '../../../sim/tb_pal_frontend_tbc.sv'
                )
                Top    = 'tb_pal_rf_analytic_bridge'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS PAL STAGE 1 TOP 1 (RF ANALYTIC65 + BURST TELEMETRY + CONJ FM + 1-FSC BRIDGE)!'
            },
            @{
                Name   = 'pal_s1_iir_deemph'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/ntsc_rf_audio_sic.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_section.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_block_pass.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_local.sv',
                    '../../../fpga/rtl/ntsc_fm_iir_stream.sv',
                    '../../../fpga/rtl/video_deemphasis.sv',
                    '../../../sim/tb_pal_frontend_tbc.sv'
                )
                Top    = 'tb_pal_iir_deemph'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS PAL STAGE 1 TOP 2 (30-DSP PAL 5.6 MHZ IIR + PAL VIDEO DE-EMPHASIS)!'
            },
            @{
                Name   = 'pal_s1_sync_2field'
                Files  = @(
                    '../../../fpga/rtl/sync_native_mac.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/folded_history.sv',
                    '../../../fpga/rtl/folded_sync.sv',
                    '../../../fpga/rtl/ntsc_sync.sv',
                    '../../../fpga/rtl/ntsc_line_metadata.sv',
                    '../../../sim/tb_pal_frontend_tbc.sv'
                )
                Top    = 'tb_pal_sync_2field'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS PAL STAGE 1 TOP 3 (2-FIELD 625/50 INTERLACED SYNC + ITU FIELD PARITY)!'
            },
            @{
                Name   = 'pal_s1_tbc_vswitch'
                Files  = @(
                    '../../../fpga/rtl/sync_native_mac.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/folded_history.sv',
                    '../../../fpga/rtl/folded_sync.sv',
                    '../../../fpga/rtl/ntsc_sync.sv',
                    '../../../fpga/rtl/ntsc_edge_refine.sv',
                    '../../../fpga/rtl/tbc_event_history.sv',
                    '../../../fpga/rtl/tbc_sample_history.sv',
                    '../../../fpga/rtl/tbc_late_sync.sv',
                    '../../../fpga/rtl/tbc_gap_lookahead.sv',
                    '../../../fpga/rtl/tbc_timing_history.sv',
                    '../../../fpga/rtl/line_speed_guard.sv',
                    '../../../fpga/rtl/ntsc_setup_divider.sv',
                    '../../../fpga/rtl/burst_geometry_policy.sv',
                    '../../../fpga/rtl/ntsc_early_coordinates.sv',
                    '../../../fpga/rtl/ntsc_sample_store.sv',
                    '../../../fpga/rtl/ntsc_resampler_mac.sv',
                    '../../../fpga/rtl/ntsc_resampler.sv',
                    '../../../fpga/rtl/speed_level.sv',
                    '../../../fpga/rtl/ntsc_burst_measure.sv',
                    '../../../fpga/rtl/ntsc_burst_lock.sv',
                    '../../../fpga/rtl/ntsc_burst_tracker.sv',
                    '../../../fpga/rtl/video_deemphasis.sv',
                    '../../../fpga/rtl/ntsc_video_early_av.sv',
                    '../../../fpga/rtl/ntsc_line_metadata.sv',
                    '../../../fpga/rtl/ntsc_video_early_tagged_av.sv',
                    '../../../fpga/rtl/burst32_phase.sv',
                    '../../../fpga/rtl/tbc_line_level.sv',
                    '../../../sim/tb_pal_frontend_tbc.sv'
                )
                Top    = 'tb_pal_tbc_vswitch'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS ALL PAL STAGE 1 FRONT-END + RATIONAL 1020-PX TBC + SWINGING-BURST V-SWITCH CHECKS!'
            },
            @{
                Name   = 'pal_s2_pre_hanover_uv'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/tbc_pixel_mask.sv',
                    '../../../fpga/rtl/tbc_pixel_repair.sv',
                    '../../../fpga/rtl/tbc_line_level.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_shared_difference.sv',
                    '../../../fpga/rtl/comb3d_board_preprocess.sv',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../sim/tb_pal_comb3d_pq.sv'
                )
                Top    = 'tb_pal_pre_hanover_uv'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS PAL STAGE 2 TOP 1A (2D PAL DELAY-LINE HANOVER CANCEL + 180-DEG DOC + EQUIBAND UV)!'
            },
            @{
                Name   = 'pal_t3d_fft_core'
                Files  = @(
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../sim/tb_pal_t3d_fft_core.sv'
                )
                Top    = 'tb_pal_t3d_fft_core'
                Args   = @()
                Marker = 'ALL pal_t3d_fft_core TESTS PASSED 0-LSB BIT-EXACT!'
            },
            @{
                Name   = 'pal_vsync_8field_lock'
                Files  = @(
                    '../../../fpga/rtl/ntsc_burst_lock.sv',
                    '../../../sim/tb_pal_t3d_engine.sv'
                )
                Top    = 'tb_pal_vsync_8field_lock'
                Args   = @()
                Marker = 'PASS PAL 8-FIELD CONTINUOUS VSYNC PHASE BRIDGE (0.00-DEG DRIFT, 0 V-SWITCH SLIPS ACROSS 8 FIELDS)!'
            },
            @{
                Name   = 'pal_d_delayline'
                Files  = @(
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_pal_t3d_engine.sv'
                )
                Top    = 'tb_pal_d_delayline'
                Args   = @()
                Marker = 'PASS PAL-D 3-LINE SYMMETRIC [1,2,1]/4 DELAY-LINE HANOVER CANCELLATION (INTERIOR + EDGES + C-NR)!'
            },
            @{
                Name   = 'pal_t3d_engine'
                Files  = @(
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../sim/tb_pal_t3d_engine.sv'
                )
                Top    = 'tb_pal_t3d_engine'
                Args   = @('-L', 'altera_mf_ver')
                Marker = 'PASS PAL STAGE 2 TRANSFORM 3D ENGINE (3D EVEN+ODD + 4.43MHZ GRATING + SCENE CUT 2D + LIVE AXI CANCEL)!'
            },
            @{
                Name   = 'pal_uv_p4_notch'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/pal_uv_p4_notch.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_pal_n2_comb.sv'
                )
                Top    = 'tb_pal_uv_p4_notch'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS PAL_UV_P4_NOTCH (EXACT [1,0,2,0,1]/4 + 0-LINE Y SHIFT + PERIOD-4 CANCEL + FIELD DRAIN)!'
            },
            @{
                Name   = 'pal_n2_opt2'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_pal_n2_comb.sv'
                )
                Top    = 'tb_pal_n2_opt2'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS PAL_N2_COMB MODE=2 (12/12 FIELDS + STATIC DIAG 0-RAINBOW + +-20 DEG ROT_PAIR + MOVING 0-GHOST + SCENE CUT + LIVE AXI CANCEL)!'
            },
            @{
                Name   = 'pal_n2_opt1'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_pal_n2_comb.sv'
                )
                Top    = 'tb_pal_n2_opt1'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS PAL_N2_COMB MODE=1 (12/12 FIELDS + STATIC DIAG 0-RAINBOW + +-20 DEG ROT_PAIR + MOVING 0-GHOST + SCENE CUT + LIVE AXI CANCEL)!'
            },
            @{
                Name   = 'pal_n2_doc'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_doc_v150_e2e.sv'
                )
                Top    = 'tb_pal_n2_doc'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS PAL_N2_DOC (2-SIDED +-20 DEG + DONOR QUARANTINE + DOUBLE-DROPOUT 1-SIDED + MOVING 0-GHOST + SHALLOW SPARK)!'
            },
            @{
                Name   = 'ntsc_doc_e2e'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_doc_v150_e2e.sv'
                )
                Top    = 'tb_ntsc_doc_e2e'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS NTSC_DOC_E2E (DDR DONOR_FLAGS_CACHE QUARANTINE + MULTI-FIELD DOC)!'
            },
            @{
                Name   = 'pal_v160_doc'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../fpga/rtl/rgb_matrix_sum.sv',
                    '../../../fpga/rtl/rgb_phase_filter_240.sv',
                    '../../../fpga/rtl/rgb_shared_line.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_v160_spatial_doc.sv'
                )
                Top    = 'tb_pal_v160_doc'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS PAL_V160_DOC (PAL +-45 DEG ELA + EXACT COLOR PHASE + MULTI-LINE ROT + DOC_MODE 0/1/2 + 0-LSB CLEAN + COUNTERS)!'
            },
            @{
                Name   = 'ntsc_v160_worker_doc'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/comb3d_native_chain.v',
                    '../../../fpga/rtl/fast_slots.sv',
                    '../../../fpga/rtl/comb3d_ring.sv',
                    '../../../fpga/rtl/comb3d_low_dsp.sv',
                    '../../../fpga/rtl/comb3d_luma_correction.sv',
                    '../../../fpga/rtl/comb3d_board_select.sv',
                    '../../../fpga/rtl/comb3d_board_line.sv',
                    '../../../fpga/rtl/comb3d_scene_blend.sv',
                    '../../../fpga/rtl/comb3d_reuse_capture_ram.sv',
                    '../../../fpga/rtl/comb3d_reuse_writer.sv',
                    '../../../fpga/rtl/comb3d_reuse_reader.sv',
                    '../../../fpga/rtl/comb3d_reuse_cache.sv',
                    '../../../fpga/rtl/comb3d_residual_cache.sv',
                    '../../../fpga/rtl/comb3d_donor_flags_cache.sv',
                    '../../../fpga/rtl/comb3d_board_owner.sv',
                    '../../../fpga/rtl/comb3d_board_ingest.sv',
                    '../../../fpga/rtl/comb3d_ingest_scene_gate.sv',
                    '../../../fpga/rtl/comb3d_board_worker.sv',
                    '../../../fpga/rtl/pal_fft16_r4.sv',
                    '../../../fpga/rtl/pal_t3d_xfft.sv',
                    '../../../fpga/rtl/pal_t3d_fft_core.sv',
                    '../../../fpga/rtl/pal_t3d_worker.sv',
                    '../../../fpga/rtl/pal_n2_comb_worker.sv',
                    '../../../fpga/rtl/comb3d_board_engine.sv',
                    '../../../sim/tb_pal_t3d_engine.sv',
                    '../../../sim/tb_v160_spatial_doc.sv'
                )
                Top    = 'tb_ntsc_v160_worker_doc'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS NTSC_V160_WORKER_DOC (DDR RESIDUAL_CACHE VERT_REPAIRED + ELA + DOC_MODE 0/1/2 + COUNTERS)!'
            },
            @{
                Name   = 'pal_s2_uv_pq_928'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/yc_auto_align.sv',
                    '../../../fpga/rtl/ntsc_yiq_dnr_preview.sv',
                    '../../../fpga/rtl/ycbcr10_to_rgb8_dither.sv',
                    '../../../sim/tb_pal_comb3d_pq.sv'
                )
                Top    = 'tb_pal_uv_pq_928'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS PAL STAGE 2 TOP 2 (YC AUTO-ALIGN + 928x576 PHASE 2 PQ + PURE BACK-PORCH B5 + REC.601 PAL RGB8)!'
            },
            @{
                Name   = 'pal_s2_memory_928x288_bwdif'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/ntsc_preview_field_ingest.sv',
                    '../../../fpga/rtl/neural_cache_ram.sv',
                    '../../../fpga/rtl/neural_field_capture.sv',
                    '../../../fpga/rtl/neural_memory_lines.sv',
                    '../../../fpga/rtl/neural_read_arbiter.sv',
                    '../../../fpga/rtl/neural_write_arbiter.sv',
                    '../../../fpga/rtl/fallback_field_history.sv',
                    '../../../fpga/rtl/bwdif_component.sv',
                    '../../../fpga/rtl/bwdif_field_reader.sv',
                    '../../../fpga/rtl/bwdif_stripe.sv',
                    '../../../fpga/rtl/bwdif_missing_writer.sv',
                    '../../../fpga/rtl/bwdif_pair.sv',
                    '../../../fpga/rtl/bwdif_picture_queue.sv',
                    '../../../fpga/rtl/ivtc_rf_age_gate.sv',
                    '../../../sim/tb_pal_comb3d_pq.sv'
                )
                Top    = 'tb_pal_memory_928x288_bwdif'
                Args   = @('-L', 'tennm_ver', '-L', 'altera_mf_ver')
                Marker = 'PASS PAL STAGE 2 TOP 3A (928x288 10-BIT FRAME STORE + 50I BWDIF + WOVEN ROW 270 + NON-OVERLAPPING DDR MAP)!'
            },
            @{
                Name   = 'bwdif_fast_equiv'
                Files  = @(
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/bwdif_component.sv',
                    '../../../sim/tb_pal_comb3d_pq.sv'
                )
                Top    = 'tb_bwdif_fast_equiv'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS BWDIF_COMPONENT FAST_PIPE BIT-EXACT (128 isolated + 128 back-to-back 1-clk/comp)!'
            },
            @{
                Name   = 'pal_s2_ivtc_22_cadence'
                Files  = @(
                    '../../../fpga/rtl/ntsc_preview_field_ingest.sv',
                    '../../../fpga/rtl/neural_cache_ram.sv',
                    '../../../fpga/rtl/neural_field_capture.sv',
                    '../../../fpga/rtl/neural_memory_lines.sv',
                    '../../../fpga/rtl/neural_read_arbiter.sv',
                    '../../../fpga/rtl/ivtc_relative_score.sv',
                    '../../../fpga/rtl/ivtc_metric_reader.sv',
                    '../../../fpga/rtl/ivtc_relative_cadence.sv',
                    '../../../fpga/rtl/ivtc_owner.sv',
                    '../../../sim/tb_pal_comb3d_pq.sv'
                )
                Top    = 'tb_pal_ivtc_22_cadence'
                Args   = @('-L', 'altera_mf_ver')
                Marker = 'PASS PAL STAGE 2 TOP 3B (288-ROW PAL 2:2 FILM IVTC LOCK + 1-FIELD EDIT RE-PHASE + 50I UNLOCK)!'
            },
            @{
                Name   = 'pal_s3_vbi_hdmi'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/vbi_philips_decoder.sv',
                    '../../../fpga/rtl/vbi_cc_wss_decoder.sv',
                    '../../../fpga/rtl/yiq_dnr_csr.sv',
                    '../../../fpga/rtl/edid_480p_check.sv',
                    '../../../fpga/rtl/i2c_register_master.sv',
                    '../../../fpga/rtl/adv7513_control.sv',
                    '../../../sim/adv7513_model.sv',
                    '../../../sim/tb_pal_scaler_vbi_hdmi.sv'
                )
                Top    = 'tb_pal_s3_vbi_hdmi'
                Args   = @()
                Marker = 'PASS ALL PAL STAGE 3 VBI+WSS+HDMI+CSR CHECKS!'
            },
            @{
                Name   = 'pal_s3_scaler'
                Files  = @(
                    $ipmSync,
                    '../../../fpga/rtl/rf_native_mac.v',
                    '../../../fpga/rtl/reconstructed_pixel.sv',
                    '../../../fpga/rtl/scale_rgb4_pairs.sv',
                    '../../../fpga/rtl/ycbcr10_to_rgb8_dither.sv',
                    '../../../fpga/rtl/neural_cached_raster.sv',
                    '../../../sim/tb_pal_scaler_vbi_hdmi.sv'
                )
                Top    = 'tb_pal_s3_scaler'
                Args   = @('-L', 'tennm_ver')
                Marker = 'PASS ALL PAL STAGE 3 SCALER (720P50 + 576P50 + 1440x576I50 RUNTIME SWITCHING) CHECKS!'
            }
        )
        foreach ($suite in $prodSuites) {
            if ($Filter -and ($suite.Name -notmatch $Filter) -and ($suite.Top -notmatch $Filter)) { continue }
            $lib = "lib_$($suite.Name)"
            $log = "$($suite.Name).log"
            & $vlib $lib | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "vlib failed for $($suite.Name)" }
            & $vlog -work $lib -sv @($suite.Files) | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Production RTL compile failed for $($suite.Name)" }
            & $vsim -c -l $log @($suite.Args) "$lib.$($suite.Top)" -do 'onbreak {quit -code 1 -force}; run -all; quit -code 0 -force'
            if ($LASTEXITCODE -ne 0) { throw "Production RTL simulation failed for $($suite.Name) (exit $LASTEXITCODE)" }
            if (Select-String -Path $log -Pattern '\*\* Fatal:|\*\* Error:' -Quiet) {
                throw "Production RTL simulation reported Fatal/Error in $log"
            }
            if (-not (Select-String -Path $log -SimpleMatch $suite.Marker -Quiet)) {
                throw "Production RTL simulation did not reach PASS marker '$($suite.Marker)' in $log"
            }
            Write-Host "  [PASS] fpga/rtl/$($suite.Name)"
        }
    } finally { Pop-Location }

    if (-not $ProductionOnly -and -not $Filter) {
        Write-Host '=== 2. Active HPS and host Python unit tests ==='
        & (Join-Path $PSScriptRoot 'check_hps_software.ps1')
    }
} finally { Pop-Location }
