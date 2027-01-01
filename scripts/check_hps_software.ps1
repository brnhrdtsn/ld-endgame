$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$prevPythonPath = $env:PYTHONPATH
Push-Location $projectRoot
try {
    $env:PYTHONPATH = @(
        (Join-Path $projectRoot 'hps'),
        (Join-Path $projectRoot 'host'),
        $projectRoot
    ) -join [System.IO.Path]::PathSeparator

    $suites = @(
        # Active DE25 HPS dashboard, audio ownership, EFM/RF streaming & ETHADC tests
        'hps.test_audio_web',
        'hps.test_rf_eq_solver',
        'hps.test_rf_standard_detect',
        'hps.test_audio_selection',
        'hps.test_vbi_decoder',
        'hps.test_cea608_decoder',
        'hps.test_teletext_decoder',
        'hps.test_disc_health',
        'hps.test_audio_playback_owner',
        'hps.test_efm_consumer_result',
        'hps.test_efm_rf_network',
        'hps.test_rf_capture_export',
        'hps.test_rf_ethadc',
        'hps.test_rf_extent',
        'hps.test_rf_live_pack_vectors',
        'hps.test_rf_replay',
        'hps.test_rf_snapshot',
        'hps.test_rf_stream_backend',
        'hps.test_startup_contract',
        # Preserved legacy HPS capture/bringup tests
        'hps.test_capture',
        'hps.test_linux_backend',
        'hps.test_bringup',
        # Active host RF wire, streaming, transfer, and recording tests
        'host.test_rf_capture_wire',
        'host.test_rf_stream',
        'host.test_rf_stream_buffered',
        'host.test_rf_stream_send',
        'host.test_rf_transfer',
        'host.test_rf_send_trace',
        'host.test_record_rf',
        # Release packager & SD installer checks
        'deploy.test_deploy'
    )

    & python -m unittest @suites -v
    if ($LASTEXITCODE -ne 0) { throw 'HPS/host software unit tests failed' }
} finally {
    $env:PYTHONPATH = $prevPythonPath
    Pop-Location
}
