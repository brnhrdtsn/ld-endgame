"""Read the terminal consumer result without discarding diagnostic log lines."""
import json

def parse_consumer_result(text):
    lines = [line for line in text.splitlines() if line.strip()]
    if not lines:
        raise ValueError('empty consumer log')
    result = json.loads(lines[-1])
    if not isinstance(result, dict) or result.get('status') != 'CAPTURE_PASS':
        raise ValueError('consumer did not report successful completion')
    return result
