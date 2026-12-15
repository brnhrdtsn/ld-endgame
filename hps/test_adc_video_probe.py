"""Fault/cleanup checks for the bounded hardware bring-up tool."""
from contextlib import contextmanager
import itertools
import struct
import unittest
from unittest.mock import patch
from hps import adc_video_probe as probe


class ProbeTest(unittest.TestCase):
    def run_probe(self, *, capability=True, fault=False, cleanup_error=False, owned=True):
        state = dict(mode=0, reads=0, writes=[], closed=False, published=[])
        @contextmanager
        def lease(_):
            yield owned
        def read(fd, size, offset):
            self.assertEqual((fd, size, offset), (9, 4, 124))
            state['reads'] += 1
            value = probe.MAGIC | state['mode'] | (state['mode'] << 2)
            if not capability:
                value = 0
            if fault and state['reads'] == 4:
                value |= 0x40
            return struct.pack('=I', value)
        def write(fd, data, offset):
            self.assertEqual((fd, offset), (9, 124))
            value, = struct.unpack('=I', data)
            self.assertIn(value, (probe.MAGIC, probe.MAGIC | 1))
            state['writes'].append(value & 3)
            if cleanup_error and state['writes'] == [0, 1, 0]:
                raise OSError('cleanup write failed')
            state['mode'] = value & 3
            return 4
        def close(fd):
            self.assertEqual(fd, 9)
            state['closed'] = True
        with patch('sys.argv', ['probe', '--seconds', '1', '--runtime', '/unused/playback.json']), \
             patch.object(probe, 'adc_lease', lease), \
             patch.object(probe, 'priority_waiting', return_value=False), \
             patch.object(probe.os, 'open', return_value=9) as opened, \
             patch.object(probe.os, 'pread', read), patch.object(probe.os, 'pwrite', write), \
             patch.object(probe.os, 'close', close), patch.object(probe.signal, 'signal'), \
             patch.object(probe.time, 'sleep'), \
             patch.object(probe.time, 'monotonic', side_effect=itertools.count(0, .1)), \
             patch.object(probe, 'publish', side_effect=lambda *a, **kw: state['published'].append(kw)), \
             patch('builtins.print'):
            try:
                probe.main()
            except (RuntimeError, OSError) as error:
                state['error'] = str(error)
            state['opened'] = opened.called
        return state

    def test_bounded_success_turns_source_off(self):
        state = self.run_probe()
        self.assertNotIn('error', state)
        self.assertEqual(state['writes'], [0, 1, 0])
        self.assertTrue(state['closed'])
        self.assertEqual(state['published'][-1]['phase'], 'idle')

    def test_legacy_image_never_written(self):
        state = self.run_probe(capability=False)
        self.assertIn('qualified ADC', state['error'])
        self.assertEqual(state['writes'], [])
        self.assertTrue(state['closed'])

    def test_source_fault_cleans_up(self):
        state = self.run_probe(fault=True)
        self.assertIn('faulted', state['error'])
        self.assertEqual(state['writes'], [0, 1, 0])
        self.assertTrue(state['closed'])
        self.assertEqual(state['published'][-1]['phase'], 'error')

    def test_failed_off_still_closes_and_reports_error(self):
        state = self.run_probe(cleanup_error=True)
        self.assertIn('cleanup write failed', state['error'])
        self.assertTrue(state['closed'])
        self.assertEqual(state['published'][-1]['phase'], 'error')

    def test_busy_owner_never_opens_device(self):
        state = self.run_probe(owned=False)
        self.assertIn('already owned', state['error'])
        self.assertFalse(state['opened'])
        self.assertEqual(state['writes'], [])


if __name__ == '__main__':
    unittest.main()
