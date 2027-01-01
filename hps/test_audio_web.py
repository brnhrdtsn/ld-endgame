import http.client
from contextlib import closing
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch
from hps.audio_web import CpuMeters, Server, Settings, audio_resampler, ethadc_enabled
from hps.ethadc_control import EthadcControl

class WebTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / "settings.json"
        self.sysfs_dir = Path(self.tmp.name) / "sysfs"
        self.sysfs_dir.mkdir(parents=True, exist_ok=True)
        self.settings = Settings(self.path)
        self.server = Server(
            ("127.0.0.1", 0),
            self.settings,
            sysfs_dir=self.sysfs_dir,
            core_firmware_dir=Path(self.tmp.name) / "fw",
            core_file=Path(self.tmp.name) / "state" / "fpga-core",
            core_active_file=Path(self.tmp.name) / "run" / "fpga-core",
        )
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.tmp.cleanup()

    def request(self, method, path, body=None, headers=None):
        with closing(http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=15)) as c:
            c.request(method, path, body=body, headers=headers or {})
            response = c.getresponse()
            return response.status, response.read()

    def post(self, data, **headers):
        return self.request("POST", "/api/preference", json.dumps(data),
                            {"Content-Type": "application/json", "X-Endgame-Token": self.server.token, **headers})

    def test_page_and_truthful_disconnected_status(self):
        code, body = self.request("GET", "/")
        self.assertEqual(code, 200)
        self.assertIn(b"ld-endgame", body)
        code, body = self.request("GET", "/api/status")
        s = json.loads(body)
        self.assertFalse(s["switching_available"])
        self.assertIsNone(s["selected"])
        self.assertIsNone(s["sources"]["analog"]["available"])
        self.assertEqual(s["token"], self.server.token)

    def test_wrong_host_rejected(self):
        for bad_host in ("other.invalid", "127.0.0.1/evil", "127.0.0.1?x=1", "user@127.0.0.1"):
            self.assertEqual(self.request("GET", "/api/status", headers={"Host": bad_host})[0], 403)
        code, body = self.request(
            "POST", "/api/preference", json.dumps({"preference": "analog"}),
            {"Content-Type": "application/json; charset=utf-8", "X-Endgame-Token": self.server.token},
        )
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["preference"], "analog")

    def test_ethadc_control_and_saved_receiver(self):
        path = self.path.parent / "ethadc.env"
        control = self.server.ethadc = EthadcControl(path)
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        def save(enabled, receiver, extra=None):
            return self.request("POST", "/api/ethadc", json.dumps(dict(enabled=enabled, receiver=receiver)),
                                headers | (extra or {}))[0]
        with patch.object(control, "_systemctl", return_value="dead") as service:
            self.assertFalse(control.status()["enabled"])
            for address in ("", "bad;cmd", "127.0.0.1\nETHADC_ENABLED=1", "127.0.0.1", "169.254.1.10", "224.0.0.1", "255.255.255.255"):
                self.assertEqual(save(True, address), 400)
            ip = "192.168.1.25"
            self.assertEqual(save(True, ip, {"Origin": "http://wrong.test"}), 403)
            self.assertEqual(save(True, ip, {"X-Endgame-Token": "bad"}), 403)
            self.assertFalse(path.exists())
            self.assertEqual(save(True, ip), 200)
            service.assert_any_call("--no-block", "restart")
            self.assertEqual(save(False, ip), 200)
            service.assert_any_call("stop")
            self.assertEqual(EthadcControl(path)._settings(), (False, ip))
            # Blank/comment lines are tolerated and corrupt files remain recoverable via POST.
            path.write_text("# comment\n\nETHADC_ENABLED=1\nETHADC_RECEIVER=192.168.1.25\n")
            self.assertEqual(EthadcControl(path)._settings(), (True, ip))
            path.write_text("CORRUPT_LINE_WITHOUT_EQUALS\n")
            self.assertEqual(self.request("GET", "/api/ethadc")[0], 503)
            self.assertEqual(save(False, ip), 200)
            self.assertEqual(EthadcControl(path)._settings(), (False, ip))
        page = self.request("GET", "/")[1]
        self.assertIn(b"Receiver IPv4 address", page)
        self.assertNotIn(b"50 MB", page)

    def test_rate_request_and_applied_status_are_independent(self):
        rate = Mock()
        self.server.video_rate_path = rate
        rate.read_text.return_value = '0 0\n'
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        def set_rate(value, **extra):
            return self.request("POST", "/api/video-rate", json.dumps({"field_rate": value}), headers | extra)
        self.assertEqual(set_rate(1, Origin="http://other.invalid")[0], 403)
        self.assertEqual(set_rate(True)[0], 400)
        self.assertEqual(set_rate(2)[0], 400)
        rate.write_text.assert_not_called()
        rate.read_text.side_effect = ['0 0\n', '1 0\n']
        code, response = set_rate(1)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(response), {"requested": 1, "applied": 0})
        rate.write_text.assert_called_once_with('1\n')
        rate.read_text.side_effect = ['0 0\n', '0 0\n']
        self.assertEqual(set_rate(1)[0], 503)
        rate.read_text.side_effect = FileNotFoundError()
        self.assertEqual(set_rate(0)[0], 409)

    def test_persistence(self):
        self.assertEqual(self.post({"preference": "analog"})[0], 200)
        self.assertEqual(Settings(self.path).preference, "analog")
        self.assertEqual(self.post({"preference": "ac3"})[0], 200)
        self.assertEqual(Settings(self.path).preference, "ac3")
        self.assertFalse(self.path.with_name("settings.json.tmp").exists())

    def test_rf_correction_switch(self):
        reg = self.server.rf_correction_path = Mock()
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        def set_enabled(value, **extra):
            return self.request("POST", "/api/rf-correction", json.dumps({"enabled": value}), headers | extra)
        self.assertEqual(set_enabled(True, Origin="http://other.invalid")[0], 403)
        self.assertEqual(set_enabled(True, **{"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(set_enabled(1)[0], 400)
        self.assertEqual(self.request("POST", "/api/rf-correction",
                                      json.dumps({"enabled": True, "extra": 1}), headers)[0], 400)
        reg.read_text.side_effect = FileNotFoundError()
        self.assertIsNone(json.loads(self.request("GET", "/api/status")[1])["rf_correction"])
        self.assertEqual(set_enabled(True)[0], 409)
        reg.write_text.assert_not_called()
        reg.read_text.side_effect = ["0 0", "1 0", "1 1", "1 1", "0 0"]
        self.assertEqual(json.loads(set_enabled(True)[1]), {"requested": 1, "applied": 0})
        self.assertEqual(json.loads(self.request("GET", "/api/status")[1])["rf_correction"]["applied"], 1)
        self.assertEqual(json.loads(set_enabled(False)[1]), {"requested": 0, "applied": 0})
        self.assertEqual([c.args[0] for c in reg.write_text.call_args_list], ["1\n", "0\n"])
        reg.read_text.side_effect = ["0 0", "0 0"]
        self.assertEqual(set_enabled(True)[0], 503)
        reg.read_text.side_effect = ["0 0"]
        reg.write_text.side_effect = OSError("io error")
        self.assertEqual(set_enabled(True)[0], 503)

    def test_reject_invalid_requests_without_mutation(self):
        for value in ({}, {"preference": "mpeg"}, {"preference": []}, [],
                      {"preference": "analog", "command": "play"}):
            self.assertEqual(self.post(value)[0], 400)
        self.assertEqual(self.post({"preference": "analog"}, **{"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.post({"preference": "analog"}, Origin="http://other.invalid")[0], 403)
        self.assertEqual(self.request("GET", "/../../AGENTS.md")[0], 404)
        self.assertEqual(self.settings.preference, "digital")
        self.assertFalse(self.path.exists())

    def test_cpu_meters_use_core_deltas_and_exclude_guest_and_wait(self):
        clock = Mock(return_value=0)
        stat = self.path.parent / "stat"
        stat.write_text("cpu0 100 0 0 10 0 0 0 0 20 0\ncpu1 0 0 0 100 0 0 0 0 0 0\n")
        meters = CpuMeters(stat, clock)
        self.assertEqual(meters.sample(), {"0": None, "1": None})
        clock.return_value = 2
        stat.write_text("cpu0 130 0 10 60 10 0 0 0 40 0\ncpu1 0 0 0 200 0 0 0 0 0 0\n")
        self.assertEqual(meters.sample(), {"0": 40, "1": 0})
        stat.unlink()
        self.assertEqual(meters.sample(), {"0": 40, "1": 0})
        clock.return_value = 4
        self.assertEqual(meters.sample(), {})

    def test_digital_resampler(self):
        self.path.write_text('{"version":1,"preference":"analog"}')
        self.assertEqual(Settings(self.path).resampler, "best")
        self.post({"preference": "analog"})
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        for mode in ("medium", "cubic", "best", "cubic"):
            code, body = self.request("POST", "/api/resampler", json.dumps({"resampler": mode}), headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body)["resampler"], mode)
            self.assertEqual(Settings(self.path).preference, "analog")
        self.post({"preference": "digital"})
        for invalid in ("linear", None, []):
            code, _ = self.request("POST", "/api/resampler", json.dumps({"resampler": invalid}), headers)
            self.assertEqual(code, 400)
        self.assertEqual(Settings(self.path).resampler, "cubic")

    def test_analog_resampler_is_independent(self):
        self.path.write_text('{"version":1,"preference":"digital","resampler":"cubic"}')
        self.server.settings = Settings(self.path)
        self.assertEqual(self.server.settings.analog_resampler, "best")
        headers = {"Content-Type":"application/json","X-Endgame-Token":self.server.token}
        for value in ("medium", "cubic", "best"):
            code, body = self.request("POST", "/api/resampler", json.dumps({"analog_resampler": value}), headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body)["analog_resampler"], value)
            saved = Settings(self.path)
            self.assertEqual((saved.analog_resampler, saved.resampler, saved.preference), (value, "cubic", "digital"))
        for body in ({"analog_resampler": "invalid"}, {"resampler": "best", "analog_resampler": "medium"}):
            self.assertEqual(self.request("POST", "/api/resampler", json.dumps(body), headers)[0], 400)

    def test_disk_failure_keeps_previous_setting(self):
        self.post({"preference": "analog"})
        with patch("hps.audio_web.os.replace", side_effect=OSError("disk full")):
            self.assertEqual(self.post({"preference": "digital"})[0], 503)
        self.assertEqual(self.settings.preference, "analog")
        self.assertEqual(Settings(self.path).preference, "analog")

    def test_ethadc_selects_cubic_without_overwriting_either_preference(self):
        path = self.path.parent / "ethadc.env"
        control = self.server.ethadc = EthadcControl(path)
        self.settings.save(resampler="medium", analog_resampler="best")
        with patch.object(control, "_systemctl", return_value="auto-restart"):
            for enabled in (False, True, False):
                control.apply(dict(enabled=enabled, receiver="192.168.1.20"))
                status = json.loads(self.request("GET", "/api/status")[1])
                self.assertEqual(status["ethadc_cubic"], enabled)
                saved = Settings(self.path)
                self.assertEqual((saved.resampler, saved.analog_resampler), ("medium", "best"))
                modes = [audio_resampler(saved, source, ethadc_enabled(path)) for source in ("digital", "analog")]
                self.assertEqual(modes, ["cubic", "cubic"] if enabled else ["medium", "best"])

    def test_bad_persistent_configuration_fails_explicitly(self):
        self.path.write_text('{"version":1,"preference":"unknown"}')
        with self.assertRaises(ValueError): Settings(self.path)

    def test_capture_routes_require_valid_token_origin_and_body(self):
        capture = Mock()
        capture.status.return_value = dict(phase='idle', supported=True)
        self.server.capture = capture
        def trigger(body='{}', **headers):
            return self.request('POST', '/api/rf/capture', body,
                {'Content-Type':'application/json','X-Endgame-Token':self.server.token,**headers})[0]
        with patch.object(self.settings, 'status', return_value=dict(state='Running',rf_source='adc')):
            self.assertEqual(trigger(**{'X-Endgame-Token':'wrong'}),403)
            self.assertEqual(trigger(Origin='http://other.invalid'),403)
            self.assertEqual(trigger('{"path":"/etc/passwd"}'),400)
            capture.start.assert_not_called()
            self.assertEqual(trigger(),202)
            capture.start.assert_called_once()
        self.assertEqual(trigger(),409)  # Disconnected playback cannot trigger.

    def test_capture_busy_conflict_and_default_disabled(self):
        code, body = self.request('GET','/api/rf/status')
        self.assertEqual(code,200)
        self.assertFalse(json.loads(body)['can_capture'])
        capture = Mock()
        capture.status.return_value = dict(phase='exporting',supported=True,message='Transferring')
        self.server.capture=capture
        with patch.object(self.settings,'status',return_value=dict(state='Running',rf_source='adc')):
            code, body=self.request('POST','/api/rf/capture','{}',
                {'Content-Type':'application/json','X-Endgame-Token':self.server.token})
            self.assertEqual(code,409)
            capture.start.assert_not_called()

    def test_video_dnr_controls_validate_and_roundtrip(self):
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertIsNone(status["video_dnr"])
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        self.assertEqual(self.request("POST", "/api/video-dnr", '{"y_mode":2,"c_mode":2}', headers)[0], 409)

        dnr_path = self.path.parent / "video_dnr"
        dnr_path.write_text("0 0 0 0 0 0 0 0 0 0\n")
        self.server.video_dnr_path = dnr_path
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["video_dnr"], dict(y_requested=0, c_requested=0, y_applied=0, c_applied=0,
                                                   dehalo_requested=0, dehalo_applied=0,
                                                   rf_mtf_requested=0, rf_mtf_applied=0,
                                                   ire0_requested=0, ire0_applied=0))

        # Validation checks
        for bad in ('{"y_mode":4,"c_mode":0}', '{"y_mode":true,"c_mode":0}', '{"y_mode":1}',
                    '{"y_mode":-1,"c_mode":0}', '{"y_mode":0,"c_mode":0,"dehalo_mode":4}',
                    '{"y_mode":0,"c_mode":0,"dehalo_mode":true}',
                    '{"y_mode":0,"c_mode":0,"rf_mtf_mode":2}',
                    '{"y_mode":0,"c_mode":0,"rf_mtf_mode":true}',
                    '{"y_mode":0,"c_mode":0,"ire0_mode":2}',
                    '{"y_mode":0,"c_mode":0,"ire0_mode":true}'):
            self.assertEqual(self.request("POST", "/api/video-dnr", bad, headers)[0], 400)

        # Simulate kernel driver updating all 10 fields on write
        orig_write = Path.write_text
        def fake_sysfs_write(p, text, *a, **kw):
            if p == dnr_path:
                parts = text.strip().split()
                y, c = parts[0], parts[1]
                dh = parts[2] if len(parts) > 2 else "0"
                mtf = parts[3] if len(parts) > 3 else "0"
                ire0 = parts[4] if len(parts) > 4 else "0"
                return orig_write(p, f"{y} {c} {y} {c} {dh} {dh} {mtf} {mtf} {ire0} {ire0}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)
        with patch.object(Path, "write_text", fake_sysfs_write):
            code, body = self.request("POST", "/api/video-dnr",
                                      '{"y_mode":2,"c_mode":3,"dehalo_mode":2,"rf_mtf_mode":1,"ire0_mode":1}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), dict(y_requested=2, c_requested=3, y_applied=2, c_applied=3,
                                                    dehalo_requested=2, dehalo_applied=2,
                                                    rf_mtf_requested=1, rf_mtf_applied=1,
                                                    ire0_requested=1, ire0_applied=1))
            # Partial POST omitting optional fields must preserve existing dehalo/rf_mtf/ire0!
            code, body = self.request("POST", "/api/video-dnr", '{"y_mode":1,"c_mode":2}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), dict(y_requested=1, c_requested=2, y_applied=1, c_applied=2,
                                                    dehalo_requested=2, dehalo_applied=2,
                                                    rf_mtf_requested=1, rf_mtf_applied=1,
                                                    ire0_requested=1, ire0_applied=1))
            # Restore full values for persistence assertions below
            code, body = self.request("POST", "/api/video-dnr",
                                      '{"y_mode":2,"c_mode":3,"dehalo_mode":2,"rf_mtf_mode":1,"ire0_mode":1}', headers)
            self.assertEqual(code, 200)
        self.assertEqual(dnr_path.read_text().strip(), "2 3 2 3 2 2 1 1 1 1")

        # Persistence across reload & automatic hardware restore on Server startup
        reloaded = Settings(self.path)
        self.assertEqual((reloaded.dnr_y, reloaded.dnr_c, reloaded.dehalo, reloaded.rf_mtf, reloaded.ire0), (2, 3, 2, 1, 1))
        dnr_path.write_text("0 0 0 0 0 0 0 0 0 0\n")
        with patch.object(Path, "write_text", fake_sysfs_write):
            srv2 = Server(("127.0.0.1", 0), reloaded, video_dnr_path=dnr_path)
            srv2.server_close()
        self.assertEqual(dnr_path.read_text().strip(), "2 3 2 3 2 2 1 1 1 1")

        # Invalid persisted DNR/dehalo/rf_mtf/ire0 values fail explicitly
        self.path.write_text('{"version":1,"preference":"digital","dnr_y":4,"dnr_c":0}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)
        self.path.write_text('{"version":1,"preference":"digital","dnr_y":0,"dnr_c":0,"dehalo":4}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)
        self.path.write_text('{"version":1,"preference":"digital","dnr_y":0,"dnr_c":0,"rf_mtf":2}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)
        self.path.write_text('{"version":1,"preference":"digital","dnr_y":0,"dnr_c":0,"ire0":2}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)
        self.path.write_text('{"version":1,"preference":"digital","cti":4}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)

    def test_video_cti_controls_validate_and_roundtrip(self):
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertIsNone(status["video_cti"])
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        self.assertEqual(self.request("POST", "/api/video-cti", '{"cti_mode":2}', headers)[0], 409)

        cti_path = self.path.parent / "video_cti"
        cti_path.write_text("0 0\n")
        self.server.video_cti_path = cti_path
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["video_cti"], dict(requested=0, applied=0))

        for bad in ('{"cti_mode":4}', '{"cti_mode":-1}', '{"cti_mode":true}', '{}',
                    '{"cti_mode":2,"extra":1}', '{"cti_mode":2,"cas_mode":1}', '{"cas_mode":1}'):
            self.assertEqual(self.request("POST", "/api/video-cti", bad, headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-cti", '{"cti_mode":2}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/video-cti", '{"cti_mode":2}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        orig_write = Path.write_text
        def fake_cti_write(p, text, *a, **kw):
            if p == cti_path:
                m = text.strip()
                return orig_write(p, f"{m} {m}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)
        with patch.object(Path, "write_text", fake_cti_write):
            code, body = self.request("POST", "/api/video-cti", '{"cti_mode":2}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), dict(requested=2, applied=2))
        self.assertEqual(cti_path.read_text().strip(), "2 2")

        reloaded = Settings(self.path)
        self.assertEqual(reloaded.cti, 2)
        cti_path.write_text("0 0\n")
        with patch.object(Path, "write_text", fake_cti_write):
            srv2 = Server(("127.0.0.1", 0), reloaded, video_cti_path=cti_path)
            srv2.server_close()
        self.assertEqual(cti_path.read_text().strip(), "2 2")

        # Legacy settings.json containing removed "cas" key still loads cleanly and drops "cas" on save.
        self.path.write_text('{"version":1,"preference":"digital","cti":1,"cas":2}\n')
        legacy = Settings(self.path)
        self.assertEqual(legacy.cti, 1)
        legacy.save(cti=3)
        saved = json.loads(self.path.read_text())
        self.assertEqual(saved["cti"], 3)
        self.assertNotIn("cas", saved)

        # Dashboard HTML/JS no longer exposes Detail Recovery (CAS) UI.
        _, html = self.request("GET", "/")
        self.assertNotIn(b"dnr-cas", html)
        self.assertNotIn(b"Detail Recovery", html)

    def test_ac3_output_mode_persistence_and_validation(self):
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["ac3_output"], "stereo")
        self.assertIsNone(status["audio_mode"])

        am_path = self.path.parent / "audio_mode"
        am_path.write_text("3 3 0\n")
        self.server.audio_mode_path = am_path
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["audio_mode"], dict(requested=3, applied=3, busy=False))

        for bad in ('{"ac3_output":"dts"}', '{}', '{"ac3_output":"bitstream","extra":1}'):
            self.assertEqual(self.request("POST", "/api/ac3-output", bad, headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/ac3-output", '{"ac3_output":"bitstream"}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/ac3-output", '{"ac3_output":"bitstream"}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        code, body = self.request("POST", "/api/ac3-output", '{"ac3_output":"bitstream"}', headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["ac3_output"], "bitstream")
        self.assertEqual(Settings(self.path).ac3_output, "bitstream")

        code, body = self.request("POST", "/api/ac3-output", '{"ac3_output":"stereo"}', headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["ac3_output"], "stereo")
        self.assertEqual(Settings(self.path).ac3_output, "stereo")

        self.path.write_text('{"version":1,"preference":"ac3","ac3_output":"invalid"}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)

    def test_dts_output_mode_persistence_and_validation(self):
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["dts_output"], "stereo")
        self.assertIsNone(status["audio_mode"])

        am_path = self.path.parent / "audio_mode"
        am_path.write_text("2 2 0\n")
        self.server.audio_mode_path = am_path
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["audio_mode"], dict(requested=2, applied=2, busy=False))

        for bad in ('{"dts_output":"ac3"}', '{}', '{"dts_output":"bitstream","extra":1}'):
            self.assertEqual(self.request("POST", "/api/dts-output", bad, headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/dts-output", '{"dts_output":"bitstream"}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/dts-output", '{"dts_output":"bitstream"}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        code, body = self.request("POST", "/api/dts-output", '{"dts_output":"bitstream"}', headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["dts_output"], "bitstream")
        self.assertEqual(Settings(self.path).dts_output, "bitstream")

        code, body = self.request("POST", "/api/dts-output", '{"dts_output":"stereo"}', headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["dts_output"], "stereo")
        self.assertEqual(Settings(self.path).dts_output, "stereo")

        self.path.write_text('{"version":1,"preference":"dts","dts_output":"invalid"}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)

    def test_analog_cx_vbi_and_auto_preference(self):
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["analog_cx"], "auto")
        self.assertIsNone(status["vbi"])

        # Auto preference is accepted and persisted
        code, body = self.post({"preference": "auto"})
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["preference"], "auto")
        self.assertEqual(Settings(self.path).preference, "auto")

        # Analog CX mode validation & persistence
        for bad in ('{"analog_cx":"cx20"}', '{}', '{"analog_cx":"on","extra":1}'):
            self.assertEqual(self.request("POST", "/api/analog-cx", bad, headers)[0], 400)
        for mode in ("on", "off", "auto"):
            code, body = self.request("POST", "/api/analog-cx", json.dumps({"analog_cx": mode}), headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body)["analog_cx"], mode)
            self.assertEqual(Settings(self.path).analog_cx, mode)

        # VBI sysfs readback in /api/status
        vbi_path = self.path.parent / "vbi"
        vbi_path.write_text("0002 3f 8ae322 f0dd00 f0dd00 8dc000 87ffff 801ddd\n")
        self.server.vbi_path = vbi_path
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["vbi"]["disc_type"], "CLV")
        self.assertEqual(status["vbi"]["timecode"], "00:00:03.22")
        self.assertEqual(status["vbi"]["chapter"], 1)
        self.assertTrue(status["vbi"]["cx"])

        self.path.write_text('{"version":1,"preference":"auto","analog_cx":"invalid"}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)

    def test_track_probe_auto_and_dts_handoff(self):
        from hps.adc_live_owner import TrackProbe
        ev = self.path.parent / "adc.track"
        p = TrackProbe(10)
        # Auto mode: 3 s of active video without AC-3 -> moves to digital
        for seq in range(1, 4):
            ev.write_text(f"10 {seq} {seq * 60} 0 0\n")
            switched = p.switch(ev, "ac3", "auto")
            self.assertEqual(switched, seq == 3)
        self.assertTrue(p.ac3_checked)
        self.assertIsNone(p.selected)
        # Digital detects DTS syncword -> immediate switch to dts!
        p.start_session(11)
        ev.write_text("11 1 60 10 1\n")
        self.assertTrue(p.switch(ev, "digital", "auto"))
        self.assertEqual(p.selected, "dts")
        # Disc stop (3 s of 0 fields) resets probe cleanly
        p.start_session(12)
        for seq in range(1, 4):
            ev.write_text(f"12 {seq} 0 0 0\n")
            switched = p.switch(ev, "dts", "auto")
            self.assertEqual(switched, seq == 3)
        self.assertIsNone(p.selected)
        self.assertFalse(p.ac3_checked)

    def test_video_deint_status_and_reset(self):
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertIsNone(status["video_deint"])
        self.assertEqual(self.request("POST", "/api/video-deint/reset", "{}", headers)[0], 409)

        deint_path = self.path.parent / "video_deint"
        self.server.video_deint_path = deint_path

        deint_path.write_text("0 0 0 0 0\n")
        self.assertEqual(json.loads(self.request("GET", "/api/status")[1])["video_deint"],
                         dict(active=False, mode="idle", cadence_locked=False, film_request=False, bwdif_fallbacks=0))

        deint_path.write_text("1 1 1 1 7\n")
        self.assertEqual(json.loads(self.request("GET", "/api/status")[1])["video_deint"],
                         dict(active=True, mode="ivtc", cadence_locked=True, film_request=True, bwdif_fallbacks=7))

        deint_path.write_text("1 0 0 0 12\n")
        self.assertEqual(json.loads(self.request("GET", "/api/status")[1])["video_deint"],
                         dict(active=True, mode="bwdif", cadence_locked=False, film_request=False, bwdif_fallbacks=12))

        deint_path.write_text("bad data\n")
        self.assertIsNone(json.loads(self.request("GET", "/api/status")[1])["video_deint"])

        # CSRF, origin, and payload validation
        deint_path.write_text("1 1 1 1 7\n")
        self.assertEqual(self.request("POST", "/api/video-deint/reset", '{"extra":1}', headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-deint/reset", "{}",
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/video-deint/reset", "{}",
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        orig_write = Path.write_text
        written = []
        def fake_deint_write(p, text, *a, **kw):
            if p == deint_path:
                written.append(text)
                return orig_write(p, "1 1 1 1 0\n", *a, **kw)
            return orig_write(p, text, *a, **kw)
        with patch.object(Path, "write_text", fake_deint_write):
            code, body = self.request("POST", "/api/video-deint/reset", "{}", headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body),
                             dict(active=True, mode="ivtc", cadence_locked=True, film_request=True, bwdif_fallbacks=0))
        self.assertEqual(written, ["0\n"])

        with patch.object(Path, "write_text", side_effect=OSError("io error")):
            self.assertEqual(self.request("POST", "/api/video-deint/reset", "{}", headers)[0], 503)

        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b"Deinterlacer", page)
        self.assertIn(b"BWDIF fallbacks", page)
        self.assertIn(b"reset-bwdif", page)
        self.assertIn(b"/api/video-deint/reset", js)

    def test_video_osd_controls_and_renderer(self):
        from hps.osd_renderer import format_osd_rows, encode_osd_cells, render_osd_payload

        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertIsNone(status["video_osd"])
        self.assertEqual(self.request("POST", "/api/video-osd", '{"enabled":true}', headers)[0], 409)

        osd_path = self.path.parent / "video_osd"
        cells_path = self.path.parent / "video_osd_cells"
        vbi_path = self.path.parent / "vbi"
        deint_path = self.path.parent / "video_deint"
        dnr_path = self.path.parent / "video_dnr"
        cti_path = self.path.parent / "video_cti"
        osd_path.write_text("0 0\n")
        cells_path.write_text("")
        vbi_path.write_text("0010 3f 8dc000 f0dd01 80e234 8ae514 802ddd 87ffff\n")
        deint_path.write_text("1 1 1 1 0\n")
        dnr_path.write_text("1 2 1 2 1 1 0 0 0 0\n")
        cti_path.write_text("2 2\n")
        self.server.video_osd_path = osd_path
        self.server.video_osd_cells_path = cells_path
        self.server.web_address_fn = lambda: "198.51.100.42:8080"
        self.server.vbi_path = vbi_path
        self.server.video_deint_path = deint_path
        self.server.video_dnr_path = dnr_path
        self.server.video_cti_path = cti_path

        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["video_osd"], dict(requested=0, applied=0))

        for bad in ('{"enabled":1}', '{"enabled":"yes"}', '{}', '{"enabled":true,"extra":1}'):
            self.assertEqual(self.request("POST", "/api/video-osd", bad, headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-osd", '{"enabled":true}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/video-osd", '{"enabled":true}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        orig_write = Path.write_text
        order = []
        def fake_osd_write(p, text, *a, **kw):
            if p == cells_path:
                order.append("cells")
                return orig_write(p, text, *a, **kw)
            if p == osd_path:
                order.append("en:" + text.strip())
                v = text.strip()
                return orig_write(p, f"{v} {v}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_osd_write):
            code, body = self.request("POST", "/api/video-osd", '{"enabled":true}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), dict(requested=1, applied=1))
        # Cells must be populated BEFORE enabling the overlay so the first frame never flashes stale RAM.
        self.assertEqual(order, ["cells", "en:1"])
        payload = cells_path.read_text()
        lines = payload.splitlines()
        self.assertEqual(len(lines), 4)
        self.assertEqual(len(lines[0]), len(lines[1]))
        self.assertEqual(lines[2], "")
        self.assertEqual(len(lines[3]), 40)  # 20 right-aligned idle subtitle cells
        # Decode cells and verify expected CLV / CH / CX / IVTC / DNR strings & valid attr bytes
        decoded = []
        for idx, ln in enumerate(lines):
            self.assertEqual(len(ln) % 2, 0)
            chars = []
            allowed = "4567" if idx < 2 else "0123"
            for i in range(0, len(ln), 2):
                self.assertIn(ln[i], allowed)
                self.assertTrue(0x20 <= ord(ln[i + 1]) <= 0x7F)
                chars.append(ln[i + 1])
            decoded.append("".join(chars))
        self.assertIn("CLV", decoded[0])
        self.assertIn("CH 02", decoded[0])
        self.assertIn("CX", decoded[0])
        self.assertIn("IVTC 0 FB", decoded[1])
        self.assertIn("DNR Y1 C2 DH1 CTI2", decoded[1])
        self.assertEqual(decoded[3], "  198.51.100.42:8080")

        # Verify persistence + Server startup restore writes cells before enabling
        reloaded = Settings(self.path)
        self.assertTrue(reloaded.osd)
        osd_path.write_text("0 0\n")
        order.clear()
        with patch.object(Path, "write_text", fake_osd_write):
            srv2 = Server(("127.0.0.1", 0), reloaded,
                          video_osd_path=osd_path, video_osd_cells_path=cells_path,
                          vbi_path=vbi_path, video_deint_path=deint_path,
                          web_address_fn=lambda: "198.51.100.42:8080")
            srv2.server_close()
        self.assertEqual(order, ["cells", "en:1"])

        # Verify startup STILL populates Row 3 IP subtitle even when status OSD is disabled
        reloaded.save(osd=False)
        osd_path.write_text("0 0\n")
        order.clear()
        with patch.object(Path, "write_text", fake_osd_write):
            srv3 = Server(("127.0.0.1", 0), reloaded,
                          video_osd_path=osd_path, video_osd_cells_path=cells_path,
                          vbi_path=vbi_path, video_deint_path=deint_path,
                          web_address_fn=lambda: None)
            srv3.server_close()
        self.assertEqual(order, ["cells"])
        self.assertIn("Waiting for IP...", "".join(cells_path.read_text().splitlines()[3][1::2]))
        reloaded.save(osd=True)

        # Verify CAV + BWDIF + AC-3 5.1 formatting
        rows_cav = format_osd_rows(
            dict(present=True, disc_type="CAV", cav_frame=12345, chapter=7, side=2, cx=False, pic_stop=True),
            dict(active=True, mode="bwdif", cadence_locked=False, bwdif_fallbacks=3),
            dict(selected="ac3", ac3_output="bitstream"),
            dict(y_applied=0, c_applied=0, dehalo_applied=0, ire0_applied=1, rf_mtf_applied=1),
            dict(applied=0),
        )
        t0 = "".join(ch for _, ch in rows_cav[0])
        t1 = "".join(ch for _, ch in rows_cav[1])
        self.assertIn("CAV 12345", t0)
        self.assertIn("CH 07", t0)
        self.assertIn("SIDE 2", t0)
        self.assertIn("STOP", t0)
        self.assertIn("BWDIF 3 FB", t1)
        self.assertIn("AC-3 5.1", t1)
        self.assertIn("0IRE", t1)
        self.assertIn("OUT", t1)
        self.assertTrue(render_osd_payload(None, None, None, None, None).endswith("\n"))
        self.assertIn("0 ", encode_osd_cells([[(0, " ")]], bg_en=False))

        # Disable OSD
        with patch.object(Path, "write_text", fake_osd_write):
            code, body = self.request("POST", "/api/video-osd", '{"enabled":false}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), dict(requested=0, applied=0))
        self.assertFalse(Settings(self.path).osd)

        # Invalid persisted osd value fails explicitly
        self.path.write_text('{"version":1,"preference":"digital","osd":"yes"}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)

        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b"video-osd", page)
        self.assertIn(b"On-screen display", page)
        self.assertLess(page.index(b"On-screen display"), page.index(b"Picture cleanup"))
        self.assertLess(page.index(b"Picture cleanup"), page.index(b"Audio settings"))
        self.assertIn(b"/api/video-osd", js)

    def test_video_rf_eq_and_fm_wb_controls(self):
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertIsNone(status["video_rf_eq"])
        self.assertIsNone(status["video_fm_wb"])
        headers = {"X-Endgame-Token": status["token"], "Content-Type": "application/json"}
        self.assertEqual(self.request("POST", "/api/video-rf-eq", '{"mode":"auto"}', headers)[0], 409)
        self.assertEqual(self.request("POST", "/api/video-fm-wb", '{"fm_wb_mode":1}', headers)[0], 409)

        rf_eq_path = self.path.parent / "video_rf_eq"
        fm_wb_path = self.path.parent / "video_fm_wb"
        rf_eq_path.write_text("0 0 1 100000 500000 10000 14142 -14142\n")
        fm_wb_path.write_text("0 0\n")
        self.server.video_rf_eq_path = rf_eq_path
        self.server.video_fm_wb_path = fm_wb_path

        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(status["video_fm_wb"], dict(requested=0, applied=0))
        self.assertEqual(status["video_rf_eq"]["mode"], "off")
        self.assertTrue(status["video_rf_eq"]["valid"])
        self.assertAlmostEqual(status["video_rf_eq"]["rho_db"], -10.0, delta=0.1)
        self.assertAlmostEqual(status["video_rf_eq"]["dphi_deg"], -45.0, delta=0.2)

        self.assertEqual(self.request("POST", "/api/video-rf-eq", '{"mode":"bogus"}', headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-fm-wb", '{"fm_wb_mode":2}', headers)[0], 400)

        writes = []
        orig_write = Path.write_text
        def fake_write(p, text, *a, **kw):
            if p == rf_eq_path:
                writes.append(("rf_eq", text.strip()))
                if text.strip().startswith("apply "):
                    return orig_write(p, "1 1 1 100000 500000 10000 14142 -14142\n", *a, **kw)
                return orig_write(p, "0 0 1 100000 500000 10000 14142 -14142\n", *a, **kw)
            if p == fm_wb_path:
                writes.append(("fm_wb", text.strip()))
                v = text.strip()
                return orig_write(p, f"{v} {v}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_write):
            code, body = self.request("POST", "/api/video-rf-eq", '{"mode":"auto"}', headers)
            self.assertEqual(code, 200)
            st_eq = json.loads(body)
            self.assertEqual(st_eq["mode"], "auto")
            self.assertEqual(st_eq["requested"], 1)
            self.assertTrue(st_eq["locked"])
            self.assertTrue(any(k == "rf_eq" and v.startswith("apply ") and len(v.split()) == 15 for k, v in writes))

            code, body = self.request("POST", "/api/video-fm-wb", '{"fm_wb_mode":1}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), dict(requested=1, applied=1))

            code, body = self.request("POST", "/api/video-rf-eq", '{"mode":"off"}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body)["requested"], 0)

        reloaded = Settings(self.path)
        self.assertEqual((reloaded.rf_eq, reloaded.fm_wb), ("off", 1))
        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b"dnr-rf-eq", page)
        self.assertIn(b"dnr-fm-wb", page)
        self.assertIn(b"/api/video-rf-eq", js)
        self.assertIn(b"/api/video-fm-wb", js)

    def test_video_phase2_controls_telemetry_and_persistence(self):
        status = json.loads(self.request("GET", "/api/status")[1])
        self.assertIsNone(status["video_phase2"])
        headers = {"X-Endgame-Token": status["token"], "Content-Type": "application/json"}
        self.assertEqual(self.request("POST", "/api/video-phase2", '{"rfsic":1}', headers)[0], 409)

        p2_path = self.path.parent / "video_phase2"
        rf_eq_path = self.path.parent / "video_rf_eq"
        # rfsic yc_align asym_iq cfl b5 slope yc_locked yc_shift_q3 b5_sig_h0_q6 rfsic_act lms_lock carr_ok wl wr
        p2_path.write_text("0 0 0 0 0 4 1 -2 70 0 0 3 0 0\n")
        # -14.8 dB burst sideband ratio -> rho_db_to_b5_slope -> 7
        rf_eq_path.write_text("0 0 2 100000 500000 3311 8000 -8000\n")
        self.server.video_phase2_path = p2_path
        self.server.video_rf_eq_path = rf_eq_path

        status = json.loads(self.request("GET", "/api/status")[1])
        p2 = status["video_phase2"]
        self.assertEqual(p2["rfsic"], 0)
        self.assertEqual(p2["b5_slope"], 4)
        self.assertTrue(p2["yc_locked"])
        self.assertAlmostEqual(p2["yc_shift_px"], -0.25, places=3)
        self.assertAlmostEqual(p2["b5_noise_ire"], 1.09, places=2)
        self.assertTrue(p2["carr_l_ok"] and p2["carr_r_ok"])

        # Validation & CSRF checks
        for bad in ('{}', '{"rfsic":2}', '{"cfl":true}', '{"b5_slope":16}', '{"b5_slope":-1}', '{"bogus":1}'):
            self.assertEqual(self.request("POST", "/api/video-phase2", bad, headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-phase2", '{"rfsic":1}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/video-phase2", '{"rfsic":1}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        writes = []
        orig_write = Path.write_text
        def fake_p2_write(p, text, *a, **kw):
            if p == p2_path:
                writes.append(text.strip())
                parts = text.strip().split()
                r, y, a_iq, cfl, b5, sl = parts
                return orig_write(p, f"{r} {y} {a_iq} {cfl} {b5} {sl} 1 4 70 {r} {r} 3 128 64\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_p2_write):
            code, body = self.request(
                "POST", "/api/video-phase2",
                '{"rfsic":1,"yc_align":1,"asym_iq":1,"cfl":1,"b5_wiener":1}', headers,
            )
            self.assertEqual(code, 200)
            st = json.loads(body)
            self.assertEqual((st["rfsic"], st["yc_align"], st["asym_iq"], st["cfl"], st["b5_wiener"]), (1, 1, 1, 1, 1))
            # Auto-derived b5_slope from -14.8 dB rf_eq telemetry!
            self.assertEqual(st["b5_slope"], 7)
            self.assertAlmostEqual(st["yc_shift_px"], 0.5, places=3)
            self.assertTrue(st["rfsic_active"] and st["lms_locked"])
            self.assertAlmostEqual(st["wl_mag_ire"], 2.0, places=2)
            self.assertAlmostEqual(st["wr_mag_ire"], 1.0, places=2)

            # Partial update preserves other toggles and honors explicit slope
            code, body = self.request("POST", "/api/video-phase2", '{"cfl":0,"b5_slope":5}', headers)
            self.assertEqual(code, 200)
            st2 = json.loads(body)
            self.assertEqual((st2["rfsic"], st2["yc_align"], st2["asym_iq"], st2["cfl"], st2["b5_wiener"], st2["b5_slope"]),
                             (1, 1, 1, 0, 1, 5))

        reloaded = Settings(self.path)
        self.assertEqual((reloaded.rfsic, reloaded.yc_align, reloaded.asym_iq, reloaded.cfl, reloaded.b5_wiener),
                         (1, 1, 1, 0, 1))
        p2_path.write_text("0 0 0 0 0 4 0 0 0 0 0 0 0 0\n")
        with patch.object(Path, "write_text", fake_p2_write):
            srv2 = Server(("127.0.0.1", 0), reloaded, video_phase2_path=p2_path, video_rf_eq_path=rf_eq_path)
            srv2.server_close()
        self.assertTrue(p2_path.read_text().startswith("1 1 1 0 1 "))

        # Invalid persisted phase2 setting fails explicitly
        self.path.write_text('{"version":1,"preference":"digital","cfl":2}\n')
        with self.assertRaises(ValueError):
            Settings(self.path)

        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b"p2-rfsic", page)
        self.assertIn(b"p2-b5-wiener", page)
        self.assertIn(b"/api/video-phase2", js)

    def test_video_presets_and_signal_health_ui(self):
        status = json.loads(self.request("GET", "/api/status")[1])
        headers = {"X-Endgame-Token": status["token"], "Content-Type": "application/json"}
        # Unavailable when video_dnr sysfs is absent
        self.assertEqual(self.request("POST", "/api/video-preset", '{"preset":"default"}', headers)[0], 409)

        dnr_path = self.path.parent / "video_dnr"
        cti_path = self.path.parent / "video_cti"
        rf_eq_path = self.path.parent / "video_rf_eq"
        fm_wb_path = self.path.parent / "video_fm_wb"
        p2_path = self.path.parent / "video_phase2"
        # Start with NTSC-J 0 IRE (ire0=1) to verify presets preserve black-level setup!
        dnr_path.write_text("0 0 0 0 0 0 0 0 1 1\n")
        cti_path.write_text("0 0\n")
        rf_eq_path.write_text("0 0 1 100000 500000 10000 14142 -14142\n")
        fm_wb_path.write_text("0 0\n")
        p2_path.write_text("0 0 0 0 0 4 1 -2 70 0 0 3 0 0\n")
        self.server.video_dnr_path = dnr_path
        self.server.video_cti_path = cti_path
        self.server.video_rf_eq_path = rf_eq_path
        self.server.video_fm_wb_path = fm_wb_path
        self.server.video_phase2_path = p2_path

        # Validation & CSRF checks
        for bad in ('{}', '{"preset":"unknown"}', '{"preset":1}', '{"preset":"default","extra":1}'):
            self.assertEqual(self.request("POST", "/api/video-preset", bad, headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-preset", '{"preset":"default"}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/video-preset", '{"preset":"default"}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        orig_write = Path.write_text
        def fake_write(p, text, *a, **kw):
            t = text.strip()
            if p == dnr_path:
                y, c, dh, mtf, ire0 = map(int, t.split())
                return orig_write(p, f"{y} {c} {y} {c} {dh} {dh} {mtf} {mtf} {ire0} {ire0}\n", *a, **kw)
            if p == cti_path:
                v = int(t)
                return orig_write(p, f"{v} {v}\n", *a, **kw)
            if p == fm_wb_path:
                v = int(t)
                return orig_write(p, f"{v} {v}\n", *a, **kw)
            if p == rf_eq_path:
                if t.startswith("apply "):
                    return orig_write(p, "1 1 1 100000 500000 10000 14142 -14142\n", *a, **kw)
                return orig_write(p, "0 0 1 100000 500000 10000 14142 -14142\n", *a, **kw)
            if p == p2_path:
                r, y, a_iq, cfl, b5, sl = t.split()
                return orig_write(p, f"{r} {y} {a_iq} {cfl} {b5} {sl} 1 2 70 {r} {r} 3 64 32\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_write):
            # 1. Apply Default preset -> preserves ire0=1
            code, body = self.request("POST", "/api/video-preset", '{"preset":"default"}', headers)
            self.assertEqual(code, 200)
            res = json.loads(body)
            self.assertEqual(res["preset"], "default")
            self.assertEqual((res["video_dnr"]["y_requested"], res["video_dnr"]["c_requested"],
                              res["video_dnr"]["dehalo_requested"], res["video_dnr"]["rf_mtf_requested"],
                              res["video_dnr"]["ire0_requested"]), (1, 2, 3, 0, 1))
            self.assertEqual(res["video_cti"]["requested"], 2)
            self.assertEqual(res["video_rf_eq"]["mode"], "auto")
            self.assertEqual(res["video_fm_wb"]["requested"], 1)
            self.assertEqual((res["video_phase2"]["rfsic"], res["video_phase2"]["yc_align"],
                              res["video_phase2"]["asym_iq"], res["video_phase2"]["cfl"],
                              res["video_phase2"]["b5_wiener"]), (1, 1, 1, 1, 1))

            # 2. Apply Noisy CLV preset -> outer CLV MTF + 4.6 MHz standard FM + stronger NR, still preserves ire0=1
            code, body = self.request("POST", "/api/video-preset", '{"preset":"noisy_clv"}', headers)
            self.assertEqual(code, 200)
            res = json.loads(body)
            self.assertEqual((res["video_dnr"]["y_requested"], res["video_dnr"]["c_requested"],
                              res["video_dnr"]["dehalo_requested"], res["video_dnr"]["rf_mtf_requested"],
                              res["video_dnr"]["ire0_requested"]), (2, 3, 3, 1, 1))
            self.assertEqual(res["video_fm_wb"]["requested"], 0)

            # 3. Apply Animation preset -> CTI High (3), De-Halo Med (2)
            code, body = self.request("POST", "/api/video-preset", '{"preset":"animation"}', headers)
            self.assertEqual(code, 200)
            res = json.loads(body)
            self.assertEqual((res["video_dnr"]["dehalo_requested"], res["video_cti"]["requested"]), (2, 3))

            # 4. Apply Pure Raw preset -> all NR & Advanced PQ off, 5.4 MHz wideband kept, ire0=1 preserved
            code, body = self.request("POST", "/api/video-preset", '{"preset":"raw"}', headers)
            self.assertEqual(code, 200)
            res = json.loads(body)
            self.assertEqual((res["video_dnr"]["y_requested"], res["video_dnr"]["c_requested"],
                              res["video_dnr"]["dehalo_requested"], res["video_dnr"]["ire0_requested"]), (0, 0, 0, 1))
            self.assertEqual(res["video_cti"]["requested"], 0)
            self.assertEqual(res["video_rf_eq"]["mode"], "off")
            self.assertEqual(res["video_fm_wb"]["requested"], 1)
            self.assertEqual((res["video_phase2"]["rfsic"], res["video_phase2"]["b5_wiener"]), (0, 0))

        # Verify settings persistence matches last applied preset (raw + preserved ire0=1)
        reloaded = Settings(self.path)
        self.assertEqual((reloaded.dnr_y, reloaded.dnr_c, reloaded.dehalo, reloaded.cti,
                          reloaded.rf_eq, reloaded.fm_wb, reloaded.rfsic, reloaded.b5_wiener, reloaded.ire0),
                         (0, 0, 0, 0, "off", 1, 0, 0, 1))

        # Verify UI contains preset buttons and Signal health sparkline markup/JS
        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        for marker in (b"preset-default", b"preset-noisy_clv", b"preset-animation", b"preset-raw",
                       b"Signal health", b"health-spark", b"spark-noise", b"spark-rho"):
            self.assertIn(marker, page)
        self.assertIn(b"/api/video-preset", js)
        self.assertIn(b"drawSparkline", js)
        self.assertIn(b"!presetBusy&&!dnrBusy", js)
        self.assertIn(b"Measured \xc2\xb7 Luma NR off", js)
        self.assertIn(b"Fixed-floor Luma DNR", js)

    def test_video_zoom_analog_channel_lipsync_and_audio_telemetry(self):
        import time
        zoom_path = Path(self.tmp.name) / "video_zoom"
        zoom_path.write_text("0 60 0 60\n")
        ctrl_path = Path(self.tmp.name) / "audio.ctrl"
        tel_path = Path(self.tmp.name) / "audio.telemetry"
        self.server.video_zoom_path = zoom_path
        self.server.audio_ctrl_path = ctrl_path
        self.server.audio_telemetry_path = tel_path

        token = json.loads(self.request("GET", "/api/status")[1])["token"]
        headers = {"Content-Type": "application/json", "X-Endgame-Token": token}

        orig_write = Path.write_text
        def fake_write(p, text, *a, **kw):
            if p == zoom_path:
                m, vs = text.strip().split()
                return orig_write(p, f"{m} {vs} {m} {vs}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_write):
            # 1. Switch to 16:9 Letterbox Zoom + +24 line subtitle pan (vstart=84)
            code, body = self.request("POST", "/api/video-zoom", '{"mode":1,"vstart":84}', headers)
            self.assertEqual(code, 200)
            z = json.loads(body)
            self.assertEqual((z["mode_requested"], z["vstart_requested"], z["mode_applied"], z["vstart_applied"]),
                             (1, 84, 1, 84))

            # 2. Switch to 16:9 Squeeze LD (mode=2) preserving vstart
            code, body = self.request("POST", "/api/video-zoom", '{"mode":2}', headers)
            self.assertEqual(code, 200)
            z = json.loads(body)
            self.assertEqual((z["mode_requested"], z["vstart_requested"]), (2, 84))

            # 3. Reject out-of-range mode & vstart
            self.assertEqual(self.request("POST", "/api/video-zoom", '{"mode":3}', headers)[0], 400)
            self.assertEqual(self.request("POST", "/api/video-zoom", '{"vstart":121}', headers)[0], 400)

        # 4. Analog channel routing (stereo -> left -> right) updates live audio.ctrl
        code, body = self.request("POST", "/api/analog-channel", '{"analog_channel":"right"}', headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["analog_channel"], "right")
        self.assertIn("analog_channel=right\n", ctrl_path.read_text())
        self.assertEqual(self.request("POST", "/api/analog-channel", '{"analog_channel":"mono"}', headers)[0], 400)

        # 5. Audio lip-sync delay (-40..+150 ms) updates live audio.ctrl
        code, body = self.request("POST", "/api/lip-sync", '{"lip_sync_ms":35}', headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["lip_sync_ms"], 35)
        self.assertIn("lip_sync_ms=35\n", ctrl_path.read_text())
        self.assertEqual(self.request("POST", "/api/lip-sync", '{"lip_sync_ms":-50}', headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/lip-sync", '{"lip_sync_ms":200}', headers)[0], 400)

        # 6. Persistence check
        reloaded = Settings(self.path)
        self.assertEqual((reloaded.zoom_mode, reloaded.zoom_vstart, reloaded.analog_channel, reloaded.lip_sync_ms),
                         (2, 84, "right", 35))

        # 7. Audio telemetry freshness vs expiry
        tel_path.write_text(json.dumps(dict(
            ts=time.time(), source="analog", mode="pcm", rate=44100, has_meters=True,
            peak_l_dbfs=-6.2, peak_r_dbfs=-9.4, rms_l_dbfs=-14.0, rms_r_dbfs=-16.0,
            analog_channel="right", lip_sync_ms=35, cx_enabled=True, cx_gain_db=-7.2,
            codec="Analog FM Right (Ch 2)", locked=True, frames_ok=1000, errors=0,
            extra_errors=0, extra_label="",
        )))
        code, body = self.request("GET", "/api/audio-telemetry")
        self.assertEqual(code, 200)
        tel = json.loads(body)
        self.assertEqual(tel["peak_l_dbfs"], -6.2)
        self.assertEqual(tel["cx_gain_db"], -7.2)

        # Stale telemetry (>3s old) returns null cleanly
        tel_path.write_text(json.dumps(dict(ts=time.time() - 10.0, source="analog")))
        code, body = self.request("GET", "/api/audio-telemetry")
        self.assertEqual(code, 200)
        self.assertIsNone(json.loads(body))

        # Verify UI markup & JS wiring
        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        for marker in (b"video-zoom", b"16:9 Squeeze LD", b"zoom-vshift", b"analog-channel",
                       b"lip-sync", b"audio-health-section", b"vu-l-bar", b"vu-cx-bar"):
            self.assertIn(marker, page)
        for marker in (b"/api/video-zoom", b"/api/analog-channel", b"/api/lip-sync", b"/api/audio-telemetry"):
            self.assertIn(marker, js)

    def test_video_cc_edge_mask_and_auto_squeeze(self):
        tmp = Path(self.tmp.name)
        cc_en_path = tmp / "video_cc_en"
        cc_cells_path = tmp / "video_cc_cells"
        cc_path = tmp / "video_cc"
        wss_path = tmp / "video_wss"
        mask_path = tmp / "video_edge_mask"
        zoom_path = tmp / "video_zoom"

        cc_en_path.write_text("0 0\n")
        cc_cells_path.write_text("")
        cc_path.write_text("1\n")
        wss_path.write_text("0 0 0000\n")
        mask_path.write_text("0 0\n")
        zoom_path.write_text("0 60 0 60\n")

        self.server.video_cc_en_path = cc_en_path
        self.server.video_cc_cells_path = cc_cells_path
        self.server.video_cc_path = cc_path
        self.server.video_wss_path = wss_path
        self.server.video_edge_mask_path = mask_path
        self.server.video_zoom_path = zoom_path

        token = json.loads(self.request("GET", "/api/status")[1])["token"]
        headers = {"Content-Type": "application/json", "X-Endgame-Token": token}

        orig_write = Path.write_text
        def fake_write(p, text, *a, **kw):
            if p in (cc_en_path, mask_path):
                v = text.strip()
                return orig_write(p, f"{v} {v}\n", *a, **kw)
            if p == zoom_path:
                m, vs = text.strip().split()
                return orig_write(p, f"{m} {vs} {m} {vs}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_write):
            # 1. Enable CC1 -> feeds RDC "HI" from mock video_cc -> pushes bottom row to video_cc_cells
            code, body = self.request("POST", "/api/video-cc", '{"mode":"cc1"}', headers)
            self.assertEqual(code, 200)
            cc = json.loads(body)
            self.assertEqual(cc["mode"], "cc1")
            self.assertTrue(cc["enabled_requested"])

            # Feed RDC (0x14, 0x29 -> odd parity 0x94, 0x29) + "HI" (0xC8, 0x49)
            cc_path.write_text("1 02994 049c8\n")
            self.server.poll_video_cc()
            self.assertEqual(self.server.cc_decoder.displayed_lines(), ["HI"])
            self.assertIn("4H4I", cc_cells_path.read_text())

            # Reject invalid CC mode
            self.assertEqual(self.request("POST", "/api/video-cc", '{"mode":"cc9"}', headers)[0], 400)

            # 2. Overscan edge mask (0 -> 2 Standard -> reject 4)
            code, body = self.request("POST", "/api/video-edge-mask", '{"mode":2}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(body), {"requested": 2, "applied": 2})
            self.assertEqual(self.request("POST", "/api/video-edge-mask", '{"mode":4}', headers)[0], 400)

            # 3. Line 20 WSS Auto-Squeeze LD 3-poll hysteresis (engage Mode 2, then restore Mode 0)
            wss_path.write_text("1 1 0001\n")  # 16:9 Squeeze LD
            self.server.poll_video_wss()
            self.server.poll_video_wss()
            self.assertEqual(self.server.video_zoom()["mode_requested"], 0)  # hysteresis: <3
            self.server.poll_video_wss()
            self.assertEqual(self.server.video_zoom()["mode_requested"], 2)  # auto-engaged Mode 2!
            self.assertTrue(self.server._wss_auto_engaged)

            # Disable auto-squeeze while engaged -> immediately restores Mode 0
            code, body = self.request("POST", "/api/video-auto-squeeze", '{"enabled":false}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(self.server.video_zoom()["mode_requested"], 0)
            self.assertFalse(self.server._wss_auto_engaged)

        # 4. Persistence check
        reloaded = Settings(self.path)
        self.assertEqual((reloaded.cc_mode, reloaded.edge_mask, reloaded.auto_squeeze), ("cc1", 2, False))

        # 5. UI markup & JS wiring
        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        for marker in (b"video-cc", b"video-edge-mask", b"video-auto-squeeze", b"Overscan edge mask"):
            self.assertIn(marker, page)
        for marker in (b"/api/video-cc", b"/api/video-edge-mask", b"/api/video-auto-squeeze"):
            self.assertIn(marker, js)

    def test_video_health_auto_ire0_and_disc_health_reports(self):
        tmp = Path(self.tmp.name)
        health_path = tmp / "video_health"
        dnr_path = tmp / "video_dnr"
        p2_path = tmp / "video_phase2"
        vbi_path = tmp / "vbi"

        # US 7.5 IRE initial, AVI 4:3, severity 1, 100 dropout runs
        health_path.write_text("1 30 0 24 0 1 100\n")
        dnr_path.write_text("1 2 1 2 3 3 0 0 0 0\n")
        p2_path.write_text("1 1 1 1 1 4 1 -1 96 1 1 3 64 32\n")
        vbi_path.write_text("0010 3f 8dc000 f0dd01 80e234 8ae514 802ddd 87ffff\n")

        self.server.video_health_path = health_path
        self.server.video_dnr_path = dnr_path
        self.server.video_phase2_path = p2_path
        self.server.vbi_path = vbi_path

        status = json.loads(self.request("GET", "/api/status")[1])
        token = status["token"]
        headers = {"Content-Type": "application/json", "X-Endgame-Token": token}
        self.assertEqual(status["video_health"]["ped_min_ire"], 7.5)
        self.assertEqual(status["video_health"]["avi_label"], "4:3 BT.601")
        self.assertFalse(status["ire0_auto"])

        # CSRF & validation checks
        self.assertEqual(self.request("POST", "/api/video-ire0-auto", '{"enabled":1}', headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/video-ire0-auto", '{"enabled":true}',
                                      headers | {"X-Endgame-Token": "wrong"})[0], 403)
        self.assertEqual(self.request("POST", "/api/disc-health/reset", '{"extra":1}', headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/disc-health/reset", '{}',
                                      headers | {"Origin": "http://other.invalid"})[0], 403)

        orig_write = Path.write_text
        def fake_dnr_write(p, text, *a, **kw):
            if p == dnr_path:
                y, c, dh, mtf, ire0 = text.strip().split()
                return orig_write(p, f"{y} {c} {y} {c} {dh} {dh} {mtf} {mtf} {ire0} {ire0}\n", *a, **kw)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_dnr_write):
            # Enable Auto NTSC-J/US black-level detection
            code, body = self.request("POST", "/api/video-ire0-auto", '{"enabled":true}', headers)
            self.assertEqual(code, 200)
            self.assertTrue(json.loads(body)["ire0_auto"])
            self.assertTrue(Settings(self.path).ire0_auto)

            # Feed 5 consecutive Japan NTSC-J 0 IRE polls -> auto-switches FPGA ire0 to 1!
            health_path.write_text("1 1 24 0 1 2 115\n")
            for i in range(5):
                self.server.poll_video_health(log_sample=(i in (0, 4)))
            self.assertEqual(self.server.video_dnr()["ire0_requested"], 1)
            self.assertEqual(self.server.settings.ire0, 1)
            self.assertTrue(self.server.settings.ire0_auto)

            # Manual override via /api/video-dnr clears ire0_auto cleanly
            code, _ = self.request("POST", "/api/video-dnr",
                                   '{"y_mode":1,"c_mode":2,"dehalo_mode":3,"rf_mtf_mode":0,"ire0_mode":0}', headers)
            self.assertEqual(code, 200)
            self.assertFalse(self.server.settings.ire0_auto)
            self.assertEqual(self.server.settings.ire0, 0)

        # Download JSON & CSV reports and verify contents
        code, jbody = self.request("GET", "/api/disc-health/report.json")
        self.assertEqual(code, 200)
        rep = json.loads(jbody)
        self.assertEqual(rep["format"], "ld-endgame-disc-health-v1")
        self.assertGreaterEqual(rep["summary"]["samples"], 2)

        code, cbody = self.request("GET", "/api/disc-health/report.csv")
        self.assertEqual(code, 200)
        self.assertIn(b"dropouts_per_sec", cbody)
        self.assertIn(b"ped_min_ire", cbody)

        # Reset disc health log
        code, rbody = self.request("POST", "/api/disc-health/reset", "{}", headers)
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(rbody)["samples"], 0)

        # UI & JS markers
        page = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        for marker in (b"Auto (Pedestal detect)", b"RF dropouts", b"Black floor", b"/api/disc-health/report.json", b"/api/disc-health/report.csv"):
            self.assertIn(marker, page)
        for marker in (b"/api/video-ire0-auto", b"/api/disc-health/reset"):
            self.assertIn(marker, js)

    def test_audit_regressions_wss_idle_telemetry_osd_and_dts_probe(self):
        tmp = Path(self.tmp.name)
        # 1. Auto-Squeeze must respect manual zoom override AND preserve saved mode 2
        zoom_path = tmp / "video_zoom"
        zoom_path.write_text("0 60 0 60\n")
        wss_path = tmp / "video_wss"
        wss_path.write_text("1 1 0001\n")  # 16:9 squeeze
        deint_path = tmp / "video_deint"
        deint_path.write_text("1 1 1 1 0\n")  # active=1
        health_path = tmp / "video_health"
        health_path.write_text("1 30 0 24 0 0 0\n")
        osd_path = tmp / "video_osd"
        osd_path.write_text("0 0\n")
        osd_cells = tmp / "video_osd_cells"
        tel_path = tmp / "audio.telemetry"

        self.server.video_zoom_path = zoom_path
        self.server.video_wss_path = wss_path
        self.server.video_deint_path = deint_path
        self.server.video_health_path = health_path
        self.server.video_osd_path = osd_path
        self.server.video_osd_cells_path = osd_cells
        self.server.audio_telemetry_path = tel_path

        token = json.loads(self.request("GET", "/api/status")[1])["token"]
        headers = {"Content-Type": "application/json", "X-Endgame-Token": token}
        orig_write = Path.write_text
        osd_writes = []
        def fake_write(p, text, *a, **kw):
            if p == zoom_path:
                m, vs = text.strip().split()
                return orig_write(p, f"{m} {vs} {m} {vs}\n", *a, **kw)
            if p == osd_cells:
                osd_writes.append(text)
            return orig_write(p, text, *a, **kw)

        with patch.object(Path, "write_text", fake_write):
            # Engage Auto-Squeeze after 3 polls
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertTrue(self.server._wss_auto_engaged)
            self.assertEqual(self.server.video_zoom()["mode_requested"], 2)

            # Manual override back to 4:3 (0) must stick across subsequent WSS polls
            code, _ = self.request("POST", "/api/video-zoom", '{"mode":0}', headers)
            self.assertEqual(code, 200)
            for _ in range(5):
                self.server.poll_video_wss()
            self.assertEqual(self.server.video_zoom()["mode_requested"], 0)
            self.assertFalse(self.server._wss_auto_engaged)

            # Saved mode 2 (manual Squeeze) must NOT be reverted to 0 when WSS disappears
            code, _ = self.request("POST", "/api/video-zoom", '{"mode":2}', headers)
            self.assertEqual(code, 200)
            for _ in range(4):
                self.server.poll_video_wss()
            self.assertFalse(self.server._wss_auto_engaged)
            wss_path.write_text("0 1 00000\n")
            for _ in range(4):
                self.server.poll_video_wss()
            self.assertEqual(self.server.video_zoom()["mode_requested"], 2)

            # 2. Idle video (deint active=0) must pause DiscHealthLogger even if ped_valid stays 1
            self.server.disc_health.reset()
            self.server.poll_video_health(log_sample=True)
            self.assertEqual(self.server.disc_health.summary()["samples"], 1)
            deint_path.write_text("0 0 0 0 0\n")
            for _ in range(3):
                self.server.poll_video_health(log_sample=True)
            self.assertEqual(self.server.disc_health.summary()["samples"], 1)

            # 3. Idle-only OSD refresh must skip redundant MMIO writes when web IP is unchanged
            self.server.push_osd_cells(force=True, web_address="192.168.1.42:8080", idle_only=True)
            n0 = len(osd_writes)
            self.server.push_osd_cells(force=False, web_address="192.168.1.42:8080", idle_only=True)
            self.assertEqual(len(osd_writes), n0)
            self.server.push_osd_cells(force=False, web_address="192.168.1.151:8080", idle_only=True)
            self.assertEqual(len(osd_writes), n0 + 1)

        # 4. audio_telemetry rejects future timestamps (backward NTP step)
        import time
        tel_path.write_text(json.dumps({"ts": time.time() + 100.0, "source": "ac3"}))
        self.assertIsNone(self.server.audio_telemetry())
        tel_path.write_text(json.dumps({"ts": time.time(), "source": "ac3"}))
        self.assertIsNotNone(self.server.audio_telemetry())

        # 5. TrackProbe keeps DTS active when sections advance even if video fields == 0
        from hps.adc_live_owner import TrackProbe
        ev = tmp / "adc.track"
        probe = TrackProbe()
        probe.selected = "dts"
        probe.start_session(10)
        for seq in range(1, 6):
            ev.write_text(f"10 {seq} 0 {seq * 50} 0\n")
            self.assertFalse(probe.switch(ev, "dts", "auto"))
        self.assertEqual(probe.selected, "dts")

    def test_track_probe_fast_absent_reject_p1(self):
        from hps.adc_live_owner import TrackProbe
        tmp = Path(self.tmp.name)
        ev = tmp / "adc.track"

        # Fast AC-3 reject: FLAG_AC3_ABSENT with >= 18 active fields switches ac3 -> digital immediately
        probe = TrackProbe()
        probe.start_session(1)
        ev.write_text(f"1 1 18 0 {TrackProbe.FLAG_AC3_ABSENT}\n")
        self.assertTrue(probe.switch(ev, "ac3", "auto"))
        self.assertTrue(probe.ac3_checked)
        self.assertIsNone(probe.selected)

        # Paused disc (fields=0) with FLAG_AC3_ABSENT must NOT spuriously reject
        probe2 = TrackProbe()
        probe2.start_session(2)
        ev.write_text(f"2 1 0 0 {TrackProbe.FLAG_AC3_ABSENT}\n")
        self.assertFalse(probe2.switch(ev, "ac3", "auto"))
        self.assertFalse(probe2.ac3_checked)

        # Fast EFM reject: FLAG_EFM_ABSENT with >= 30 active fields switches digital -> analog immediately
        probe3 = TrackProbe()
        probe3.start_session(3)
        probe3.ac3_checked = True
        ev.write_text(f"3 1 30 0 {TrackProbe.FLAG_EFM_ABSENT}\n")
        self.assertTrue(probe3.switch(ev, "digital", "auto"))
        self.assertEqual(probe3.selected, "analog")

        # FLAG_EFM_ABSENT with < 30 fields must NOT reject yet
        probe4 = TrackProbe()
        probe4.start_session(4)
        probe4.ac3_checked = True
        ev.write_text(f"4 1 15 0 {TrackProbe.FLAG_EFM_ABSENT}\n")
        self.assertFalse(probe4.switch(ev, "digital", "auto"))
        self.assertIsNone(probe4.selected)

    def test_video_snapshot_batched_status_and_fallback_p4(self):
        tmp = Path(self.tmp.name)
        snap = tmp / "video_snapshot"
        snap.write_text(
            "video_rate=0 0\n"
            "rf_correction=1 1\n"
            "video_dnr=1 2 1 2 3 3 1 1 0 0\n"
            "video_cti=2 2\n"
            "audio_mode=1 1 0\n"
            "video_osd=0 0\n"
            "video_cc_en=0 0\n"
            "video_edge_mask=1 1\n"
            "vbi=0005 3f 88ffff a01234 000000 000000 000000 000000\n"
            "video_deint=1 1 1 1 7\n"
            "video_fm_wb=1 1\n"
            "video_rf_eq=1 1 12 10000 5000 5000 4000 0\n"
            "video_phase2=1 1 1 1 1 4 1 -2 12 1 1 3 128 64\n"
            "video_zoom=0 60 0 60\n"
            "video_wss=1 5 0008\n"
            "video_health=1 7 10 10 0 0 3\n",
            encoding="utf-8",
        )
        # Point individual sysfs files at nonexistent paths to prove 1-read video_snapshot is used
        self.server.video_snapshot_path = snap
        self.server.video_dnr_path = tmp / "missing_dnr"
        self.server.video_deint_path = tmp / "missing_deint"
        self.server.video_phase2_path = tmp / "missing_phase2"
        self.server.video_zoom_path = tmp / "missing_zoom"
        self.server.video_health_path = tmp / "missing_health"

        code, body = self.request("GET", "/api/status")
        self.assertEqual(code, 200)
        st = json.loads(body)
        self.assertEqual(st["video_rate"], {"requested": 0, "applied": 0})
        self.assertEqual(st["rf_correction"], {"requested": 1, "applied": 1})
        self.assertEqual(st["video_dnr"]["y_requested"], 1)
        self.assertEqual(st["video_dnr"]["c_requested"], 2)
        self.assertEqual(st["video_dnr"]["dehalo_requested"], 3)
        self.assertEqual(st["video_cti"], {"requested": 2, "applied": 2})
        self.assertEqual(st["video_deint"]["mode"], "ivtc")
        self.assertEqual(st["video_deint"]["bwdif_fallbacks"], 7)
        self.assertEqual(st["video_fm_wb"], {"requested": 1, "applied": 1})
        self.assertTrue(st["video_phase2"]["yc_locked"])
        self.assertEqual(st["video_zoom"]["vstart_requested"], 60)
        self.assertEqual(st["video_edge_mask"], {"requested": 1, "applied": 1})
        self.assertIsNotNone(st["video_health"])
        self.assertIsNotNone(st["disc_health"])
        self.assertIn("fpga_core", st)
        self.assertEqual(st["fpga_core"]["active"], "ntsc")

        # Fallback: removing video_snapshot cleanly reverts to individual sysfs files
        snap.unlink()
        (tmp / "missing_deint").write_text("1 0 0 0 9\n", encoding="utf-8")
        code, body = self.request("GET", "/api/status")
        self.assertEqual(code, 200)
        st2 = json.loads(body)
        self.assertEqual(st2["video_deint"]["mode"], "bwdif")
        self.assertEqual(st2["video_deint"]["bwdif_fallbacks"], 9)

    def test_stage_a_audit_regressions(self):
        from hps.adc_live_owner import TrackProbe
        from hps.cea608_decoder import Cea608Decoder
        from hps.disc_health import DiscHealthLogger
        from hps.rf_eq_solver import RfEqAutoController, parse_video_rf_eq_sysfs
        from hps.web_assets import JS, PAGE

        tmp = Path(self.tmp.name)
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}

        # 1. #video-rate wrapped in #rate-setting hidden and disabled by default in PAGE
        self.assertIn('<div id="rate-setting" hidden>', PAGE)
        self.assertIn('<div id="osd-setting" hidden>', PAGE)
        self.assertIn("el('video-section').hidden=!s.video_rate&&!s.video_zoom&&!s.video_edge_mask;", JS)
        self.assertIn("if(lastCti&&!ctiBusy&&!presetBusy)showCti(lastCti);", JS)

        # 2. DiscHealthLogger excludes pre-play and paused idle time from duration_s & avg_dropouts_per_sec
        dh = DiscHealthLogger()
        dh.reset(now=100.0, wall_time=1000.0)
        dh.pause_idle({"do_runs": 10}, now=700.0)  # 600 s idle before disc play
        dh.observe(now=701.0, wall_time=1601.0, health={"do_runs": 10, "do_sev": 0, "ped_valid": True, "ped_min_ire": 7.5})
        dh.observe(now=703.0, wall_time=1603.0, health={"do_runs": 40, "do_sev": 3, "ped_valid": True, "ped_min_ire": 7.5})
        s_dh = dh.summary()
        self.assertAlmostEqual(s_dh["duration_s"], 3.0, places=1)
        self.assertGreater(s_dh["avg_dropouts_per_sec"], 8.0)

        # 3. RfEqAutoController unlocks and returns "0" when tel.seq freezes (player stopped) even if tel.valid=True
        ctrl = RfEqAutoController(loss_timeout_polls=3)
        t_live = parse_video_rf_eq_sysfs("1 1 50 20000 500000 10000 3000 3000")
        self.assertIsNotNone(ctrl.step(t_live))
        self.assertTrue(ctrl.locked)
        res = None
        for _ in range(3):
            res = ctrl.step(t_live)  # same seq=50 frozen!
        self.assertEqual(res, "0")
        self.assertFalse(ctrl.locked)

        # 4. CEA-608 _last_ctrl expires after >0.25 s across hardware-stripped nulls
        def odd_p(b):
            return b | (0x00 if (bin(b & 0x7F).count("1") & 1) else 0x80)
        dec = Cea608Decoder(channel="cc1")
        dec.feed_pair(0, odd_p(0x14), odd_p(0x25), now=1.00)  # RU2
        dec.feed_pair(0, odd_p(0x41), odd_p(0x42), now=1.05)  # "AB"
        dec.feed_pair(0, odd_p(0x14), odd_p(0x2D), now=1.10)  # CR #1 (copy 2 lost to dropout)
        row_after_cr1 = dec.displayed[13][0][1]
        self.assertEqual(row_after_cr1, "A")
        dec.feed_pair(0, odd_p(0x43), odd_p(0x44), now=2.00)  # "CD" 0.9 s later
        dec.feed_pair(0, odd_p(0x14), odd_p(0x2D), now=2.10)  # Intentional CR #2 >0.25 s later MUST NOT be dropped!
        self.assertEqual(dec.displayed[13][0][1], "C")

        # 5. TrackProbe inhibits fast-reject during VBI Lead-In and CAV Still, and restarts ac3 on disc stop
        vbi_f = tmp / "vbi_probe"
        ev_f = tmp / "ev_probe"
        # Lead-in VBI (0x88FFFF) inhibits fast EFM reject
        vbi_f.write_text("0001 3f 88ffff 88ffff 000000 000000 000000 000000\n")
        tp = TrackProbe(session=99, vbi_path=vbi_f)
        tp.ac3_checked = True
        ev_f.write_text(f"99 1 40 0 {TrackProbe.FLAG_EFM_ABSENT}\n")
        self.assertFalse(tp.switch(ev_f, "digital", "auto"))
        self.assertIsNone(tp.selected)
        # CAV Still (same frame F12345 twice) inhibits fast AC-3 reject
        vbi_f.write_text("0002 3f 000000 f12345 f12345 000000 f12345 f12345\n")
        tp_cav = TrackProbe(session=100, vbi_path=vbi_f)
        ev_f.write_text(f"100 1 20 0 {TrackProbe.FLAG_AC3_ABSENT}\n")
        tp_cav._vbi_inhibits_fast_reject()  # prime first observation of frame 12345
        self.assertFalse(tp_cav.switch(ev_f, "ac3", "auto"))
        self.assertFalse(tp_cav.ac3_checked)
        # Active programme VBI (CLV) allows fast reject, and stopping after active fields restarts ac3-adc
        vbi_f.write_text("0003 3f 8dc000 f0dd01 80e234 000000 000000 000000\n")
        tp_stop = TrackProbe(session=101, vbi_path=vbi_f)
        ev_f.write_text(f"101 1 50 10 {TrackProbe.FLAG_AC3_LOCKED}\n")
        self.assertFalse(tp_stop.switch(ev_f, "ac3", "auto"))
        self.assertEqual(tp_stop.selected, "ac3")
        # 3 polls with 0 new fields and ac3_locked=0 -> restarts ac3-adc (returns True)
        for s_idx in (2, 3, 4):
            ev_f.write_text(f"101 {s_idx} 50 10 0\n")
            switched = tp_stop.switch(ev_f, "ac3", "auto")
        self.assertTrue(switched)
        self.assertIsNone(tp_stop.selected)

        # 6. Idle video_deint (active=0) masks frozen VBI / WSS / video_health / video_rf_eq in /api/status
        snap = self.sysfs_dir / "video_snapshot"
        snap.write_text(
            "video_deint=0 0 0 0 0\n"
            "vbi=0010 3f 8dc000 f0dd01 80e234 000000 000000 000000\n"
            "video_wss=1 5 0001\n"
            "video_health=1 7 10 10 0 0 3\n"
            "video_rf_eq=1 1 12 10000 5000 15000 4000 0\n",
            encoding="utf-8",
        )
        st_idle = json.loads(self.request("GET", "/api/status")[1])
        self.assertFalse(st_idle["vbi"]["present"])
        self.assertFalse(st_idle["video_wss"]["valid"])
        self.assertFalse(st_idle["video_health"]["ped_valid"])
        self.assertFalse(st_idle["video_rf_eq"]["valid"])
        snap.unlink()

        # 7. Auto-Squeeze vstart-only update preserves user's saved 4:3 zoom_mode
        zoom_p = self.sysfs_dir / "video_zoom"
        wss_p = self.sysfs_dir / "video_wss"
        deint_p = self.sysfs_dir / "video_deint"
        zoom_p.write_text("0 60 0 60\n")
        wss_p.write_text("1 1 0001\n")
        deint_p.write_text("1 1 1 1 0\n")
        orig_w = Path.write_text
        def fake_zw(p, txt, *a, **kw):
            if p == zoom_p:
                m, vs = txt.strip().split()
                return orig_w(p, f"{m} {vs} {m} {vs}\n", *a, **kw)
            return orig_w(p, txt, *a, **kw)
        with patch.object(Path, "write_text", fake_zw):
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertTrue(self.server._wss_auto_engaged)
            self.assertEqual(self.settings.zoom_mode, 0)
            code, _ = self.request("POST", "/api/video-zoom", '{"vstart":72}', headers)
            self.assertEqual(code, 200)
            self.assertEqual(self.settings.zoom_mode, 0)
            self.assertEqual(self.settings.zoom_vstart, 72)
            self.assertTrue(self.server._wss_auto_engaged)

        # 8. audio_resampler returns cubic for dts and ac3 bitstream (no ethadc sinc lock)
        self.settings.save(ac3_output="bitstream", analog_resampler="best")
        self.assertEqual(audio_resampler(self.settings, "dts", False), "cubic")
        self.assertEqual(audio_resampler(self.settings, "ac3", False), "cubic")
        self.settings.save(ac3_output="stereo")
        self.assertEqual(audio_resampler(self.settings, "ac3", False), "best")

    def test_fpga_core_switcher_reboot_and_direct480_controls(self):
        from hps import fpga_core
        from hps.osd_renderer import format_osd_rows

        tmp = Path(self.tmp.name)
        fw = tmp / "fw_cores"
        cdir = fw / "cores"
        cdir.mkdir(parents=True)
        ntsc_rbf = cdir / "ntsc.core.rbf"
        d480_rbf = cdir / "direct480.core.rbf"
        ntsc_rbf.write_bytes(b"NTSC-720P-FABRIC")
        d480_rbf.write_bytes(b"DIRECT-480-FABRIC")
        (fw / "SHA256SUMS").write_text(
            f"{fpga_core.sha256_file(ntsc_rbf)}  cores/ntsc.core.rbf\n"
            f"{fpga_core.sha256_file(d480_rbf)}  cores/direct480.core.rbf\n",
            encoding="utf-8",
        )
        cfile = tmp / "core_sel"
        afile = tmp / "core_act"
        afile.write_text("ntsc\n", encoding="utf-8")

        reboots = []
        self.server.core_firmware_dir = fw
        self.server.core_file = cfile
        self.server.core_active_file = afile
        self.server.reboot_fn = lambda: reboots.append("reboot")
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}

        # 1. /api/status exposes both installed FPGA cores with labels
        st = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(st["fpga_core"]["installed"], ["ntsc", "direct480"])
        self.assertEqual(st["fpga_core"]["active"], "ntsc")
        self.assertFalse(st["fpga_core"]["pending_reboot"])

        # 2. /api/direct480 is rejected (409) while ntsc 720p core is active
        code, _ = self.request("POST", "/api/direct480", '{"scan":1}', headers)
        self.assertEqual(code, 409)

        # 3. /api/fpga-core requires CSRF token, rejects tampered/unknown cores, and arms direct480
        self.assertEqual(self.request("POST", "/api/fpga-core", '{"core":"direct480"}', {"Content-Type": "application/json"})[0], 403)
        self.assertEqual(self.request("POST", "/api/fpga-core", '{"core":"../evil"}', headers)[0], 400)
        self.assertEqual(self.request("POST", "/api/fpga-core", '{"core":"pal"}', headers)[0], 400)
        code, body = self.request("POST", "/api/fpga-core", '{"core":"direct480"}', headers)
        self.assertEqual(code, 200)
        cst = json.loads(body)
        self.assertEqual(cst["selected"], "direct480")
        self.assertEqual(cst["selected_label"], "NTSC Direct 480p / 480i SD")
        self.assertTrue(cst["pending_reboot"])

        # Corrupted direct480.core.rbf is rejected fail-closed on SHA-256 check
        d480_rbf.write_bytes(b"CORRUPTED-BITS")
        self.assertEqual(self.request("POST", "/api/fpga-core", '{"core":"direct480"}', headers)[0], 400)
        d480_rbf.write_bytes(b"DIRECT-480-FABRIC")

        # 4. /api/reboot blocks (409) during active RF capture, succeeds (200) when idle
        class BusyCap:
            def status(self):
                return {"phase": "capturing", "supported": True}
        prev_cap = self.server.capture
        self.server.capture = BusyCap()
        self.assertEqual(self.request("POST", "/api/reboot", "{}", headers)[0], 409)
        self.assertEqual(reboots, [])
        self.server.capture = prev_cap
        code, rbody = self.request("POST", "/api/reboot", "{}", headers)
        self.assertEqual(code, 200)
        self.assertTrue(json.loads(rbody)["rebooting"])
        self.assertEqual(reboots, ["reboot"])

        # 5. Simulate cold boot into direct480: independent settings, 480i OSD/deint annotation & WSS Auto-Squeeze
        self.settings.save(zoom_mode=1, zoom_vstart=74)  # user's 720p Letterbox Zoom +14 pan
        afile.write_text("direct480\n", encoding="utf-8")
        zoom_p = self.sysfs_dir / "video_zoom"
        wss_p = self.sysfs_dir / "video_wss"
        deint_p = self.sysfs_dir / "video_deint"
        zoom_p.write_text("0 60 0 60\n")
        deint_p.write_text("1 0 0 0 0\n")
        orig_w = Path.write_text
        def fake_zw(p, txt, *a, **kw):
            if p == zoom_p:
                m, vs = txt.strip().split()
                return orig_w(p, f"{m} {vs} {m} {vs}\n", *a, **kw)
            return orig_w(p, txt, *a, **kw)
        with patch.object(Path, "write_text", fake_zw):
            self.server.restore_video_zoom()
            self.assertEqual(zoom_p.read_text().strip(), "0 0 0 0")  # default 4:3, 480p, Rec.601
            # Switch to 480i (scan=1) + 1:1 Raw 4fsc (hmode=1) -> vstart = 3, 4:3 aspect = 0
            code, dbody = self.request("POST", "/api/direct480", '{"scan":1,"hmode":1,"aspect":0}', headers)
            self.assertEqual(code, 200)
            dout = json.loads(dbody)
            self.assertEqual((dout["mode_applied"], dout["vstart_applied"]), (0, 3))
            # User's 720p zoom_mode=1, zoom_vstart=74 MUST remain completely untouched!
            self.assertEqual((self.settings.zoom_mode, self.settings.zoom_vstart), (1, 74))
            self.assertEqual((self.settings.direct480_scan, self.settings.direct480_hmode, self.settings.direct480_aspect), (1, 1, 0))
            # /api/status & push_osd_cells (even with batched video_snapshot!) annotate active 480i mode as '480i' / '480i RAW'
            snap_p = self.sysfs_dir / "video_snapshot"
            osd_cells_p = self.sysfs_dir / "video_osd_cells"
            osd_cells_p.write_text("")
            snap_p.write_text("video_zoom=0 3 0 3\nvideo_deint=1 0 0 0 1\n")
            st480 = json.loads(self.request("GET", "/api/status")[1])
            self.assertEqual(st480["video_deint"]["mode"], "480i")
            self.server.push_osd_cells(force=True, web_address="192.0.2.50:8080", idle_only=False)
            osd_rows = format_osd_rows(None, st480["video_deint"], None, None, None)
            r1_txt = "".join(ch for _, ch in osd_rows[1])
            self.assertIn("480i RAW", r1_txt)
            # Verify push_osd_cells wrote '480i RAW' on Row 1 of video_osd_cells even when batched video_snapshot is used
            written_r1 = osd_cells_p.read_text().splitlines()[1][1::2]
            self.assertIn("480i RAW", written_r1)
            snap_p.unlink()
            # Line 20 WSS Auto-Squeeze engages mode=2 (VIC 7) while keeping vstart=3, then restores aspect=0
            wss_p.write_text("1 1 0001\n")
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertTrue(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "2 3 2 3")
            wss_p.write_text("0 2 0000\n")
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertFalse(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "0 3 0 3")

    def test_pal_core_controls_wss_auto_squeeze_and_track_probe(self):
        from hps import fpga_core
        from hps.adc_live_owner import TrackProbe

        tmp = Path(self.tmp.name)
        fw = tmp / "fw_pal"
        cdir = fw / "cores"
        cdir.mkdir(parents=True)
        ntsc_rbf = cdir / "ntsc.core.rbf"
        pal_rbf = cdir / "pal.core.rbf"
        ntsc_rbf.write_bytes(b"NTSC-720P-FABRIC")
        pal_rbf.write_bytes(b"PAL-720P50-FABRIC")
        (fw / "SHA256SUMS").write_text(
            f"{fpga_core.sha256_file(ntsc_rbf)}  cores/ntsc.core.rbf\n"
            f"{fpga_core.sha256_file(pal_rbf)}  cores/pal.core.rbf\n",
            encoding="utf-8",
        )
        cfile = tmp / "pal_core_sel"
        afile = tmp / "pal_core_act"
        afile.write_text("pal\n", encoding="utf-8")

        self.server.core_firmware_dir = fw
        self.server.core_file = cfile
        self.server.core_active_file = afile

        # 1. TrackProbe(pal=True) skips NTSC-only AC-3 RF probe in Auto mode and stays on digital across idle reset
        ev = tmp / "pal.track"
        p = TrackProbe(20, pal=True)
        self.assertTrue(p.ac3_checked)
        self.assertIsNone(p.selected)
        # Idle disc while already on digital does not bounce back to ac3
        for seq in range(1, 4):
            ev.write_text(f"20 {seq} 0 0 0\n")
            self.assertFalse(p.switch(ev, "digital", "auto"))
        self.assertTrue(p.ac3_checked)
        # DTS handoff inside EFM still triggers immediately, and idle reset returns to digital (ac3_checked stays True)
        p.start_session(21)
        ev.write_text(f"21 1 50 10 {TrackProbe.FLAG_DTS_DETECTED}\n")
        self.assertTrue(p.switch(ev, "digital", "auto"))
        self.assertEqual(p.selected, "dts")
        p.start_session(22)
        for seq in range(1, 4):
            ev.write_text(f"22 {seq} 0 0 0\n")
            switched = p.switch(ev, "dts", "auto")
            self.assertEqual(switched, seq == 3)
        self.assertIsNone(p.selected)
        self.assertTrue(p.ac3_checked)

        # 2. PAL /api/status, /api/video-zoom bounds (0..72), and independent NTSC vs PAL vstart persistence
        self.settings.save(zoom_mode=0, zoom_vstart=88, zoom_vstart_pal=36, ire0=0, ire0_auto=True)
        zoom_p = self.sysfs_dir / "video_zoom"
        wss_p = self.sysfs_dir / "video_wss"
        deint_p = self.sysfs_dir / "video_deint"
        dnr_p = self.sysfs_dir / "video_dnr"
        health_p = self.sysfs_dir / "video_health"
        zoom_p.write_text("0 36 0 36\n")
        wss_p.write_text("1 1 0008\n")
        deint_p.write_text("1 1 1 1 0\n")
        dnr_p.write_text("1 2 1 2 2 2 1 1 0 0\n")
        health_p.write_text("1 1 24 0 1 2 115\n")  # 0 IRE black floor
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}

        st = json.loads(self.request("GET", "/api/status")[1])
        self.assertEqual(st["fpga_core"]["active"], "pal")
        self.assertTrue(st["fpga_core"]["is_pal"])
        self.assertEqual(st["fpga_core"]["active_label"], "PAL All-in-One (720p50 / 576p / 576i)")
        self.assertEqual(st["video_zoom"]["vstart_min"], 0)
        self.assertEqual(st["video_zoom"]["vstart_max"], 72)
        self.assertEqual(st["video_zoom"]["vstart_default"], 36)
        self.assertEqual(st["video_zoom"]["vstart_step_lines"], 2)
        self.assertEqual(st["video_wss"]["standard"], "pal_line23")
        self.assertEqual(st["video_wss"]["aspect"], "4:3")

        orig_w = Path.write_text
        def fake_hw_write(p_path, txt, *a, **kw):
            if p_path == zoom_p:
                m, vs = txt.strip().split()
                return orig_w(p_path, f"{m} {vs} {m} {vs}\n", *a, **kw)
            if p_path == dnr_p:
                parts = txt.strip().split()
                return orig_w(p_path, f"{parts[0]} {parts[1]} {parts[0]} {parts[1]} {parts[2]} {parts[2]} {parts[3]} {parts[3]} {parts[4]} {parts[4]}\n", *a, **kw)
            return orig_w(p_path, txt, *a, **kw)

        with patch.object(Path, "write_text", fake_hw_write):
            # Reject vstart > 72 on PAL
            self.assertEqual(self.request("POST", "/api/video-zoom", '{"vstart":73}', headers)[0], 400)
            # Accept vstart=72 on PAL and keep NTSC zoom_vstart=88 untouched
            code, zbody = self.request("POST", "/api/video-zoom", '{"mode":1,"vstart":72}', headers)
            self.assertEqual(code, 200)
            zout = json.loads(zbody)
            self.assertEqual((zout["mode_applied"], zout["vstart_applied"], zout["vstart_max"]), (1, 72, 72))
            self.assertEqual(self.settings.zoom_vstart_pal, 72)
            self.assertEqual(self.settings.zoom_vstart, 88)
            self.assertEqual(Settings(self.path).zoom_vstart_pal, 72)

            # Switch to NTSC and confirm restore_video_zoom restores NTSC zoom_vstart=88
            afile.write_text("ntsc\n", encoding="utf-8")
            self.server.restore_video_zoom()
            self.assertEqual(zoom_p.read_text().strip(), "1 88 1 88")

            # Switch back to PAL and confirm restore_video_zoom restores PAL zoom_vstart_pal=72
            afile.write_text("pal\n", encoding="utf-8")
            self.server.restore_video_zoom()
            self.assertEqual(zoom_p.read_text().strip(), "1 72 1 72")

            # 3. PAL Line 23 WSS Auto-Squeeze: 16:9 Letterbox (0x110B) must NOT trigger; 16:9 Anamorphic (0x0007) MUST trigger!
            self.request("POST", "/api/video-zoom", '{"mode":0,"vstart":36}', headers)
            wss_p.write_text("1 2 110b\n")
            for _ in range(4):
                self.server.poll_video_wss()
            self.assertFalse(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "0 36 0 36")

            wss_p.write_text("1 3 0007\n")
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertTrue(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "2 36 2 36")

            wss_p.write_text("0 4 0000\n")
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertFalse(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "0 36 0 36")

            # 4. PAL Auto-IRE0 guard: 0 IRE black floor on PAL must NOT toggle NTSC ire0 bit
            for _ in range(6):
                self.server.poll_video_health(log_sample=False)
            self.assertEqual(self.server.video_dnr()["ire0_requested"], 0)
            self.assertEqual(self.settings.ire0, 0)

        # 5. PAL RF-SIC hardware bypass: kernel driver rejects rfsic=1 with -EIO on PAL core
        #    because rfsic_status[20] is hardwired 0. Presets, /api/video-phase2, and restore must
        #    always write hw_rfsic=0 on PAL while preserving the saved NTSC rfsic setting.
        p2_p = self.sysfs_dir / "video_phase2"
        dnr_p = self.sysfs_dir / "video_dnr"
        cti_p = self.sysfs_dir / "video_cti"
        fmwb_p = self.sysfs_dir / "video_fm_wb"
        p2_p.write_text("0 0 0 0 0 4 0 0 32 0 0 0 0 0\n")
        dnr_p.write_text("0 0 0 0 0 0 0 0 0 1\n")
        cti_p.write_text("0 0\n")
        fmwb_p.write_text("0 0\n")
        orig_w2 = Path.write_text
        def pal_hw_write(p, txt, *a, **kw):
            if p == p2_p:
                parts = [int(x) for x in txt.strip().split()]
                if parts[0] != 0:
                    raise OSError("PAL hardware RF-SIC readback mismatch (-EIO)")
                return orig_w2(p, f"{parts[0]} {parts[1]} {parts[2]} {parts[3]} {parts[4]} {parts[5]} 0 0 32 0 0 0 0 0\n", *a, **kw)
            if p == dnr_p:
                y, c, dh, mtf, ire0 = [int(x) for x in txt.strip().split()]
                return orig_w2(p, f"{y} {c} {y} {c} {dh} {dh} {mtf} {mtf} {ire0} 1\n", *a, **kw)
            if p == cti_p:
                v = int(txt.strip())
                return orig_w2(p, f"{v} {v}\n", *a, **kw)
            if p == fmwb_p:
                v = int(txt.strip())
                return orig_w2(p, f"{v} {v}\n", *a, **kw)
            return orig_w2(p, txt, *a, **kw)
        with patch.object(Path, "write_text", pal_hw_write):
            code, pbody = self.request("POST", "/api/video-preset", '{"preset":"default"}', headers)
            self.assertEqual(code, 200, pbody)
            pout = json.loads(pbody)
            self.assertEqual(pout["video_phase2"]["rfsic"], 0)
            self.assertEqual(pout["video_phase2"]["b5_wiener"], 1)
            self.assertEqual(self.settings.rfsic, 1)  # saved NTSC preference preserved!
            code, p2body = self.request("POST", "/api/video-phase2", '{"rfsic":1,"yc_align":1,"asym_iq":1,"cfl":1,"b5_wiener":1}', headers)
            self.assertEqual(code, 200, p2body)
            self.assertEqual(json.loads(p2body)["rfsic"], 0)
            self.server.restore_video_phase2()

        js = self.request("GET", "/app.js")[1]
        for marker in (b"isPalCore", b"applyCoreLabels", b"Line 23 WSS", b"5.0 MHz", b"RF-SIC N/A (PAL)", b"Teletext subtitles"):
            self.assertIn(marker, js)

    def test_pal_teletext_video_cc_and_multichunk_drain(self):
        from hps import fpga_core
        from hps.teletext_decoder import build_header_packet, build_row_packet, packet_to_sysfs_words

        tmp = Path(self.tmp.name)
        fw = tmp / "fw_ttx"
        cdir = fw / "cores"
        cdir.mkdir(parents=True)
        pal_rbf = cdir / "pal.core.rbf"
        pal_rbf.write_bytes(b"PAL-TTX-FABRIC")
        (fw / "SHA256SUMS").write_text(f"{fpga_core.sha256_file(pal_rbf)}  cores/pal.core.rbf\n", encoding="utf-8")
        cfile = tmp / "ttx_core_sel"
        afile = tmp / "ttx_core_act"
        afile.write_text("pal\n", encoding="utf-8")

        self.server.core_firmware_dir = fw
        self.server.core_file = cfile
        self.server.core_active_file = afile

        cc_en_p = self.sysfs_dir / "video_cc_en"
        cc_cells_p = self.sysfs_dir / "video_cc_cells"
        cc_p = self.sysfs_dir / "video_cc"
        deint_p = self.sysfs_dir / "video_deint"
        cc_en_p.write_text("0 0\n")
        cc_cells_p.write_text("")
        cc_p.write_text("0\n")
        deint_p.write_text("1 1 1 1 0\n")
        self.settings.save(cc_mode="cc1")  # saved NTSC preference must remain untouched!

        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        orig_w = Path.write_text
        def fake_w(p, txt, *a, **kw):
            if p == cc_en_p:
                v = txt.strip()
                return orig_w(p, f"{v} {v}\n", *a, **kw)
            return orig_w(p, txt, *a, **kw)

        with patch.object(Path, "write_text", fake_w):
            # Reject NTSC CC mode on PAL core
            self.assertEqual(self.request("POST", "/api/video-cc", '{"mode":"cc1"}', headers)[0], 400)
            # Enable PAL Teletext Page 888
            code, body = self.request("POST", "/api/video-cc", '{"mode":"888"}', headers)
            self.assertEqual(code, 200, body)
            st = json.loads(body)
            self.assertEqual(st["standard"], "teletext")
            self.assertEqual(st["mode"], "888")
            self.assertTrue(st["enabled_applied"])
            self.assertEqual(self.settings.ttx_mode, "888")
            self.assertEqual(self.settings.cc_mode, "cc1")  # NTSC setting untouched!
            self.assertEqual(Settings(self.path).ttx_mode, "888")

            # Build 2 full WST packets (42 words total) and deliver in realistic 16-word kernel FIFO chunks
            hdr = build_header_packet(888, erase=True, subtitle=True)
            row = build_row_packet(8, 22, "PAL PAGE 888 OK", boxed=True, color=3)  # yellow -> AMBER
            words = packet_to_sysfs_words(hdr) + packet_to_sysfs_words(row)
            hex_words = [f"{(f << 16) | (b2 << 8) | b1:05x}" for f, b1, b2 in words]
            chunks = [
                "1 " + " ".join(hex_words[0:16]) + "\n",
                "1 " + " ".join(hex_words[16:32]) + "\n",
                "1 " + " ".join(hex_words[32:42]) + "\n",
            ]
            orig_r = Path.read_text
            def fake_r(p, *a, **kw):
                if p == cc_p and chunks:
                    return chunks.pop(0)
                return orig_r(p, *a, **kw)
            with patch.object(Path, "read_text", fake_r):
                self.server.poll_video_cc()

            self.assertEqual(chunks, [])  # All 3 chunks drained in a single poll_video_cc()!
            self.assertEqual(self.server.ttx_decoder.displayed_lines(), ["PAL PAGE 888 OK"])
            self.assertIn("6P6A6L", cc_cells_p.read_text())

            # /api/status exposes Teletext telemetry cleanly
            api_st = json.loads(self.request("GET", "/api/status")[1])
            vc = api_st["video_cc"]
            self.assertEqual(vc["standard"], "teletext")
            self.assertEqual(vc["active_page"], 888)
            self.assertEqual(vc["subtitle_pages"], [888])
            self.assertEqual(vc["packets_decoded"], 2)
            self.assertEqual(vc["lines"], ["PAL PAGE 888 OK"])

    def test_pal_direct_576p_576i_live_switching(self):
        from hps import fpga_core
        from hps.osd_renderer import format_osd_rows

        tmp = Path(self.tmp.name)
        fw = tmp / "fw_pal576"
        cdir = fw / "cores"
        cdir.mkdir(parents=True)
        pal_rbf = cdir / "pal.core.rbf"
        pal_rbf.write_bytes(b"PAL-ALLINONE-FABRIC")
        (fw / "SHA256SUMS").write_text(f"{fpga_core.sha256_file(pal_rbf)}  cores/pal.core.rbf\n", encoding="utf-8")
        cfile = tmp / "pal576_core_sel"
        afile = tmp / "pal576_core_act"
        afile.write_text("ntsc\n", encoding="utf-8")

        self.server.core_firmware_dir = fw
        self.server.core_file = cfile
        self.server.core_active_file = afile
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}

        # /api/pal-output rejects with 409 when NTSC core is active
        self.assertEqual(self.request("POST", "/api/pal-output", '{"output":"576p"}', headers)[0], 409)

        # Activate PAL core and save custom 720p50 settings (must stay untouched by 576p/576i!)
        afile.write_text("pal\n", encoding="utf-8")
        self.settings.save(zoom_mode=1, zoom_vstart_pal=52)
        zoom_p = self.sysfs_dir / "video_zoom"
        deint_p = self.sysfs_dir / "video_deint"
        wss_p = self.sysfs_dir / "video_wss"
        osd_cells_p = self.sysfs_dir / "video_osd_cells"
        zoom_p.write_text("1 52 1 52\n")
        deint_p.write_text("1 0 0 0 0\n")
        wss_p.write_text("1 1 0008\n")
        osd_cells_p.write_text("")

        orig_w = Path.write_text
        def fake_zw(p, txt, *a, **kw):
            if p == zoom_p:
                m, vs = txt.strip().split()
                return orig_w(p, f"{m} {vs} {m} {vs}\n", *a, **kw)
            return orig_w(p, txt, *a, **kw)

        with patch.object(Path, "write_text", fake_zw):
            # Validation rejects unknown output/hmode/aspect
            self.assertEqual(self.request("POST", "/api/pal-output", '{"output":"480p"}', headers)[0], 400)
            self.assertEqual(self.request("POST", "/api/pal-output", '{"aspect":1}', headers)[0], 400)

            # Switch 720p50 -> 576p50 Rec.601 4:3 -> mode=0, vstart=96
            code, b1 = self.request("POST", "/api/pal-output", '{"output":"576p","hmode":0,"aspect":0}', headers)
            self.assertEqual(code, 200, b1)
            r1 = json.loads(b1)
            self.assertEqual((r1["mode_applied"], r1["vstart_applied"], r1["pal_output_applied"]), (0, 96, "576p"))
            self.assertEqual((self.settings.zoom_mode, self.settings.zoom_vstart_pal), (1, 52))

            # Switch 576p50 -> 576i50 1:1 Raw 4fsc 4:3 -> mode=0, vstart=99 (96 | 2 | 1)
            code, b2 = self.request("POST", "/api/pal-output", '{"output":"576i","hmode":1,"aspect":0}', headers)
            self.assertEqual(code, 200, b2)
            r2 = json.loads(b2)
            self.assertEqual((r2["mode_applied"], r2["vstart_applied"], r2["pal_output_applied"]), (0, 99, "576i"))
            reloaded = Settings(self.path)
            self.assertEqual((reloaded.pal_output, reloaded.pal_sd_hmode, reloaded.pal_sd_aspect), ("576i", 1, 0))

            # /api/status + push_osd_cells annotate active 576i mode as '576i' / '576i RAW' (including batched snapshot)
            snap_p = self.sysfs_dir / "video_snapshot"
            snap_p.write_text("video_zoom=0 99 0 99\nvideo_deint=1 0 0 0 2\n")
            st576 = json.loads(self.request("GET", "/api/status")[1])
            self.assertEqual(st576["video_deint"]["mode"], "576i")
            self.assertEqual(st576["video_zoom"]["pal_output_applied"], "576i")
            self.server.push_osd_cells(force=True, web_address="192.0.2.50:8080", idle_only=False)
            self.assertIn("576i RAW", "".join(ch for _, ch in format_osd_rows(None, st576["video_deint"], None, None, None)[1]))
            self.assertIn("576i RAW", osd_cells_p.read_text().splitlines()[1][1::2])
            snap_p.unlink()

            # restore_video_zoom restores 576i (0 99) cleanly across boot
            orig_w(zoom_p, "0 36 0 36\n")
            self.server.restore_video_zoom()
            self.assertEqual(zoom_p.read_text().strip(), "0 99 0 99")

            # PAL Line 23 WSS Auto-Anamorphic engages mode=2 (VIC 22) keeping vstart=99, then restores aspect=0 (VIC 21)
            wss_p.write_text("1 2 0007\n")
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertTrue(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "2 99 2 99")
            wss_p.write_text("0 3 0000\n")
            for _ in range(3):
                self.server.poll_video_wss()
            self.assertFalse(self.server._wss_auto_engaged)
            self.assertEqual(zoom_p.read_text().strip(), "0 99 0 99")

            # Switch back to 720p50 -> restores saved 720p50 zoom_mode=1, zoom_vstart_pal=52!
            code, b3 = self.request("POST", "/api/pal-output", '{"output":"720p"}', headers)
            self.assertEqual(code, 200, b3)
            r3 = json.loads(b3)
            self.assertEqual((r3["mode_applied"], r3["vstart_applied"], r3["pal_output_applied"]), (1, 52, "720p"))

            # Verify UI markup & JS include PAL live resolution switcher
            html = self.request("GET", "/")[1]
            js = self.request("GET", "/app.js")[1]
            self.assertIn(b'id="pal-output"', html)
            self.assertIn(b'/api/pal-output', js)
            self.assertIn(b'576i Native Interlaced (1:1)', js)

    def test_live_core_switch_and_auto_standard_detection(self):
        import time
        from hps import fpga_core

        tmp = Path(self.tmp.name)
        fw = tmp / "fw_live"
        cdir = fw / "cores"
        cdir.mkdir(parents=True)
        for cname, payload in (("ntsc", b"NTSC-RBF"), ("direct480", b"D480-RBF"), ("pal", b"PAL-RBF")):
            (cdir / f"{cname}.core.rbf").write_bytes(payload)
        (fw / "SHA256SUMS").write_text(
            "".join(f"{fpga_core.sha256_file(cdir / f'{n}.core.rbf')}  cores/{n}.core.rbf\n" for n in ("ntsc", "direct480", "pal")),
            encoding="utf-8",
        )
        cfile = tmp / "live_sel"
        afile = tmp / "live_act"
        afile.write_text("ntsc\n", encoding="utf-8")

        switches = []
        steps_seen = []
        def fake_switch(target, *, on_step=None):
            switches.append(target)
            if on_step:
                on_step("Programming FPGA fabric…")
                steps_seen.append(target)
            afile.write_text(f"{target}\n", encoding="utf-8")
            cfile.write_text(f"{target}\n", encoding="utf-8")

        self.server.core_firmware_dir = fw
        self.server.core_file = cfile
        self.server.core_active_file = afile
        self.server.switch_core_fn = fake_switch
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}

        # 1. Live switch to direct480 updates active core and remembers preferred_ntsc_core='direct480'
        code, body = self.request("POST", "/api/fpga-core", '{"core":"direct480","apply":"live","sync":true}', headers)
        self.assertEqual(code, 200, body)
        st = json.loads(body)
        self.assertEqual(st["active"], "direct480")
        self.assertTrue(st["live_switch_supported"])
        self.assertTrue(st["dual_standard_installed"])
        self.assertEqual(st["preferred_ntsc_core"], "direct480")
        self.assertEqual(switches, ["direct480"])

        # 2. Live switch to pal keeps preferred_ntsc_core='direct480'
        code, body = self.request("POST", "/api/fpga-core", '{"core":"pal","apply":"live","sync":true}', headers)
        self.assertEqual(code, 200, body)
        st = json.loads(body)
        self.assertEqual(st["active"], "pal")
        self.assertTrue(st["is_pal"])
        self.assertEqual(st["preferred_ntsc_core"], "direct480")

        # 3. Toggle /api/fpga-auto-standard validates bool and persists
        self.assertEqual(self.request("POST", "/api/fpga-auto-standard", '{"auto_detect_standard":1}', headers)[0], 400)
        code, body = self.request("POST", "/api/fpga-auto-standard", '{"auto_detect_standard":false}', headers)
        self.assertEqual(code, 200)
        self.assertFalse(json.loads(body)["auto_detect_standard"])
        self.assertFalse(self.settings.auto_detect_standard)

        # 4. Auto-detect probes only when enabled, and switches PAL -> preferred_ntsc_core ('direct480') after 2 agreeing hits
        deint_p = self.sysfs_dir / "video_deint"
        deint_p.write_text("0 0 0 0 0\n")  # unlocked (video_active=False)
        ntsc_obs = {"standard": "ntsc", "confidence": 0.99, "f_p5_mhz": 7.64, "band_ratio_db": 24.0}
        self.server.rf_probe_fn = lambda: ntsc_obs
        self.server.auto_std_ctrl.probe_interval_s = 0.0
        self.server.auto_std_ctrl.cooldown_s = 0.0

        # Disabled -> no switch
        self.assertIsNone(self.server.poll_auto_standard())
        self.assertEqual(switches, ["direct480", "pal"])

        # Re-enable -> 1st probe builds candidate, 2nd probe triggers switch back to direct480!
        self.request("POST", "/api/fpga-auto-standard", '{"auto_detect_standard":true}', headers)
        self.assertIsNone(self.server.poll_auto_standard())
        triggered = self.server.poll_auto_standard()
        self.assertEqual(triggered, "direct480")
        # Wait briefly for async switch worker thread
        deadline = time.monotonic() + 3.0
        while self.server.fpga_core_info()["switching"] and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(self.server.fpga_core_info()["active"], "direct480")

        # 5. Busy error leaves selected core untouched (no false pending_reboot); reboot_required arms core_file
        def fail_busy(target, *, on_step=None):
            raise fpga_core.LiveSwitchError("RF capture recording is active", busy=True)
        self.server.switch_core_fn = fail_busy
        code, body = self.request("POST", "/api/fpga-core", '{"core":"pal","apply":"live","sync":true}', headers)
        self.assertEqual(code, 409)
        self.assertFalse(json.loads(body)["reboot_required"])
        self.assertFalse(self.server.fpga_core_info()["pending_reboot"])

        def fail_reboot(target, *, on_step=None):
            raise fpga_core.LiveSwitchError("DMA quarantined", reboot_required=True)
        self.server.switch_core_fn = fail_reboot
        code, body = self.request("POST", "/api/fpga-core", '{"core":"pal","apply":"live","sync":true}', headers)
        self.assertEqual(code, 409)
        err = json.loads(body)
        self.assertTrue(err["reboot_required"])
        self.assertEqual(cfile.read_text(encoding="utf-8").strip(), "pal")

        html = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b'id="core-switch-btn"', html)
        self.assertIn(b'id="core-auto-std"', html)
        self.assertIn(b'/api/fpga-auto-standard', js)

    def test_rf_diagnostics_workbench_endpoint_and_interlocks(self):
        calls = []
        fake_payload = {
            "available": True, "active_std": "ntsc", "lines_aligned": 16, "line_us": 63.556,
            "spec_max_mhz": 18.0, "elapsed_ms": 48.2,
            "metrics": {"rms": 160.0, "video_cnr_db": 62.0, "rf_mtf_tilt_db": -16.5, "efm_snr_db": 40.0,
                        "aud_l_db": 35.0, "aud_r_db": 34.0, "ac3_snr_db": 18.0, "sync_tip_ire": -40.5,
                        "blank_ire": 0.0, "pedestal_ire": 7.5, "white_peak_ire": 95.0, "burst_pp_ire": 38.0,
                        "chroma_peak_pct": 85.0, "dropout_pct": 0.02, "pal_v_balance_deg": 0.0, "burst_locked": True},
            "spec_db": [-60.0] * 256, "wave_min": [0.0] * 320, "wave_mean": [0.0] * 320, "wave_max": [0.0] * 320,
            "vec_grid_size": 64, "vec_range_ire": 65.0, "vec_max": 12, "vec_pts": [[32, 32, 12]],
        }
        def fake_diag(hint):
            calls.append(hint)
            return fake_payload
        self.server.rf_diag_fn = fake_diag

        # 1. Clean snapshot returns 200 with expected scope arrays and standard hint
        code, body = self.request("GET", "/api/rf-diag")
        self.assertEqual(code, 200, body)
        res = json.loads(body)
        self.assertEqual(res["active_std"], "ntsc")
        self.assertEqual(calls, ["ntsc"])

        # 2. Core switching and PC replay interlocks return 409 busy without invoking probe
        self.server._core_switching_event.set()
        try:
            code, body = self.request("GET", "/api/rf-diag")
            self.assertEqual(code, 409)
            self.assertTrue(json.loads(body)["busy"])
            self.assertEqual(len(calls), 1)
        finally:
            self.server._core_switching_event.clear()

        with patch.object(self.settings, "status", return_value=dict(selected="digital", rf_source=None, state="Running")):
            code, body = self.request("GET", "/api/rf-diag")
            self.assertEqual(code, 409)
            self.assertTrue(json.loads(body)["busy"])
            self.assertEqual(len(calls), 1)

        # 3. Verify UI includes collapsible Workbench canvases (collapsed by default) & /api/rf-diag wiring
        html = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b'id="rf-diag-details"', html)
        self.assertIn(b'id="cv-spectrum"', html)
        self.assertIn(b'id="cv-waveform"', html)
        self.assertIn(b'id="cv-vector"', html)
        self.assertIn(b'id="rf-diag-ref"', html)
        self.assertIn(b'id="rf-diag-png"', html)
        self.assertIn(b'id="rf-adc-span"', html)
        self.assertIn(b'/api/rf-diag', js)
        self.assertIn(b'drawAdcAndAdvisor', js)

    def test_video_doc_endpoint_presets_snapshot_and_ui(self):
        headers = {"Content-Type": "application/json", "X-Endgame-Token": self.server.token}
        # 1. Unavailable when video_doc sysfs file does not exist
        self.assertEqual(self.request("POST", "/api/video-doc", '{"doc_mode":2}', headers)[0], 409)

        doc_p = self.sysfs_dir / "video_doc"
        dnr_p = self.sysfs_dir / "video_dnr"
        cti_p = self.sysfs_dir / "video_cti"
        fmwb_p = self.sysfs_dir / "video_fm_wb"
        doc_p.write_text("1 1 12 4\n")
        dnr_p.write_text("0 0 0 0 0 0 0 0 0 0\n")
        cti_p.write_text("0 0\n")
        fmwb_p.write_text("0 0\n")

        # Validation rejects invalid doc_mode values, bools, and extra keys
        for bad in ('{"doc_mode":3}', '{"doc_mode":-1}', '{"doc_mode":true}', '{"doc_mode":"1"}', '{}', '{"doc_mode":1,"x":0}'):
            self.assertEqual(self.request("POST", "/api/video-doc", bad, headers)[0], 400, bad)

        orig_w = Path.write_text
        def fake_hw_w(p, txt, *a, **kw):
            if p == doc_p:
                m = int(txt.strip())
                return orig_w(p, f"{m} {m} 25 7\n", *a, **kw)
            if p == dnr_p:
                y, c, dh, mtf, ire0 = [int(x) for x in txt.strip().split()]
                return orig_w(p, f"{y} {c} {y} {c} {dh} {dh} {mtf} {mtf} {ire0} {ire0}\n", *a, **kw)
            if p in (cti_p, fmwb_p):
                v = int(txt.strip())
                return orig_w(p, f"{v} {v}\n", *a, **kw)
            return orig_w(p, txt, *a, **kw)

        with patch.object(Path, "write_text", fake_hw_w):
            # 2. Direct /api/video-doc switches to Heavy Rot (2) and persists across Settings reload
            code, body = self.request("POST", "/api/video-doc", '{"doc_mode":2}', headers)
            self.assertEqual(code, 200, body)
            st = json.loads(body)
            self.assertEqual(st, dict(requested=2, applied=2, temp_units=25, spat_units=7))
            self.assertEqual(self.settings.doc_mode, 2)
            self.assertEqual(Settings(self.path).doc_mode, 2)

            # 3. Preset mapping: raw -> 0, default -> 1, noisy_clv -> 2, animation -> 1
            for preset_name, expected_doc in (("raw", 0), ("default", 1), ("noisy_clv", 2), ("animation", 1)):
                code, pbody = self.request("POST", "/api/video-preset", json.dumps({"preset": preset_name}), headers)
                self.assertEqual(code, 200, pbody)
                pres = json.loads(pbody)
                self.assertEqual(pres["video_doc"]["requested"], expected_doc)
                self.assertEqual(pres["video_doc"]["applied"], expected_doc)
                self.assertEqual(self.settings.doc_mode, expected_doc)

            # 4. restore_video_doc restores saved mode after core switch / boot
            self.settings.save(doc_mode=2)
            orig_w(doc_p, "1 1 0 0\n")
            self.server.restore_video_doc()
            self.assertEqual(doc_p.read_text().strip(), "2 2 25 7")

        # 5. Batched video_snapshot includes video_doc in /api/status
        snap_p = self.sysfs_dir / "video_snapshot"
        snap_p.write_text("video_doc=2 2 100 40\nvideo_deint=1 0 0 0 0\n")
        try:
            api_st = json.loads(self.request("GET", "/api/status")[1])
            self.assertEqual(api_st["video_doc"], dict(requested=2, applied=2, temp_units=100, spat_units=40))
        finally:
            snap_p.unlink()

        # 6. Verify HTML & JS include DOC selector, health card, and /api/video-doc
        html = self.request("GET", "/")[1]
        js = self.request("GET", "/app.js")[1]
        self.assertIn(b'id="dnr-doc"', html)
        self.assertIn(b'id="h-doc-card"', html)
        self.assertIn(b'/api/video-doc', js)
        self.assertIn(b'showDoc', js)

        # 7. Verify HDMI OSD renders DOC mode badge + Auto-Switch Row 2 notice banner cleanly
        from hps.osd_renderer import format_osd_rows, render_osd_payload
        r_nrm = "".join(ch for _, ch in format_osd_rows(None, None, None, None, None, doc={"applied": 1})[0])
        r_hvy = "".join(ch for _, ch in format_osd_rows(None, None, None, None, None, doc={"applied": 2})[0])
        r_off = "".join(ch for _, ch in format_osd_rows(None, None, None, None, None, doc={"applied": 0})[0])
        self.assertIn("DOC:NRM", r_nrm)
        self.assertIn("DOC:HVY", r_hvy)
        self.assertIn("DOC:OFF", r_off)
        osd_p = render_osd_payload(None, None, None, None, None, doc={"applied": 2}, notice="AUTO-SWITCH -> PAL 720p/576p")
        osd_lines = osd_p.splitlines()
        self.assertIn("DOC:HVY", osd_lines[0][1::2])
        self.assertIn("AUTO-SWITCH -> PAL 720p/576p", osd_lines[2][1::2])
        self.assertTrue(osd_lines[2].startswith("7 "))  # bg_en=1 + CYAN=3 -> '7'

if __name__ == "__main__": unittest.main()
