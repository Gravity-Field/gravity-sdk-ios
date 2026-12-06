#!/usr/bin/env python3
"""Loopback-only form acceptance backend for the example app and UI tests."""
import argparse
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

records = []
lock = threading.Lock()
offline = False
preparation_release = threading.Event()


def campaign(base, location):
    parsed = urlsplit(location)
    parts = parsed.path.strip('/').split('/')
    method = parts[1] if len(parts) > 1 else 'modal'
    flow = parts[2] if len(parts) > 2 else 'none'
    run = parse_qs(parsed.query).get('run', ['manual'])[0]
    tracking = lambda name: base + '/track/' + run + '/' + name
    def submit(effect):
        return {'action': 'submit_form', 'event': {'type': 'survey-v1', 'name': 'Survey'},
                'default': {'do': [effect]}, 'closeOnClick': True}
    def content(identifier, step=None):
        elements = [
            {'type': 'text', 'text': 'Destination form' if step else 'Share your feedback'},
            {'type': 'text-input', 'attributeName': 'feedback', 'placeholder': 'Feedback', 'required': True,
             'minLength': 3, 'maxLength': 120, 'style': {'size': {'height': 100}, 'padding': {'top': 8, 'bottom': 8, 'left': 8, 'right': 8}}},
            {'type': 'option-select', 'attributeName': 'rating', 'displayFormat': 'rating', 'required': True,
             'options': [dict(value=n, **({'onClick': submit({'effect': 'none'})} if flow == 'option' and n == 4 else {})) for n in range(1, 6)]},
            {'type': 'button', 'text': 'Submit', 'onClick': submit({'effect': 'close'} if step else
                ({'effect': 'open_step', 'step': 2} if flow in ('effect', 'failed') else {'effect': 'none'})),
             'style': {'padding': {'top': 12, 'bottom': 12, 'left': 24, 'right': 24}, 'backgroundColor': '#315CF5'}},
            {'type': 'text', 'text': 'Thanks — your feedback was accepted',
             'visibleWhen': {'attributeName': 'submitted', 'operator': 'equal', 'value': 'true'}}]
        if method in ('inline', 'snackbar'):
            elements[0]['visibleWhen'] = {'attributeName': 'submitted', 'operator': 'is_not_empty'}
        if flow == 'ordinary' and not step:
            elements.insert(3, {'type': 'button', 'text': 'Next step',
                               'onClick': {'action': 'open_step', 'step': 2, 'closeOnClick': True}})
        result = {'contentId': identifier, 'contentType': 'native', 'deliveryMethod': method,
            'variables': {'frameUI': {'container': {'style': {'backgroundColor': '#FFFFFF', 'cornerRadius': 16,
                'padding': {'top': 36, 'bottom': 16, 'left': 16, 'right': 16}}},
                'close': {'onClick': {'action': 'close'}, 'style': {'size': {'width': 28, 'height': 28},
                    'positioned': {'top': 8, 'right': 8}}}}, 'elements': elements,
                'onClose': {'action': 'close'}},
            'events': [{'type': 'submit_form', 'urls': [tracking('submit-' + identifier)]},
                       {'type': 'close', 'urls': [tracking('close-' + identifier)]},
                       {'type': 'visible_impression', 'urls': [tracking('visible-' + identifier)]}]}
        if method == 'snackbar':
            result['templateSystemName'] = 'snackbar-2'
            result['variables']['frameUI']['params'] = {'duration': 30}
        if step is not None:
            result['step'] = step
        return result
    return {'payload': [{'campaignId': method + '-' + run, 'experienceId': 'form-experience',
        'variationId': 'form-variation', 'decisionId': 'form-decision',
        'contents': ([content('root')] if method in ('inline', 'snackbar') else [content('root'), content('destination', 2)])}]}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, value, status=200):
        body = json.dumps(value, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == '/records':
            with lock:
                snapshot = list(records)
            return self.reply(snapshot)
        with lock:
            records.append({'method': 'GET', 'path': self.path, 'body': {}})
        if self.path == '/prepare':
            preparation_release.wait(timeout=5)
        self.reply({})

    def do_POST(self):
        global offline
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or '{}')
        if self.path == '/control':
            with lock:
                if body.get('reset'):
                    records.clear()
                    preparation_release.clear()
                offline = body.get('offline', False)
                if body.get('releasePreparation'):
                    preparation_release.set()
            return self.reply({})
        with lock:
            records.append({'method': 'POST', 'path': self.path, 'body': body})
        user = {'uid': 'form-user', 'ses': 'form-session'}
        location = body.get('ctx', {}).get('location', '/forms/modal/none')
        base = 'http://127.0.0.1:' + str(self.server.server_port)
        if self.path == '/visit':
            chosen = campaign(base, location)['payload'][0]['campaignId']
            return self.reply({'user': user, 'campaigns': [{'campaignId': chosen}]})
        if self.path == '/choose':
            return self.reply({'user': user, 'data': [campaign(base, location)]})
        if self.path == '/event':
            return self.reply({'user': user, 'campaigns': []}, 503 if offline else 200)
        self.reply({})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=18731)
    args = parser.parse_args()
    print('Forms mock server on 127.0.0.1:' + str(args.port), flush=True)
    ThreadingHTTPServer(('127.0.0.1', args.port), Handler).serve_forever()
