"""Loopback-only retry and duplicate-delivery proof. No external connections."""
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import secrets
import threading
import time

def check(ok, message):
    if not ok:
        raise RuntimeError(message)

def run():
    key = secrets.token_bytes(32)
    payload = (Path(__file__).with_name("event.json")).read_bytes()
    applied = {}
    # Receiver-only fixture. A single HTTP worker owns all writes.
    def signature(body):
        return "sha256=" + hmac.new(key, body, hashlib.sha256).hexdigest()

    class Sink(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            if self.path != "/callback":
                self.send_error(404)
                return
            n = int(self.headers.get("Content-Length", "0"))
            if not 0 < n <= 2048:
                self.send_error(413)
                return
            raw = self.rfile.read(n)
            if not hmac.compare_digest(signature(raw), self.headers.get("X-Signature", "")):
                self.send_error(401)
                return
            event = json.loads(raw)
            first = event["id"] not in applied
            existing = applied.setdefault(event["id"], raw)
            # The test receiver already applied the event but the acknowledgement failed. Retrying the same ID is safe.
            code = 409 if existing != raw else (503 if first else 200)
            self.send_response(code)
            self.send_header("Content-Length", "0")
            self.end_headers()

    with HTTPServer(("127.0.0.1", 0), Sink) as server:
        def send(raw, mac):
            client = http.client.HTTPConnection(*server.server_address, timeout=4)
            try:
                client.request("POST", "/callback", body=raw,
                               headers={"X-Signature": mac, "Content-Type": "application/json"})
                response = client.getresponse()
                response.read()
                return response.status
            finally:
                client.close()

        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            mac = signature(payload)
            check(send(payload, "invalid") == 401, "signature validation")
            statuses = []
            for attempt in range(3):
                status = send(payload, mac)
                statuses.append(status)
                if status < 500:
                    break
                time.sleep(0.04 * 2**attempt)
            check(statuses == [503, 200], "retry result")
            check(send(payload, mac) == 200, "duplicate response")
            conflict = payload.replace(b"candidate.created", b"candidate.updated")
            check(send(conflict, signature(conflict)) == 409, "conflicting ID")
        finally:
            server.shutdown()
            thread.join()
    check(applied == {"event-1": payload}, "side effect count")
    print("PASS loopback invalid=401 retry=503,200 duplicate=200 conflict=409 applied=1")

if __name__ == "__main__":
    run()
