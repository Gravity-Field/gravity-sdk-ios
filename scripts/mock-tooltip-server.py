#!/usr/bin/env python3
"""Deterministic loopback-only iOS tooltip acceptance server; never contacts upstream."""
import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, parse_qs

parser = argparse.ArgumentParser()
parser.add_argument('--port', type=int, default=18741)
parser.add_argument('--evidence', type=Path, help='Optional JSONL request evidence path')
args = parser.parse_args()
if args.evidence:
    args.evidence.parent.mkdir(parents=True, exist_ok=True)
records = []
lock = threading.RLock()
changed = threading.Condition(lock)


def content(selector):
    scenario = selector.removeprefix('tooltip-')
    direction = scenario if scenario in ('top', 'bottom', 'left', 'right') else scenario.removeprefix('flip-') if scenario.startswith('flip-') else 'bottom'
    width = 180 if scenario == 'max-width' else 140 if direction in ('left', 'right') else 230
    config = {'dismissOnTapOutside': scenario not in ('outside-disabled', 'backdrop', 'identity', 'imperative', 'scroll', 'keyboard', 'keyboard-late', 'recreation'),
              'showBackdrop': scenario == 'backdrop', 'backdropColor': '#14283c80',
              'maxWidth': width, 'autoDismissSeconds': 2.25 if scenario == 'timer' else 0}
    elements = [{'type': 'text', 'text': f'Tooltip {scenario}',
                 'style': {'fontSize': 18, 'textColor': '#ffffff'}}]
    if scenario == 'dark-default':
        elements[0]['style'].pop('textColor')
    if scenario in ('flip', 'flip-top'):
        elements.append({'type': 'text', 'text': 'A tall measured body forces the requested placement to flip to the opposite side. ' * 4, 'style': {'fontSize': 18, 'textColor': '#ffffff'}})
    if scenario == 'max-width':
        elements.append({'type': 'text', 'text': 'Long tooltip content remains scrollable at large text sizes. ' * 8,
                         'style': {'fontSize': 20, 'textColor': '#ffffff'}})
    elements.append({'type': 'button', 'text': 'Close tooltip',
                     'onClick': {'action': 'close', 'closeOnClick': False},
                     'style': {'textStyle': {'fontSize': 16, 'color': '#ffffff'}}})
    if scenario == 'ordinary-step':
        elements.insert(1, {'type': 'button', 'text': 'Next step',
                           'onClick': {'action': 'open_step', 'step': 2, 'closeOnClick': True}})
    variables = {'tooltipConfig': config,
                 'positioning': {'direction': direction, 'alignment': 'center', 'offset': '8px', 'allowFlip': scenario not in ('left', 'right')},
                 'frameUI': {'container': {'style': {'backgroundColor': '#263238', 'cornerRadius': 8,
                               'padding': {'left': 12, 'right': 12, 'top': 12, 'bottom': 12}, 'outlineColor': '#90caf9'}},
                             'arrow': {'width': 16, 'height': 8, 'alignment': 'center', 'color': '#263238'}},
                 'elements': elements,
                 'onLoad': {'action': 'load'}, 'onImpression': {'action': 'impression'},
                 'onClose': {'action': 'close'}}
    if scenario == 'dark-default':
        variables['frameUI']['container']['style'].pop('backgroundColor')
        variables['frameUI']['arrow'].pop('color')
    if scenario == 'no-close-config':
        variables.pop('onClose')
    return {'contentId': selector, 'contentType': 'native', 'deliveryMethod': 'tooltip', 'variables': variables,
            'events': [{'type': action, 'urls': [f'http://127.0.0.1:{args.port}/tracking/{name}/{selector}']}
                       for action, name in [('load', 'load'), ('impression', 'impression'),
                                            ('visible_impression', 'visible'), ('close', 'close'), ('open_step', 'step')] if scenario != 'no-close-config' or action != 'close']}


class Handler(BaseHTTPRequestHandler):
    def reply(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def record(self, body):
        value = {'path': urlsplit(self.path).path, 'body': body, 'time': time.monotonic(),
                 'authorization': self.headers.get('Authorization')}
        with lock:
            records.append(value)
            if args.evidence:
                with args.evidence.open('a') as f:
                    f.write(json.dumps(value) + '\n')
            changed.notify_all()

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == '/records':
            with changed:
                expected = {k: int(v[0]) for k, v in parse_qs(urlsplit(self.path).query).items()}
                changed.wait_for(lambda: all(sum((r['path'] == '/' + k if k in ('choose', 'event') else r['path'].startswith('/tracking/' + k + '/')) for r in records) >= n for k, n in expected.items()), timeout=5)
                self.reply(records)
        elif path == '/health':
            self.reply({'ok': True})
        else:
            self.record({})
            self.reply({})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or b'{}')
        path = urlsplit(self.path).path
        if path == '/control':
            with lock:
                if body.get('reset'):
                    records.clear()
            self.reply({'ok': True})
            return
        self.record(body)
        if path == '/choose':
            if any(request.get('selector') == 'tooltip-delayed' for request in body.get('data', [])):
                time.sleep(2)
            result = {'user': {'uid': 'tooltip-local', 'ses': 'tooltip-session'}, 'data': []}
            for request in body.get('data', []):
                selector = request.get('selector', request.get('campaignId', 'tooltip-bottom'))
                result['data'].append({'selector': selector, 'payload': [
                    {'campaignId': selector, 'experienceId': 'tooltip-experience', 'variationId': 'tooltip-variation',
                     'decisionId': 'tooltip-decision', 'contents': [content(selector)] + ([{'contentId': 'tooltip-destination', 'contentType': 'native', 'deliveryMethod': 'modal', 'step': 2, 'variables': {'frameUI': {'container': {'style': {'backgroundColor': '#ffffff'}}}, 'elements': [{'type': 'text', 'text': 'Tooltip destination'}, {'type': 'button', 'text': 'Close destination', 'onClick': {'action': 'close', 'closeOnClick': False}}]}, 'events': []}] if selector == 'tooltip-ordinary-step' else [])}]})
            self.reply(result)
        else:
            self.reply({'user': {'uid': 'tooltip-local', 'ses': 'tooltip-session'}, 'campaigns': []})

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
args.port = server.server_port
print(f'Tooltip mock listening on 127.0.0.1:{args.port}', flush=True)
server.serve_forever()
