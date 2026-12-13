#!/usr/bin/env python3
"""Opt-in Mistral checks through a localhost recording relay.

Forwards only the synthetic test requests to api.mistral.ai. Records bodies and
provider tool events, never authorization headers or the API key.
"""
import argparse
import http.server
import json
import os
from pathlib import Path
import subprocess
import threading
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--key-file', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--premium-only', action='store_true')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    records = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            self.forward()

        def do_POST(self):
            self.forward()

        def forward(self):
            if not (self.path == '/v1/conversations' or self.path.startswith('/v1/files/')):
                self.send_error(404)
                return
            data = self.rfile.read(int(self.headers.get('Content-Length', '0')))
            request = urllib.request.Request('https://api.mistral.ai' + self.path,
                data=data if self.command == 'POST' else None,
                headers={key: self.headers[key] for key in ('Authorization', 'Content-Type', 'Accept') if self.headers.get(key)},
                method=self.command)
            try:
                with urllib.request.urlopen(request, timeout=90) as response:
                    status, mime, payload = response.status, response.headers.get('Content-Type', 'application/json'), response.read()
            except urllib.error.HTTPError as error:
                status, mime, payload = error.code, 'application/json', error.read()
            events = []
            for line in payload.decode(errors='replace').splitlines():
                if line.startswith('data:') and line[5:].strip() != '[DONE]':
                    try:
                        events.append(json.loads(line[5:]))
                    except json.JSONDecodeError:
                        pass
            executions = [event for event in events if event.get('type') == 'tool.execution.done']
            record = {'path': self.path, 'status': status, 'body': json.loads(data) if data else None,
                      'tool_executions': executions,
                      'event_types': sorted({event.get('type', '') for event in events})}
            records.append(record)
            self.send_response(status)
            self.send_header('Content-Type', mime)
            self.send_header('Content-Length', str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        env = dict(os.environ, MOCCA_MISTRAL_TEST_BASE_URL=f'http://127.0.0.1:{server.server_port}/v1')
        command = ['python3', str(ROOT / 'CandidateTests/check_mistral_compatibility.py'),
                   '--output', str(args.output), '--harness', str(ROOT / 'CandidateTests/check_mistral_native.swift'),
                   '--argument', 'live', '--argument', str(args.key_file), '--argument', 'mistral-type', '--argument', 'recorded-tools']
        if args.premium_only:
            command += ['--argument', 'premium-only']
        result = subprocess.run(command, env=env, text=True, capture_output=True, timeout=240)
        (args.output / 'run.log').write_text(result.stdout + result.stderr)
        executed = {event.get('name') for record in records for event in record['tool_executions']}
        # Premium mode is an API request option; the hosted execution can still
        # report its public tool name as web_search.
        checks = {}
        required = ['web_search_premium'] if args.premium_only else ['web_search', 'web_search_premium', 'code_interpreter']
        for kind in required:
            matching = [r for r in records if any(t.get('type') == kind for t in (r['body'] or {}).get('tools', []))]
            expected = {'web_search', 'web_search_premium'} if kind == 'web_search_premium' else {kind}
            checks[kind] = bool(matching) and all(any(e.get('name') in expected for e in r['tool_executions']) for r in matching)
        passed = result.returncode == 0 and all(checks.values()) and all(record['status'] == 200 for record in records)
        report = {'status': 'PASS' if passed else 'FAIL', 'executed_tools': sorted(executed),
                  'request_tool_execution_checks': checks, 'requests': records, 'runner_returncode': result.returncode}
        text = json.dumps(report, ensure_ascii=False, indent=2)
        secret = args.key_file.read_text().strip()
        assert secret and secret not in text and secret not in result.stdout + result.stderr
        (args.output / 'provider-events.json').write_text(text + '\n')
        print(json.dumps({'status': report['status'], 'executed_tools': sorted(executed), 'requests': len(records)}))
        if not passed:
            print(result.stdout + result.stderr)
            raise SystemExit(1)
    finally:
        server.shutdown()


if __name__ == '__main__':
    main()
