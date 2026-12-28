"""Opt-in live ADC supervisor. Requires a qualified ADC image and aware driver.

Stream requests through audio_playback_owner preempt this process. The ADC
clock is continuous, so sample activity alone is not RF/video signal detection.
"""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import signal
import subprocess
import time
from hps.audio_playback_owner import publish
from hps.audio_web import Settings, audio_resampler, decoder_resampler, ethadc_enabled
from hps.fpga_core import DEFAULT_ACTIVE_FILE, is_pal_core, read_active_core
from hps.rf_source_owner import adc_lease, next_session, priority_waiting
from hps.vbi_decoder import parse_vbi_sysfs

AUDIO_MODE_PATH = Path('/sys/class/misc/endgame-audio-return/device/audio_mode')
VBI_PATH = Path('/sys/class/misc/endgame-audio-return/device/vbi')


def set_hdmi_audio_mode(mode, path=AUDIO_MODE_PATH, timeout=2.0):
    """Switch FPGA audio_mode_csr (0=44.1k LPCM, 2=44.1k IEC 61937 DTS, 3=48k IEC 61937 AC-3) and wait for ADV7513 apply."""
    if not path.exists():
        if mode != 0:
            raise RuntimeError('HDMI bitstream mode requires audio_mode sysfs support')
        return
    try:
        req, applied, busy = map(int, path.read_text().split())
        if req == mode and applied == mode and busy == 0:
            return
    except (OSError, ValueError):
        pass
    path.write_text(f'{mode}\n')
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        req, applied, busy = map(int, path.read_text().split())
        if req == mode and applied == mode and busy == 0:
            return
        time.sleep(0.02)
    raise TimeoutError(f'Timed out waiting for HDMI audio_mode={mode} apply')


