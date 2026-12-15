"""Real process/file-lock tests for ADC to replay handoff; no FPGA access."""
import multiprocessing as mp
import itertools
import json
import os
from pathlib import Path
import tempfile
import struct
import time
import unittest
from unittest.mock import patch
from hps.rf_source_owner import adc_lease, stream_lease, priority_waiting, next_session


def live(runtime, ready, stopped):
    with adc_lease(runtime) as owned:
        if not owned:
            return
        ready.set()
        while not priority_waiting(runtime):
            time.sleep(.005)
        # Models draining consumer before releasing ownership.
        time.sleep(.1)
        stopped.set()


def supervisor(runtime, directory, binary):
    from hps.adc_live_owner import main
    with patch('sys.argv',['adc-owner','--enable-adc','--runtime',str(runtime),
                           '--directory',str(directory),'--binary',str(binary),'--analog-binary',str(directory/'fake-analog')]), \
         patch('hps.adc_live_owner.next_session',side_effect=itertools.count(100)):
        main()


class Ownership(unittest.TestCase):
    def test_live_digital_fallback_evidence(self):
        from hps.adc_live_owner import TrackProbe
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'evidence'
            probe = TrackProbe(81)
            def observe(seq, fields, sections, source='digital', session=81):
                path.write_text(f'{session} {seq} {fields} {sections}\n')
                return probe.switch(path, source)
            self.assertFalse(probe.switch(path, 'digital'))
            self.assertFalse(observe(10,600,0,session=80))
            for seq in range(1,5):
                self.assertFalse(observe(seq,seq*60,0))
            self.assertFalse(probe.switch(path, 'digital'))
            self.assertFalse(observe(5,240,0))  # No signal breaks the streak.
            for seq in range(6,10):
                self.assertFalse(observe(seq,(seq-1)*60,0))
            self.assertTrue(observe(10,540,0))
            self.assertEqual(probe.selected,'analog')
            probe.start_session(82)  # Analog DMA error and retry while paused.
            self.assertEqual(probe.selected,'analog')
            for seq in range(1,20):
                self.assertFalse(observe(seq,seq*60,0,'analog',82))
            probe = TrackProbe(81)
            self.assertFalse(observe(1,60,75))  # Silent PCM also counts.
            for seq in range(2,13):
                self.assertFalse(observe(seq,seq*60,75))
            self.assertFalse(observe(13,780,150))  # Decoder recovered.
            for seq in range(14,135):
                self.assertFalse(observe(seq,seq*60,150))
            self.assertEqual(probe.selected,'digital')
            probe.start_session(82)  # Restart decoder in the middle of a pause.
            for seq in range(1,20):
                self.assertFalse(observe(seq,seq*60,0,session=82))
            self.assertFalse(observe(20,1200,70,session=82))  # Resume.
            self.assertEqual(probe.selected,'digital')
            for seq in range(21,24):
                self.assertFalse(observe(seq,1200,70,session=82))  # Input removed.
            self.assertIsNone(probe.selected)
            for seq in range(24,28):
                self.assertFalse(observe(seq,1200+(seq-23)*60,70,session=82))
            self.assertTrue(observe(28,1500,70,session=82))  # New analog-only disc.
            probe = TrackProbe(81)
            for seq in range(1,20):
                self.assertFalse(observe(seq,seq*60,0,'analog'))
            self.assertFalse(observe(20,1140,0,'analog'))
            self.assertFalse(observe(21,1140,0,'analog'))
            self.assertTrue(observe(22,1140,0,'analog'))

    def test_supervisor_stops_child_before_stream_and_resumes(self):
        with tempfile.TemporaryDirectory() as directory:
            directory=Path(directory);runtime=directory/'playback.json'
            binary=directory/'fake-consumer'
            binary.write_text('''#!/usr/bin/env python3
import pathlib,signal,sys,time,os
root=pathlib.Path(sys.argv[4]).parent
run=True
def stop(*args):
 global run
 run=False
signal.signal(signal.SIGTERM,stop)
(root/'child.pid').write_text(str(os.getpid()))
(root/'child.binary').write_text(pathlib.Path(sys.argv[0]).name)
pathlib.Path(sys.argv[4]).write_text('READY')
while run:time.sleep(.01)
(root/'child.stopped').write_text(sys.argv[1])
''')
            binary.chmod(0o755)
            analog = directory/'fake-analog'
            analog.symlink_to(binary)
            from hps.audio_web import Settings
            settings = Settings(directory/'settings.json')
            settings.save('analog')
            process=mp.Process(target=supervisor,args=(runtime,directory,binary))
            process.start()
            def await_session(wanted):
                deadline=time.monotonic()+5
                while time.monotonic()<deadline:
                    state=json.loads(runtime.read_text()) if runtime.exists() else {}
                    if state.get('phase')=='running' and state.get('session')==wanted:return
                    time.sleep(.02)
                self.fail('supervisor did not start session '+str(wanted))
            try:
                await_session(100)
                self.assertEqual(json.loads(runtime.read_text())['source'], 'analog')
                self.assertEqual((directory/'child.binary').read_text(), 'fake-analog')
                first_pid=int((directory/'child.pid').read_text())
                with stream_lease(runtime,timeout=5):
                    self.assertEqual((directory/'child.stopped').read_text(),'100')
                    with self.assertRaises(ProcessLookupError):os.kill(first_pid,0)
                await_session(101)
                second_pid=int((directory/'child.pid').read_text())
                self.assertNotEqual(second_pid,first_pid)
                settings.save('digital')
                await_session(102)
                self.assertEqual(json.loads(runtime.read_text())['source'], 'digital')
                self.assertEqual((directory/'child.binary').read_text(), 'fake-consumer')
                self.assertEqual((directory/'child.stopped').read_text(),'101')
            finally:
                process.terminate();process.join(7)
                if process.is_alive():process.kill();process.join()
            self.assertEqual(process.exitcode,0)
            self.assertEqual(json.loads(runtime.read_text())['phase'],'idle')
            self.assertEqual((directory/'child.stopped').read_text(),'102')

    def test_sessions_follow_hardware_and_reserved_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime=Path(directory)/'playback.json'
            device=Path(directory)/'fake-device';device.touch()
            hardware=2**40
            flags=4
            def status(fd, command, buf, mutate):
                self.assertEqual(command, 0x80204143)
                buf[:]=struct.pack('=6IQ',flags,0,0,0,0,0,hardware)
            with patch('fcntl.ioctl',side_effect=status):
                self.assertEqual(next_session(runtime,device),2**40+1)
                self.assertEqual(next_session(runtime,device),2**40+2)
                flags=0
                with self.assertRaises(RuntimeError):next_session(runtime,device)
                flags=260
                with self.assertRaises(RuntimeError):next_session(runtime,device)
                flags=4;hardware=2**64-1
                with self.assertRaises(OverflowError):next_session(runtime,device)

    def test_preempt_and_resume(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory)/'playback.json'
            ready, stopped = mp.Event(), mp.Event()
            process = mp.Process(target=live, args=(runtime, ready, stopped))
            process.start()
            try:
                self.assertTrue(ready.wait(3))
                with adc_lease(runtime) as second:
                    self.assertFalse(second)
                with stream_lease(runtime, timeout=3):
                    self.assertTrue(stopped.is_set())
                    with adc_lease(runtime) as adc:
                        self.assertFalse(adc)
                    with self.assertRaises(BlockingIOError):
                        with stream_lease(runtime):
                            pass
                with adc_lease(runtime) as resumed:
                    self.assertTrue(resumed)
            finally:
                process.join(3)
                if process.is_alive():
                    process.kill(); process.join()
            self.assertEqual(process.exitcode, 0)

    def test_timeout_does_not_steal_owner(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory)/'playback.json'
            with adc_lease(runtime) as owned:
                self.assertTrue(owned)
                with self.assertRaises(TimeoutError):
                    with stream_lease(runtime, timeout=.02):
                        pass
                self.assertFalse(priority_waiting(runtime))
            with stream_lease(runtime):
                pass

    def test_crashed_adc_releases_owner(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory)/'playback.json'
            ready, stopped = mp.Event(), mp.Event()
            process = mp.Process(target=live, args=(runtime, ready, stopped))
            process.start()
            try:
                self.assertTrue(ready.wait(3))
            finally:
                process.kill(); process.join(3)
            with stream_lease(runtime):
                self.assertFalse(stopped.is_set())


if __name__ == '__main__':
    unittest.main()
