#!/usr/bin/env python3
"""A tiny webhook receiver for tools/dev/approvals-demo.sh. DEV ONLY.

It shows what an integration (an on-call tool, a ticket system) does with
heals approval webhooks:

  1. verifies each delivery: HMAC-SHA-384 over "<timestamp>.<delivery>.<body>"
     with the webhook secret, compared in constant time; the timestamp within
     5 minutes; each delivery id once;
  2. for a new request that can't be undone (forward-only), relays the
     decision of a named person (--relay-as) through the signed callback:
     HMAC-SHA-384 with the callback secret over
     "heals-callback-v1\\n<webhook>\\n<request>\\n<steps hash>\\n<decision>\\n
      <approver>\\n<timestamp>\\n<nonce>\\n<reason>".

In real use the person would press a button in that tool; here the decision
is scripted. Standard library only.
"""
import argparse
import hashlib
import hmac
import json
import secrets
import ssl
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SKEW = 300


def say(text):
    print(f"{time.strftime('%H:%M:%S', time.gmtime())}  receiver: {text}", flush=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=7491)
    p.add_argument("--webhook", default="oncall")
    p.add_argument("--secret-file", required=True)
    p.add_argument("--callback-secret-file", required=True)
    p.add_argument("--healer", required=True, help="approvals API, e.g. https://localhost:7490")
    p.add_argument("--ca", required=True)
    p.add_argument("--relay-as", required=True)
    a = p.parse_args()

    secret = open(a.secret_file, "rb").read().strip()
    callback_secret = open(a.callback_secret_file, "rb").read().strip()
    seen = set()
    tls = ssl.create_default_context(cafile=a.ca)
    tls.minimum_version = ssl.TLSVersion.TLSv1_3

    def relay(request):
        params = {
            "request_id": request["id"],
            "steps_hash": request["steps_hash"],
            "decision": "approve",
            "approver": a.relay_as,
            "timestamp": int(time.time()),
            "nonce": secrets.token_urlsafe(24),
            "reason": f"approved by {a.relay_as} in the on-call tool",
        }
        signed = "\n".join(
            [
                "heals-callback-v1",
                a.webhook,
                params["request_id"],
                params["steps_hash"],
                params["decision"],
                params["approver"],
                str(params["timestamp"]),
                params["nonce"],
                params["reason"],
            ]
        )
        sig = hmac.new(callback_secret, signed.encode(), hashlib.sha384).hexdigest()
        req = urllib.request.Request(
            f"{a.healer}/v1/webhooks/{a.webhook}/callback",
            data=json.dumps(params).encode(),
            headers={"content-type": "application/json", "heals-signature": "v1=" + sig},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, context=tls, timeout=10) as resp:
                say(f"relayed {a.relay_as}'s approval of {request['id']}: {resp.status} {resp.read().decode()}")
        except urllib.error.HTTPError as e:
            say(f"relay refused: {e.code} {e.read().decode()}")

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = self.rfile.read(min(int(self.headers.get("content-length", "0")), 1_000_000))
            delivery = self.headers.get("heals-delivery", "")
            ts = self.headers.get("heals-timestamp", "")
            sig = self.headers.get("heals-signature", "")
            expected = "v1=" + hmac.new(secret, f"{ts}.{delivery}.".encode() + body, hashlib.sha384).hexdigest()

            if not hmac.compare_digest(sig, expected):
                say(f"REFUSED delivery {delivery}: bad signature")
                return self.answer(401)
            if not ts.isdigit() or abs(time.time() - int(ts)) > SKEW:
                say(f"REFUSED delivery {delivery}: stale timestamp")
                return self.answer(401)
            if delivery in seen:
                return self.answer(200)
            seen.add(delivery)

            event = json.loads(body)
            r = event["request"]
            got = r["required"] - r["remaining"]
            say(
                f"verified {event['type']} (delivery {delivery[:8]}): request {r['id'][:8]} "
                f"{r['patient']} {', '.join(s['remedy'] for s in r['steps'])} "
                f"{'reversible' if r['reversible'] else 'forward-only'}, state {r['state']}, "
                f"approvals {got}/{r['required']}"
            )
            self.answer(200)

            if event["type"].endswith(".requested") and not r["reversible"]:
                threading.Thread(target=relay, args=(r,), daemon=True).start()

        def answer(self, status):
            self.send_response(status)
            self.send_header("content-length", "0")
            self.end_headers()

    server = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    say(f"listening on 127.0.0.1:{a.port}, relaying as {a.relay_as}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    sys.exit(main())
