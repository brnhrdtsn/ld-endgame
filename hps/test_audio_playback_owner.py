import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from hps.audio_playback_owner import command_for, publish, supervise
from hps.audio_web import Settings, decoder_resampler
from hps.rf_ethadc import wait_for_audio
import threading

class OwnerTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux file locking")
    def test_sender_waits_for_sinc_and_allows_cubic(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            settings = Settings(base/"settings.json")
            runtime = base/"playback.json"
            env = base/"ethadc.env"
            lock = base/"ethadc-audio.lock"
            stop = threading.Event()
            with decoder_resampler(settings, "digital", runtime, env) as mode:
                self.assertEqual(mode, "best")
                env.write_text("ETHADC_ENABLED=1\n")
                with patch.object(stop, "wait", side_effect=lambda _: stop.set()) as waited:
                    self.assertFalse(wait_for_audio(lock, stop))
                    waited.assert_called_once()
            stop.clear()
            for source in ("digital", "analog"):
                with decoder_resampler(settings, source, runtime, env) as mode:
                    self.assertEqual(mode, "cubic")
                    self.assertTrue(wait_for_audio(lock, stop))

    def test_commands_and_limits(self):
        for source, module in (("digital", "hps.efm_network_run"), ("analog", "hps.audio_selected_analog_run")):
            command = command_for(source, 12, 60, "127.0.0.1", "127.0.0.1")
            self.assertIn(module, command)
            self.assertIn("--packed-rf", command)
        with self.assertRaises(ValueError): command_for("analog", 12, 61, "", "")
        with self.assertRaises(ValueError): command_for("dts", 12, 10, "", "")

    def test_snapshot_and_stale_status(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp); runtime=path/"status.json"; settings=Settings(path/"settings.json", runtime)
            settings.save("digital")
            publish(runtime, source="digital", preference="digital", session=1, phase="running", message="Ready")
            settings.save("analog")
            status=settings.status()
            self.assertEqual(status["selected"], "digital")
            self.assertEqual(status["active_preference"], "digital")
            self.assertEqual(status["preference"], "analog")
            self.assertFalse(status["automatic_fallback"])
            with patch("hps.audio_web.time.monotonic", return_value=json.loads(runtime.read_text())["updated"]+6):
                self.assertIsNone(settings.status()["selected"])
            publish(runtime, source="digital", preference="digital", session=1, phase="idle", message="Complete")
            self.assertIsNone(settings.status()["selected"])

    def test_completion_and_failure_never_fallback(self):
        for code in (0, 1):
            with tempfile.TemporaryDirectory() as tmp:
                path=Path(tmp);runtime=path/"status.json"
                script="import json,pathlib,sys;pathlib.Path('network-7.json').write_text(json.dumps({'status':'PASS','session':7}));sys.exit("+str(code)+")"
                if code:
                    with self.assertRaises(RuntimeError): supervise([sys.executable,"-c",script],path,runtime,"digital",7)
                    self.assertEqual(json.loads(runtime.read_text())["phase"], "error")
                else:
                    self.assertEqual(supervise([sys.executable,"-c",script],path,runtime,"digital",7)["status"], "PASS")
                    self.assertEqual(json.loads(runtime.read_text())["phase"], "idle")
                self.assertEqual(json.loads(runtime.read_text())["source"], "digital")
                with self.assertRaises(ValueError): supervise([],path,runtime,"digital",7)

if __name__ == "__main__": unittest.main()
