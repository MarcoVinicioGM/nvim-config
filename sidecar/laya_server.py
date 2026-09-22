#!/usr/bin/env python3
"""Laya sidecar: local typed-decision HTTP server for Neovim.

Wraps the `laya-mlx` runtime (Apache-2.0, runs on Apple Silicon) behind a
tiny localhost HTTP API so Neovim can make ~8ms System 1 decisions.

Endpoints:
  GET  /health   -> {"ok": true, "model": "..."}
  POST /predict  -> {"state": str|dict, "questions": {...}} -> laya result

Run:  .venv/bin/python laya_server.py   (port 8787)
Setup is handled by :AILayaSetup in Neovim (uv venv + pip install laya-mlx).
"""

import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("LAYA_PORT", "8787"))
MODEL = os.environ.get("LAYA_MODEL", "aac6fef/laya-multilingual-mlx")

agent = None


def get_agent():
    global agent
    if agent is None:
        import laya_mlx as laya

        print(f"[laya] loading {MODEL} ...", flush=True)
        agent = laya.load(MODEL, dtype="float16")
        print("[laya] ready", flush=True)
    return agent


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            if agent is not None:
                self._send(200, {"ok": True, "model": MODEL})
            else:
                self._send(503, {"ok": False, "loading": True})
        else:
            self._send(404, {"ok": False})

    def do_POST(self):
        if self.path != "/predict":
            self._send(404, {"ok": False})
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            req = json.loads(self.rfile.read(length) or b"{}")
            result = get_agent().predict(req.get("state", ""), req.get("questions", {}))
            self._send(200, {"ok": True, "result": result})
        except Exception as exc:  # noqa: BLE001
            self._send(500, {"ok": False, "error": str(exc)})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    try:
        get_agent()
    except Exception as exc:  # noqa: BLE001
        print(f"[laya] failed to load model: {exc}", file=sys.stderr, flush=True)
        sys.exit(1)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
