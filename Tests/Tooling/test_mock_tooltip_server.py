"""Checkout-local smoke test: no work-directory fixtures or upstream network."""
import json
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import unittest
from urllib.request import Request, urlopen


class MockTooltipServerTests(unittest.TestCase):
    def test_starts_from_an_unrelated_directory_and_serves_choose_and_tracking(self):
        script = Path(__file__).resolve().parents[2] / 'scripts/mock-tooltip-server.py'
        with tempfile.TemporaryDirectory() as directory:
            process = subprocess.Popen([sys.executable, str(script), '--port', '0'], cwd=directory,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                selector = selectors.DefaultSelector()
                selector.register(process.stdout, selectors.EVENT_READ)
                self.assertTrue(selector.select(timeout=5), 'server must report a loopback listening port')
                line = process.stdout.readline().strip()
                selector.close()
                self.assertTrue(line.startswith('Tooltip mock listening on 127.0.0.1:'), line)
                base = 'http://' + line.split(' on ', 1)[1]
                with urlopen(base + '/health', timeout=3) as reply:
                    self.assertTrue(json.load(reply)['ok'])
                request = Request(base + '/choose', data=json.dumps({'data': [{'selector': 'tooltip-bottom'}]}).encode(),
                                  headers={'Content-Type': 'application/json'})
                with urlopen(request, timeout=3) as reply:
                    content = json.load(reply)['data'][0]['payload'][0]['contents'][0]
                self.assertEqual(content['deliveryMethod'], 'tooltip')
                tracking = content['events'][0]['urls'][0]
                self.assertTrue(tracking.startswith(base + '/tracking/'))
                with urlopen(tracking, timeout=3) as reply:
                    reply.read()
                with urlopen(base + '/records', timeout=3) as reply:
                    records = json.load(reply)
                self.assertEqual([r['path'] for r in records], ['/choose', '/tracking/load/tooltip-bottom'])
            finally:
                process.terminate()
                process.communicate(timeout=5)


if __name__ == '__main__':
    unittest.main()
