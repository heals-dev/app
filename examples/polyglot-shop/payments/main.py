"""payments: the polyglot shop's Python service, on the heals Python SDK.

A consumer settles payments from a queue; background traffic adds one every
500 ms. A message it can't decode stops the queue: the consumer fails on it
every time and reports each failure as a crash signal (source
"payments-consumer").

Remedy: quarantine_message (level 2, reversible) moves the message at the
head of the queue to the dead-letter list; its undo puts it back.

Fault switches:

    POST /fault/poison   a poison message lands at the head of the queue
    POST /fault/clear    poison and dead letters removed

Also GET /healthz and GET /status. The probe needs HEALS_HEALER; with
HEALS_TLS_CERT, HEALS_TLS_KEY and HEALS_TLS_CA it uses mutual TLS, and
HEALS_HEALER_KEY pins the healer's signing key (without it nothing runs).
"""

from __future__ import annotations

import json
import logging
import os
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

import heals

log = logging.getLogger("payments")


class PoisonMessageError(Exception):
    pass


class Queue:
    """The payment queue and its dead-letter list."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.items: deque[dict[str, Any]] = deque()
        self.dead: list[dict[str, Any]] = []
        self.settled = 0
        self.poisons = 0

    def push(self, item: dict[str, Any], *, head: bool = False) -> None:
        with self.lock:
            if head:
                self.items.appendleft(item)
            else:
                self.items.append(item)

    def consume_one(self) -> None:
        with self.lock:
            if not self.items:
                return
            head = self.items[0]
            if head.get("poison"):
                msg = f"cannot decode payment {head['id']}: invalid currency field"
                raise PoisonMessageError(msg)
            self.items.popleft()
            self.settled += 1

    def poison(self) -> None:
        self.poisons += 1
        self.push({"id": f"poison_{self.poisons}", "amount": None, "poison": True}, head=True)

    def clear(self) -> None:
        with self.lock:
            self.items = deque(m for m in self.items if not m.get("poison"))
            self.dead.clear()

    def quarantine_head(self, _params: heals.Params) -> dict[str, Any] | None:
        with self.lock:
            if not self.items:
                return None
            head = self.items.popleft()
            self.dead.append(head)
        log.info("heals: quarantined %s", head["id"])
        return head

    def restore(self, item: dict[str, Any] | None) -> None:
        if item is None:
            return
        with self.lock:
            if item in self.dead:
                self.dead.remove(item)
            self.items.appendleft(item)
        log.info("heals: restored %s", item["id"])

    def status(self) -> dict[str, Any]:
        with self.lock:
            return {
                "depth": len(self.items),
                "dead_letters": [m["id"] for m in self.dead],
                "settled": self.settled,
                "blocked": bool(self.items) and bool(self.items[0].get("poison")),
            }


def traffic(q: Queue) -> None:
    n = 0
    while True:
        n += 1
        q.push({"id": f"pay_{n}", "amount": 10})
        time.sleep(0.5)


def consumer(q: Queue, probe: heals.Probe | None) -> None:
    while True:
        try:
            q.consume_one()
        except PoisonMessageError as err:
            log.warning("consumer: %s", err)
            if probe is not None:
                probe.crash("payments-consumer", "payments", err)
            time.sleep(0.5)
        time.sleep(0.05)


def start_probe(q: Queue) -> heals.Probe | None:
    addr = os.environ.get("HEALS_HEALER")
    if not addr:
        return None
    cert = os.environ.get("HEALS_TLS_CERT")
    credentials = (
        heals.client_tls(cert, os.environ["HEALS_TLS_KEY"], os.environ["HEALS_TLS_CA"])
        if cert
        else None
    )
    key = os.environ.get("HEALS_HEALER_KEY")
    probe = heals.Probe(
        heals.Config(
            patient="payments",
            healer=addr,
            credentials=credentials,
            healer_keys=[key] if key else [],
        )
    )
    probe.remedy(
        heals.Remedy(
            name="quarantine_message",
            level=2,
            reversibility=heals.Reversibility.REVERSIBLE,
            description="Move the payment at the head of the queue to the dead-letter list.",
            apply=q.quarantine_head,
            rollback=q.restore,
        )
    )
    probe.start()
    return probe


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(message)s")
    q = Queue()
    probe = start_probe(q)
    threading.Thread(target=traffic, args=(q,), daemon=True).start()
    threading.Thread(target=consumer, args=(q, probe), daemon=True).start()

    def status() -> dict[str, Any]:
        link = probe.status().state if probe is not None else "off"
        tls = probe is not None and bool(os.environ.get("HEALS_TLS_CERT"))
        return {"service": "payments", **q.status(), "heals_link": link, "tls": tls}

    class Handler(BaseHTTPRequestHandler):
        def reply(self, body: Any) -> None:
            data = (json.dumps(body) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:
            if self.path == "/healthz":
                self.reply("ok")
            elif self.path == "/status":
                self.reply(status())
            else:
                self.send_error(404)

        def do_POST(self) -> None:
            if self.path == "/fault/poison":
                q.poison()
                log.info("fault: poison message at the head of the queue")
            elif self.path == "/fault/clear":
                q.clear()
                log.info("fault: cleared")
            else:
                self.send_error(404)
                return
            self.reply(status())

        def log_message(self, *_args: object) -> None:
            return

    port = int(os.environ.get("PORT", "8080"))
    log.info("payments on :%d", port)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()  # noqa: S104


if __name__ == "__main__":
    main()
