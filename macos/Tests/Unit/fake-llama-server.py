#!/usr/bin/env python3
"""Stands in for llama-server in unit tests.

The "model" file's first line selects the behavior:
  ok        healthy; completions echo the request body as the content
  error     completions fail with HTTP 500
  empty     completions return empty content
  exit      exits before becoming healthy
  unhealthy /health never succeeds
  stubborn  like ok, but ignores SIGTERM
Every completion request's user message is appended to "<model>.log".
A request for logprobs (a yes/no follow-up) answers "Yes" with probability
0.8 against "No"; its body is saved to "<model>.followup.json".
"""
import math
import argparse
import json
import signal
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

parser = argparse.ArgumentParser()
parser.add_argument("--model", required=True)
parser.add_argument("--host", default="127.0.0.1")
parser.add_argument("--port", type=int, required=True)
args, _ = parser.parse_known_args()

with open(args.model) as handle:
    mode = handle.readline().strip()
log_path = args.model + ".log"

if mode == "exit":
    sys.exit(3)
if mode == "stubborn":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/health" and mode != "unhealthy":
            self.reply(200, '{"status":"ok"}')
        else:
            self.reply(503, '{"status":"loading"}')

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        request = json.loads(body)
        with open(log_path, "a") as handle:
            handle.write(request["messages"][1]["content"].replace("\n", "\\n") + "\n")
        if mode == "error":
            self.reply(500, '{"error":"boom"}')
            return
        if request.get("logprobs"):
            with open(args.model + ".followup.json", "w") as handle:
                handle.write(body)
            top = [
                {"token": "Yes", "logprob": math.log(0.6)},
                {"token": " no", "logprob": math.log(0.15)},
                {"token": "{", "logprob": math.log(0.2)},
            ]
            choice = {"message": {"content": "Yes"}, "logprobs": {"content": [{"token": "Yes", "top_logprobs": top}]}}
        else:
            choice = {"message": {"content": "" if mode == "empty" else body}}
        self.reply(200, json.dumps({"choices": [choice]}))


ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()