class TrackProbe:
    """Read cumulative input-field, EFM section, and auto-detect flags."""
    FLAG_DTS_DETECTED = 1
    FLAG_AC3_LOCKED = 2
    FLAG_AC3_ABSENT = 4
    FLAG_EFM_ABSENT = 8

    def __init__(self, session=None, vbi_path=VBI_PATH, *, pal=False):
        self.pal = bool(pal)
        self.selected = None
        self.ac3_checked = self.pal
        self.vbi_path = vbi_path
        self._last_cav_frame = None
        self._cav_still_hits = 0
        self.start_session(session)

    def start_session(self, session):
        # The evidence counters belong to the decoder. The selected track
        # belongs to the input and survives a retry or a resampler change.
        self.session = session
        self.previous = (0, 0, 0)
        self.no_fields = 0
        self.no_digital = 0
        self.no_ac3 = 0
        self._last_cav_frame = None
        self._cav_still_hits = 0

    def reset_disc(self):
        self.selected = None
        # PAL LaserDiscs never carried 2.88 MHz AC-3 RF; skip the AC-3 probe on PAL cores.
        self.ac3_checked = self.pal
        self.no_fields = 0
        self.no_digital = 0
        self.no_ac3 = 0
        self._last_cav_frame = None
        self._cav_still_hits = 0

    def _vbi_inhibits_fast_reject(self):
        """Inhibit fast audio absence decisions during disc Lead-In, Lead-Out, Picture Stop, or CAV Still."""
        if self.vbi_path is None:
            return False
        try:
            vbi = parse_vbi_sysfs(self.vbi_path.read_text())
        except OSError:
            return False
        if not vbi or not vbi.get('present'):
            return False
        if vbi.get('lead_in') or vbi.get('lead_out') or vbi.get('pic_stop'):
            return True
        cav = vbi.get('cav_frame')
        if cav is not None:
            if self._last_cav_frame == cav:
                self._cav_still_hits += 1
            else:
                self._last_cav_frame = cav
                self._cav_still_hits = 0
            if self._cav_still_hits >= 1:
                return True
        else:
            self._last_cav_frame = None
            self._cav_still_hits = 0
        return False

    def switch(self, path, source, preference='digital'):
        try:
            parts = list(map(int, path.read_text().split()))
            if len(parts) == 4:
                session, seq, fields, sections = parts
                flags = 0
            elif len(parts) == 5:
                session, seq, fields, sections, flags = parts
            else:
                return False
        except (FileNotFoundError, ValueError):
            return False
        old_seq, old_fields, old_sections = self.previous
        if session != self.session or seq <= old_seq:
            return False
        self.previous = seq, fields, sections
        if fields < old_fields or sections < old_sections:
            self.no_fields = self.no_digital = self.no_ac3 = 0
            return False

        dts_detected = bool(flags & self.FLAG_DTS_DETECTED)
        ac3_locked = bool(flags & self.FLAG_AC3_LOCKED)
        ac3_absent = bool(flags & self.FLAG_AC3_ABSENT)
        efm_absent = bool(flags & self.FLAG_EFM_ABSENT)
        field_count = fields - old_fields
        vbi_inhibit = self._vbi_inhibits_fast_reject() if (ac3_absent or efm_absent) else False

        # Immediate DTS-LD handoff inside digital EFM (protects against 14-bit hiss!)
        if source == 'digital' and dts_detected and preference in ('digital', 'auto'):
            self.selected = 'dts'
            return True
        if source == 'ac3' and ac3_locked and preference == 'auto':
            self.selected = 'ac3'
            self.no_ac3 = 0
        # Fast-reject AC-3 when 2.88 MHz QPSK carrier is clearly absent over active programme video.
        if (preference == 'auto' and self.selected is None and source == 'ac3' and
                ac3_absent and not ac3_locked and not vbi_inhibit and field_count > 0 and fields >= 18):
            self.ac3_checked = True
            return True
        digital_present = source == 'digital' and sections > old_sections and not dts_detected
        if digital_present:
            self.selected = 'digital'
        # Fast-reject Digital EFM on analog-only discs once active programme video confirms no EFM carrier.
        if (self.selected is None and source == 'digital' and efm_absent and
                not digital_present and not dts_detected and not vbi_inhibit and field_count > 0 and fields >= 30):
            self.selected = 'analog'
            return True
        if seq > old_seq + 2:
            self.no_fields = self.no_digital = self.no_ac3 = 0
            return False
        dts_present = source == 'dts' and sections > old_sections
        active_audio = digital_present or dts_present or (source == 'ac3' and ac3_locked)
        self.no_fields = self.no_fields + 1 if field_count == 0 and not active_audio else 0
        if self.no_fields >= 3:
            was_auto_ac3 = (preference == 'auto' and source == 'ac3' and old_fields > 0)
            self.reset_disc()
            default_auto_source = 'digital' if self.pal else 'ac3'
            return was_auto_ac3 or (source != (default_auto_source if preference == 'auto' else preference))
        # Auto mode: probe AC-3 for 3 s of active video before moving to Digital/DTS/Analog.
        if preference == 'auto' and self.selected is None and source == 'ac3' and field_count >= 20:
            self.no_ac3 += 1
            if self.no_ac3 >= 3:
                self.ac3_checked = True
                return True
            return False
        # Only search for an analog-only disc before a track is established.
        # A paused player can keep supplying fields while EFM stops entirely.
        searching = self.selected is None and source == 'digital' and field_count >= 20
        self.no_digital = self.no_digital + 1 if searching else 0
        if self.no_digital >= 5:
            self.selected = 'analog'
            return True
        return False


