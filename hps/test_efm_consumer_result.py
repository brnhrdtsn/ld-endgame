import unittest
from hps.efm_consumer_result import parse_consumer_result
class ConsumerResultTests(unittest.TestCase):
 def test_clean_and_warning_logs(self):
  payload='{"status":"CAPTURE_PASS","pcm_frames":438648}'
  for prefix in ['', 'metadata warning\n', 'warning\n{not a result}\n']:
   self.assertEqual(parse_consumer_result(prefix+payload+'\n')['pcm_frames'],438648)
 def test_incomplete_failed_or_trailing_diagnostics(self):
  for text in ['', 'warning', '{}', '[]', '{"status":"FAILED"}', '{"status":"CAPTURE_PASS"}\nwarning']:
   with self.assertRaises((ValueError,TypeError)):parse_consumer_result(text)
if __name__=='__main__':unittest.main()
