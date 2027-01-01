"""Small loopback-only OpenAI-compatible fixture for Recap's personal-model tests.

The LM Studio and Ollama native metadata shapes are based on the public
GET /api/v1/models and GET /api/ps examples. No real data or API keys are used.
"""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def respond(self, status, value):
        payload = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if self.path == "/redirect/v1/models":
            self.send_response(307)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/must-not-follow")
            self.end_headers()
            return
        if self.path == "/must-not-follow":
            self.respond(418, {})
            return
        if self.path == "/empty/v1/models":
            self.respond(200, {"object": "list", "data": []})
            return
        if self.path == "/v1/models":
            if self.server.flavor == "lm" and self.headers.get("Authorization") != "Bearer fixture-token":
                self.respond(401, {"error": {"message": "key refused"}})
                return
            self.respond(200, {"object": "list", "data": [{"id": f"{self.server.flavor}-fixture", "object": "model"}]})
            return
        if self.path == "/api/v1/models" and self.server.flavor == "lm":
            self.respond(200, {"models": [{
                "key": "lm-fixture",
                "type": "llm",
                "max_context_length": 131072,
                "loaded_instances": [{"id": "lm-fixture", "config": {"context_length": 8192}}],
                "capabilities": {"trained_for_tool_use": True},
            }]})
            return
        if self.path == "/api/ps" and self.server.flavor == "ollama":
            self.respond(200, {"models": [{"name": "ollama-fixture", "model": "ollama-fixture", "context_length": 4096}]})
            return
        self.respond(404, {})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        if self.path != "/v1/chat/completions" or not 0 < length <= 32768:
            self.respond(404, {})
            return
        request = json.loads(self.rfile.read(length))
        if "tools" in request and self.server.flavor == "ollama":
            self.respond(400, {"error": {"message": "model does not support tools"}})
            return
        message = {"role": "assistant", "content": '{"title":"A public fixture"}'}
        self.respond(200, {"choices": [{"message": message, "finish_reason": "stop", "index": 0}]})


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("flavor", choices=["lm", "ollama"])
    parser.add_argument("port_file", type=Path)
    args = parser.parse_args()
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.flavor = args.flavor
        args.port_file.write_text(f"{server.server_port}\n")
        server.serve_forever()