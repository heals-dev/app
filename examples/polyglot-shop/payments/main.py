"""payments: the polyglot shop's Python service, on the heals Python SDK.

A consumer settles payments from a queue, in order. POST /charge
{"id": "...", "amount": 12} queues a payment and waits up to 450 ms for it to
settle: 200 when it has, 504 when it hasn't (the queue is stuck). Charges are
idempotent by id: a retry of a settled charge is answered 200 at once.

Like a real broker consumer, it redelivers a message that fails, once a
second. A message that has failed three deliveries is a poison message: from
then on every failed delivery is reported to the healer as a crash signal
(source "payments-consumer"). Until then nothing is reported, so a poison
message stalls charges for about three seconds before heals hears of it.

Remedy: quarantine_message (level 2, reversible) moves the message at the
head of the queue to the dead-letter list; its undo puts it back.

Modes: payments has no downstream. In the shop flow checkout sends it
charges (TRAFFIC=off); standalone (TRAFFIC unset) it adds one payment of its
own every 500 ms.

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

CHARGE_WAIT = 0.45  # seconds a charge waits to settle
REDELIVER_EVERY = 1.0  # seconds between deliveries of a failing message
POISON_AFTER = 3  # failed deliveries before a message counts as poison


class PoisonMessageError(Exception):
    pass


class Queue:
    """The payment queue, its dead-letter list, and the settled ids."""

    def __init__(self) -> None:
        self.cond = threading.Condition()
        self.items: deque[dict[str, Any]] = deque()
        self.dead: list[dict[str, Any]] = []
        self.settled_ids: set[str] = set()
        self.settled_order: deque[str] = deque()
        self.settled = 0
        self.timeouts = 0
        self.poisons = 0
        self.attempts = 0  # failed deliveries of the current head

    def push(self, item: dict[str, Any], *, head: bool = False) -> None:
        with self.cond:
            if head:
                self.items.appendleft(item)
            else:
                self.items.append(item)

    def charge(self, pid: str, amount: Any) -> bool:
        """Queues the payment (unless it is queued or settled) and waits for it."""
        deadline = time.monotonic() + CHARGE_WAIT
        with self.cond:
            if pid not in self.settled_ids and all(m["id"] != pid for m in self.items):
                self.items.append({"id": pid, "amount": amount})
            while pid not in self.settled_ids:
                left = deadline - time.monotonic()
                if left <= 0:
                    self.timeouts += 1
                    return False
                self.cond.wait(left)
            return True

    def consume_one(self) -> bool:
        """Settles the head. False when the queue is empty."""
        with self.cond:
            if not self.items:
                return False
            head = self.items[0]
            if head.get("poison"):
                self.attempts += 1
                msg = (
                    f"cannot decode payment {head['id']}: invalid currency field "
                    f"(delivery {self.attempts})"
                )
                raise PoisonMessageError(msg)
            self.items.popleft()
            self.attempts = 0
            self.settled += 1
            self.settled_ids.add(head["id"])
            self.settled_order.append(head["id"])
            if len(self.settled_order) > 10_000:
                self.settled_ids.discard(self.settled_order.popleft())
            self.cond.notify_all()
            return True

    def poison(self) -> None:
        self.poisons += 1
        self.push({"id": f"poison_{self.poisons}", "amount": None, "poison": True}, head=True)

    def clear(self) -> None:
        with self.cond:
            self.items = deque(m for m in self.items if not m.get("poison"))
            self.dead.clear()
            self.attempts = 0

    def quarantine_head(self, _params: heals.Params) -> dict[str, Any] | None:
        with self.cond:
            if not self.items:
                return None
            head = self.items.popleft()
            self.dead.append(head)
            self.attempts = 0
        log.info("heals: quarantined %s", head["id"])
        return head

    def restore(self, item: dict[str, Any] | None) -> None:
        if item is None:
            return
        with self.cond:
            if item in self.dead:
                self.dead.remove(item)
            self.items.appendleft(item)
        log.info("heals: restored %s", item["id"])

    def status(self) -> dict[str, Any]:
        with self.cond:
            return {
                "depth": len(self.items),
                "dead_letters": [m["id"] for m in self.dead],
                "settled": self.settled,
                "charge_timeouts": self.timeouts,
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
            if q.consume_one():
                continue
        except PoisonMessageError as err:
            log.warning("consumer: %s", err)
            if probe is not None and q.attempts >= POISON_AFTER:
                probe.crash("payments-consumer", "payments", err)
            time.sleep(REDELIVER_EVERY)
        time.sleep(0.02)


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
    standalone = os.environ.get("TRAFFIC") != "off"
    if standalone:
        threading.Thread(target=traffic, args=(q,), daemon=True).start()
    threading.Thread(target=consumer, args=(q, probe), daemon=True).start()

    def status() -> dict[str, Any]:
        link = probe.status().state if probe is not None else "off"
        tls = probe is not None and bool(os.environ.get("HEALS_TLS_CERT"))
        mode = "standalone" if standalone else "flow"
        return {"service": "payments", "mode": mode, **q.status(), "heals_link": link, "tls": tls}

    class Handler(BaseHTTPRequestHandler):
        def reply(self, body: Any, code: int = 200) -> None:
            data = (json.dumps(body) + "\n").encode()
            self.send_response(code)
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
            if self.path == "/charge":
                length = min(int(self.headers.get("Content-Length") or 0), 4096)
                try:
                    body = json.loads(self.rfile.read(length) or b"{}")
                    pid = str(body["id"])
                except ValueError, KeyError, TypeError:
                    self.reply({"error": "need id"}, 400)
                    return
                if q.charge(pid, body.get("amount")):
                    self.reply({"status": "settled", "id": pid})
                else:
                    self.reply({"error": "not settled in time: the payment queue is stuck"}, 504)
                return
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