def stop_child(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=5)
    # The driver's exclusive-device release forces source OFF even after kill.


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--enable-adc', action='store_true', required=True,
                        help='Enable only after physical ADC bring-up passes')
    parser.add_argument('--runtime', type=Path, required=True)
    parser.add_argument('--directory', type=Path, default=Path('/run/endgame-efm'))
    parser.add_argument('--binary', type=Path, default=Path('/run/endgame-analog-live/digital-adc'))
    parser.add_argument('--analog-binary', type=Path, default=Path('/run/endgame-analog-live/analog-adc'))
    parser.add_argument('--ac3-binary', type=Path, default=Path('/run/endgame-analog-live/ac3-adc'))
    parser.add_argument('--dts-binary', type=Path, default=Path('/run/endgame-analog-live/dts-adc'))
    parser.add_argument('--active-core-file', type=Path, default=DEFAULT_ACTIVE_FILE)
    parser.add_argument('--settings', type=Path)
    args = parser.parse_args()
    settings = args.settings or args.runtime.with_name('settings.json')
    pal_active = is_pal_core(read_active_core(args.active_core_file))
    stopping = False
    def stop(*_):
        nonlocal stopping
        stopping = True
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    args.directory.mkdir(parents=True, exist_ok=True)
    probe = TrackProbe(pal=pal_active)
    last_preference = None
    while not stopping:
        with adc_lease(args.runtime) as acquired, ExitStack() as decoder:
            if acquired and not stopping:
                child = None
                session = None
                failed = False
                source = 'digital'
                preference = 'digital'
                hdmi_mode = 0
                try:
                    saved = Settings(settings)
                    preference = saved.preference
                    ac3_output = saved.ac3_output
                    dts_output = saved.dts_output
                    analog_cx = saved.analog_cx
                    analog_channel = saved.analog_channel
                    lip_sync_ms = saved.lip_sync_ms
                    if preference != last_preference:
                        probe.reset_disc()
                        last_preference = preference
                    if preference == 'auto':
                        if probe.selected is not None:
                            source = probe.selected
                        else:
                            source = 'digital' if probe.ac3_checked else 'ac3'
                        fallback = probe.selected in ('analog', 'dts')
                    elif preference == 'digital':
                        fallback = probe.selected in ('analog', 'dts')
                        source = probe.selected if fallback else 'digital'
                    else:
                        fallback = False
                        source = preference
                    if source == 'ac3' and ac3_output == 'bitstream':
                        hdmi_mode = 3
                    elif source == 'dts' and dts_output == 'bitstream':
                        hdmi_mode = 2
                    else:
                        hdmi_mode = 0
                    set_hdmi_audio_mode(hdmi_mode)
                    mode = decoder.enter_context(decoder_resampler(saved, source, args.runtime))
                    session = next_session(args.runtime)
                    probe.start_session(session)
                    evidence = args.directory/'adc.track'
                    ready = args.directory/'adc.ready'
                    audio_ctrl = args.directory/'audio.ctrl'
                    audio_tel = args.directory/'audio.telemetry'
                    ready.unlink(missing_ok=True)
                    audio_tel.unlink(missing_ok=True)
                    latest = Settings(settings)
                    analog_channel = latest.analog_channel
                    lip_sync_ms = latest.lip_sync_ms
                    tmp_ctrl = args.directory/f'audio.ctrl.{os.getpid()}.tmp'
                    tmp_ctrl.write_text(f'analog_channel={analog_channel}\nlip_sync_ms={lip_sync_ms}\n')
                    os.replace(tmp_ctrl, audio_ctrl)
                    env = dict(os.environ, ENDGAME_RF_MODE='adc',
                               ENDGAME_ANALOG_RESAMPLER=mode,
                               ENDGAME_DIGITAL_RESAMPLER=mode,
                               ENDGAME_AC3_OUTPUT=ac3_output,
                               ENDGAME_DTS_OUTPUT=dts_output,
                               ENDGAME_ANALOG_CX=analog_cx,
                               ENDGAME_ANALOG_CHANNEL=analog_channel,
                               ENDGAME_LIP_SYNC_MS=str(lip_sync_ms),
                               ENDGAME_AUDIO_CTRL=str(audio_ctrl),
                               ENDGAME_AUDIO_TELEMETRY=str(audio_tel),
                               ENDGAME_ADC_EVIDENCE=str(evidence),
                               ENDGAME_RF_SAMPLES=str(7200*40000000),
                               LD_LIBRARY_PATH=str(args.directory/'lib'))
                    # Fixed names bound /run disk usage across repeated restarts.
                    log_path = args.directory/'adc.consumer.log'
                    if log_path.exists():
                        os.replace(log_path, args.directory/'adc.previous.log')
                    with log_path.open('w') as log:
                        if source == 'analog':
                            binary = args.analog_binary
                            pal_coeff = binary.parent / 'coeff_pal.bin'
                            coeff_bin = pal_coeff if (pal_active and pal_coeff.is_file()) else (binary.parent / 'coeff.bin')
                            inputs = [str(coeff_bin), str(binary.parent / 'coeff.txt')]
                        elif source == 'ac3':
                            binary = args.ac3_binary
                            inputs = [str(binary.parent/name) for name in ('coeff.bin', 'coeff.txt')]
                        elif source == 'dts':
                            binary = args.dts_binary
                            inputs = ['/dev/null', '/dev/null']
                        else:
                            binary = args.binary
                            inputs = ['/dev/null', '/dev/null']
                        command = [str(binary), str(session), str(session), '39900000', str(ready), *inputs]
                        child = subprocess.Popen(command, env=env, cwd=args.directory,
                                                 stdout=log, stderr=subprocess.STDOUT)
                        deadline = time.monotonic()+10
                        while child.poll() is None:
                            if stopping or priority_waiting(args.runtime):
                                break
                            current = Settings(settings)
                            if current.preference != preference:
                                break
                            if source == 'ac3' and current.ac3_output != ac3_output:
                                break
                            if source == 'dts' and current.dts_output != dts_output:
                                break
                            if source == 'analog' and current.analog_cx != analog_cx:
                                break
                            if audio_resampler(current, source, ethadc_enabled()) != mode:
                                break
                            if current.analog_channel != analog_channel or current.lip_sync_ms != lip_sync_ms:
                                analog_channel = current.analog_channel
                                lip_sync_ms = current.lip_sync_ms
                                tmp_ctrl = args.directory/f'audio.ctrl.{os.getpid()}.tmp'
                                tmp_ctrl.write_text(f'analog_channel={analog_channel}\nlip_sync_ms={lip_sync_ms}\n')
                                os.replace(tmp_ctrl, audio_ctrl)
                            if not ready.exists() and time.monotonic()>deadline:
                                raise TimeoutError('ADC consumer startup')
                            if preference in ('digital', 'auto') and ready.exists() and probe.switch(evidence, source, preference):
                                break
                            if source == 'dts' and preference in ('digital', 'auto'):
                                message = 'Auto-detected DTS-LD track inside EFM digital stream.'
                            elif fallback and source == 'analog':
                                message = 'Using analog audio because no digital track was decoded.'
                            elif preference == 'auto' and probe.selected is None:
                                message = f'Auto-detecting audio format (probing {source})…'
                            else:
                                message = f'Listening to live ADC with the {source} audio decoder.'
                            publish(args.runtime, source=source, rf_source='adc', preference=preference, session=session,
                                    analog_resampler=mode if (source == 'analog' or (source == 'ac3' and ac3_output == 'stereo')) else None,
                                    resampler=mode if source == 'digital' else None,
                                    automatic_fallback=preference in ('digital', 'auto'), fallback=fallback,
                                    phase='running' if ready.exists() else 'starting',
                                    message=message)
                            time.sleep(.10 if (preference in ('digital', 'auto') and probe.selected is None) else .25)
                        if child.poll() not in (None, 0):
                            raise RuntimeError('ADC consumer exited; see adc.consumer.log')
                except Exception as error:
                    failed = True
                    publish(args.runtime, source=source, rf_source='adc', preference=preference, session=session,
                            phase='error', message=str(error))
                finally:
                    if child is not None:
                        stop_child(child)
                    if hdmi_mode != 0:
                        try:
                            set_hdmi_audio_mode(0)
                        except (OSError, TimeoutError, ValueError):
                            pass
                    if not failed:
                        publish(args.runtime, source=source, rf_source='adc', preference=preference,
                                session=session, phase='idle', message='ADC capture stopped; RF ownership released.')
        # Backoff bounds failed-start retries and yields promptly to replay.
        for _ in range(10):
            if stopping:
                break
            time.sleep(.1)


if __name__ == '__main__':
    main()
