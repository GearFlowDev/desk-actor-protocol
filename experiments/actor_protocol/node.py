"""Loopback reference actor. Only POST /inbox is exposed to peers."""
import argparse
import hashlib
import hmac
import json
import random
import sqlite3
import threading
import time
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_MESSAGE_BYTES = 65536
MAX_ATTEMPTS = 3  # Failed processing attempts before an inbox entry is quarantined.


class TooLarge(Exception):
    pass


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def envelope(sender, target, kind, body, key, message_id=None):
    value = dict(protocol="desk.actor/0", id=message_id or str(uuid.uuid4()),
                 sender=sender, to=target, type=kind, body=body)
    value["signature"] = hmac.new(key.encode(), canonical(value), hashlib.sha256).hexdigest()
    return value


def post(url, message):
    request = urllib.request.Request(url + "/inbox", canonical(message),
                                     {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=1) as response:
        return json.load(response)


def exchange(url, message):
    """Deliver once. Return the HTTP status and the parsed body, or None if it does not parse."""
    try:
        request = urllib.request.Request(url + "/inbox", canonical(message),
                                         {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=1) as response:
            status, data = response.status, response.read(MAX_MESSAGE_BYTES)
    except urllib.error.HTTPError as error:
        with error:
            status, data = error.code, error.read(MAX_MESSAGE_BYTES)
    try:
        return status, json.loads(data)
    except ValueError:
        return status, None


def is_receipt(result, ident):
    return (isinstance(result, dict) and result.get("receipt") == ident
            and isinstance(result.get("duplicate", False), bool))


class Node:
    def __init__(self, config):
        self.config = config
        self.wake = threading.Event()
        self.outgoing = threading.Event()
        self.wake.set()
        self.outgoing.set()
        self.db = sqlite3.connect(config["db"], check_same_thread=False)
        self.db.execute("PRAGMA journal_mode=WAL")
        # An inbox row is keyed by (sender, id). Processing drops its content but keeps
        # the digest, so a later retry still gets its receipt or an id_conflict.
        self.db.executescript("""
          CREATE TABLE IF NOT EXISTS inbox(sender TEXT, id TEXT, digest TEXT, message TEXT,
            state TEXT DEFAULT 'queued', attempts INTEGER DEFAULT 0, PRIMARY KEY(sender, id));
          CREATE INDEX IF NOT EXISTS inbox_state ON inbox(state, sender);
          CREATE TABLE IF NOT EXISTS outbox(id TEXT PRIMARY KEY, target TEXT, message TEXT,
            state TEXT DEFAULT 'queued', error TEXT);
          CREATE TABLE IF NOT EXISTS state(key TEXT PRIMARY KEY, value TEXT);
        """)
        self.lock = threading.RLock()
        self.max_bytes = config.get("max_message_bytes", MAX_MESSAGE_BYTES)
        self.retry = {}  # outbox id -> (failed attempts, next monotonic time); kept in memory.
        self.flights = set()  # targets with a delivery thread running
        self.flight_lock = threading.Lock()

    def receive(self, message):
        if not isinstance(message, dict):
            return 400, {"error": "invalid_envelope"}
        signed = dict(message)
        signature = signed.pop("signature", "")
        sender = message.get("sender")
        peer = self.config["peers"].get(sender) if isinstance(sender, str) else None
        if not peer or not isinstance(signature, str) or not hmac.compare_digest(
            signature, hmac.new(peer["key"].encode(), canonical(signed), hashlib.sha256).hexdigest()
        ):
            return 403, {"error": "unauthorized"}
        if message.get("protocol") != "desk.actor/0":
            return 422, {"error": "unsupported_protocol"}
        if message.get("to") != self.config["id"]:
            return 422, {"error": "wrong_recipient"}
        if not all(isinstance(message.get(k), str) and message[k] for k in ("id", "type")) or not isinstance(message.get("body"), dict):
            return 400, {"error": "invalid_envelope"}
        digest = hashlib.sha256(canonical(signed)).hexdigest()
        with self.lock, self.db:
            old = self.db.execute("SELECT digest FROM inbox WHERE sender=? AND id=?",
                                  (sender, message["id"])).fetchone()
            if old:
                return (200, {"receipt": message["id"], "duplicate": True}) if old[0] == digest else (409, {"error": "id_conflict"})
            total, mine = self.db.execute(
                "SELECT count(*), coalesce(sum(sender=?), 0) FROM inbox WHERE state='queued'", (sender,)).fetchone()
            if total >= self.config.get("capacity", 1000) or mine >= self.config.get("sender_capacity", 250):
                return 429, {"error": "inbox_full", "retry_after_ms": 250}
            self.db.execute("INSERT INTO inbox(sender,id,digest,message) VALUES(?,?,?,?)",
                            (sender, message["id"], digest, canonical(message).decode()))
        self.wake.set()
        return 200, {"receipt": message["id"], "duplicate": False}

    def state(self, key, default):
        row = self.db.execute("SELECT value FROM state WHERE key=?", (key,)).fetchone()
        return json.loads(row[0]) if row else default

    def save(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO state VALUES(?,?)", (key, json.dumps(value)))

    def reply(self, message, kind, body):
        try:
            return self.emit(message["sender"], kind, dict(body, correlation_id=message["id"]))
        except TooLarge:
            # The reply cannot cross the wire. Send a small refusal instead of queuing it.
            return self.emit(message["sender"], "request.refused.v1",
                             {"reason": "message_too_large", "correlation_id": message["id"]})

    def emit(self, target, kind, body):
        outgoing = envelope(self.config["id"], target, kind, body, self.config["key"])
        data = canonical(outgoing)
        if len(data) > self.max_bytes:
            raise TooLarge(kind)
        self.db.execute("INSERT INTO outbox(id,target,message) VALUES(?,?,?)", (outgoing["id"], outgoing["to"], data.decode()))
        return outgoing["id"]

    def handle(self, message):
        kind, body = message["type"], message["body"]
        if kind == "directory.lookup.requested.v1":
            self.reply(message, "directory.lookup.completed.v1", {"nodes": self.config.get("directory", [])})
        elif kind == "conversation.requested.v1":
            self.reply(message, "conversation.completed.v1", {"text": body.get("text"), "node": self.config["id"]})
        elif kind == "task.submit.requested.v1":
            # Local behavior decides whether to forward the request. No peer methods are called.
            target = body.get("target")
            if target not in self.config["peers"] or target == self.config["id"]:
                self.reply(message, "task.refused.v1", {"reason": "unknown_target"})
                return
            operation = body.get("operation", "work.requested.v1")
            if operation not in ("work.requested.v1", "conversation.requested.v1"):
                self.reply(message, "task.refused.v1", {"reason": "unsupported_operation"})
                return
            if not isinstance(body.get("payload", {}), dict):
                self.reply(message, "task.refused.v1", {"reason": "invalid_payload"})
                return
            try:
                child = self.emit(target, operation, body.get("payload", {}))
            except TooLarge:
                self.reply(message, "task.refused.v1", {"reason": "message_too_large"})
                return
            pending = self.state("pending", {})
            pending[child] = {"message": message, "target": target}
            self.save("pending", pending)
            self.reply(message, "task.submitted.v1", {"child": child, "target": target})
        elif kind == "task.cancel.requested.v1":
            pending = self.state("pending", {})
            original = next(((child, value) for child, value in pending.items()
                             if value["message"]["id"] == body.get("request")
                             and value["message"]["sender"] == message["sender"]), None)
            if not original:
                self.reply(message, "task.refused.v1", {"reason": "not_owner_or_not_pending"})
                return
            child, value = original
            cancel = self.emit(value["target"], "work.cancel.requested.v1", {"request": child})
            pending[cancel] = {"message": message, "target": value["target"], "cancels": child}
            self.save("pending", pending)
        elif kind == "work.requested.v1" and self.config.get("executor", self.config.get("worker")):
            if type(body.get("delay_ms", 0)) not in (int, float):
                self.reply(message, "work.refused.v1", {"reason": "invalid_delay"})
                return
            active = self.state("active", None)
            if active:
                self.reply(message, "work.refused.v1", {"reason": "busy"})
            else:
                self.save("active", {"request": message["id"], "owner": message["sender"],
                                     "message": message, "task": body.get("task", {"op": "hold"}),
                                     "ready_at": time.time() + min(max(body.get("delay_ms", 0), 0), 10000) / 1000})
                self.reply(message, "work.accepted.v1", {"request": message["id"]})
        elif kind == "work.cancel.requested.v1":
            active = self.state("active", None)
            if active and active["request"] == body.get("request") and active["owner"] == message["sender"]:
                self.save("active", None)
                self.reply(message, "work.cancelled.v1", {"request": body["request"]})
            else:
                self.reply(message, "work.refused.v1", {"reason": "not_owner_or_not_active"})
        elif kind == "projection.requested.v1":
            # This published projection is a protocol behavior, not a state inspection API.
            rejected = [{"id": i, "to": t, "error": e} for i, t, e in self.db.execute(
                "SELECT id,target,error FROM outbox WHERE state='rejected' ORDER BY rowid DESC LIMIT 50")]
            self.reply(message, "projection.published.v1", {"events": self.state("events", []),
                                                            "tasks": self.state("tasks", {}),
                                                            "rejected": rejected})
        elif kind.endswith((".completed.v1", ".accepted.v1", ".refused.v1", ".cancelled.v1", ".published.v1", ".failed.v1", ".submitted.v1")):
            events = self.state("events", [])
            events.append(message)
            self.save("events", events[-200:])
            pending = self.state("pending", {})
            child = body.get("correlation_id")
            if child in pending and message["sender"] == pending[child]["target"]:
                terminal = kind.endswith((".completed.v1", ".failed.v1", ".refused.v1", ".cancelled.v1"))
                tasks = self.state("tasks", {})
                parent = pending[child]["message"]
                tasks[parent["id"]] = {"child": child, "node": message["sender"], "status": kind, "result": body}
                self.save("tasks", tasks)
                if terminal:
                    outcome = "task.completed.v1" if kind.endswith(".completed.v1") else (
                        "task.cancelled.v1" if kind == "work.cancelled.v1" else "task.failed.v1")
                    self.reply(parent, outcome, tasks[parent["id"]])
                    cancelled_child = pending[child].get("cancels")
                    if cancelled_child and kind == "work.cancelled.v1":
                        original = pending.pop(cancelled_child, None)
                        if original:
                            tasks[original["message"]["id"]] = {"child": cancelled_child, "node": message["sender"], "status": kind}
                            self.save("tasks", tasks)
                            self.reply(original["message"], "task.cancelled.v1", {"request": cancelled_child})
                    del pending[child]
                    self.save("pending", pending)
        else:
            self.reply(message, "request.refused.v1", {"reason": "unsupported_type"})

    def consume(self):
        while True:
            try:
                with self.lock:
                    active = self.state("active", None)
                    hold = active and isinstance(active["task"], dict) and active["task"].get("op") == "hold"
                    timeout = max(0, active["ready_at"] - time.time()) if active and not hold else None
                self.wake.wait(timeout)
                self.wake.clear()
                with self.lock:
                    if self.consume_one():
                        self.wake.set()
                    self.execute_ready()
            except Exception:  # The consumer must outlive any single failure.
                time.sleep(0.05)
                self.wake.set()
            self.outgoing.set()

    def consume_one(self):
        """Process the first queued inbox entry. Return False when the inbox is empty."""
        row = self.db.execute("SELECT rowid,message,attempts FROM inbox WHERE state='queued' ORDER BY rowid LIMIT 1").fetchone()
        if not row:
            return False
        rowid, text, attempts = row
        attempts += 1
        # Count the attempt durably first, so a crash during processing also counts.
        with self.db:
            self.db.execute("UPDATE inbox SET attempts=? WHERE rowid=?", (attempts, rowid))
        message = json.loads(text)
        if attempts <= MAX_ATTEMPTS:
            try:
                with self.db:
                    self.handle(message)
                    self.db.execute("UPDATE inbox SET state='done', message=NULL WHERE rowid=?", (rowid,))
                return True
            except Exception:
                if attempts < MAX_ATTEMPTS:
                    return True
        with self.db:
            self.db.execute("UPDATE inbox SET state='quarantined' WHERE rowid=?", (rowid,))
            # Refuse a request once. Never answer a reply, event, refusal or receipt.
            if message["type"].endswith(".requested.v1"):
                try:
                    self.reply(message, "request.refused.v1", {"reason": "processing_failed"})
                except Exception:
                    pass  # The entry stays quarantined even if the refusal cannot be queued.
        return True

    def execute_ready(self):
        active = self.state("active", None)
        if not active or active["ready_at"] > time.time():
            return
        task = active["task"]
        if isinstance(task, dict) and task.get("op") == "hold":
            return
        attempts = active.get("attempts", 0) + 1
        with self.db:
            self.save("active", dict(active, attempts=attempts))
        with self.db:
            try:
                if attempts > MAX_ATTEMPTS:
                    raise RuntimeError("processing_failed")
                if task["op"] == "sum" and isinstance(task.get("values"), list):
                    if not all(type(value) in (int, float) for value in task["values"]):
                        raise ValueError("sum requires numbers")
                    result = sum(task["values"])
                elif task["op"] == "sha256" and isinstance(task.get("text"), str):
                    result = hashlib.sha256(task["text"].encode()).hexdigest()
                else:
                    raise ValueError("unsupported task")
                self.reply(active["message"], "work.completed.v1", {"result": result, "executed_by": self.config["id"]})
            except (ValueError, TypeError, KeyError) as error:
                self.reply(active["message"], "work.failed.v1", {"reason": str(error)})
            except Exception:
                self.reply(active["message"], "work.failed.v1", {"reason": "processing_failed"})
            self.save("active", None)

    def backoff(self, attempts):
        base = self.config.get("retry_base_ms", 250)
        delay = min(self.config.get("retry_cap_ms", 30000), base * 2 ** (attempts - 1))
        return delay * (0.5 + random.random() / 2) / 1000

    def deliver(self):
        """Start one delivery thread per target, so a slow or dead peer delays only itself."""
        while True:
            self.outgoing.clear()
            with self.lock:
                rows = self.db.execute("SELECT id,target,message FROM outbox WHERE state='queued' ORDER BY rowid").fetchall()
            now, wake, due = time.monotonic(), None, {}
            for ident, target, message in rows:
                next_at = self.retry.get(ident, (0, 0))[1]
                if next_at > now:
                    wake = next_at if wake is None else min(wake, next_at)
                else:
                    due.setdefault(target, []).append((ident, message))
            for target, batch in due.items():
                with self.flight_lock:
                    if target in self.flights:
                        continue
                    self.flights.add(target)
                threading.Thread(target=self.deliver_to, args=(target, batch), daemon=True).start()
            self.outgoing.wait(None if wake is None else max(0, wake - time.monotonic()))

    def deliver_to(self, target, batch):
        try:
            for ident, message in batch:
                outcome, error = self.attempt(target, ident, message)
                with self.lock, self.db:
                    if outcome == "delivered":
                        self.db.execute("DELETE FROM outbox WHERE id=?", (ident,))
                    elif outcome == "rejected":
                        # A permanent error: stop retrying and keep the row as a record.
                        self.db.execute("UPDATE outbox SET state='rejected', error=? WHERE id=?", (error, ident))
                if outcome != "retry":
                    self.retry.pop(ident, None)
                    continue
                attempts = self.retry.get(ident, (0, 0))[0] + 1
                self.retry[ident] = (attempts, time.monotonic() + self.backoff(attempts))
                break
        finally:
            with self.flight_lock:
                self.flights.discard(target)
            self.outgoing.set()

    def attempt(self, target, ident, message):
        peer = self.config["peers"].get(target)
        if not peer:
            return "rejected", "unknown_peer"
        try:
            status, result = exchange(peer["url"], json.loads(message))
        except Exception as error:  # Connection failures and hostile or broken responses.
            return "retry", type(error).__name__
        if status == 200 and is_receipt(result, ident):
            return "delivered", None
        if 400 <= status < 500 and status != 429:
            error = result.get("error") if isinstance(result, dict) else None
            return "rejected", error if isinstance(error, str) else "http_%d" % status
        return "retry", "status_%d" % status

    def run(self):
        node = self

        class Handler(BaseHTTPRequestHandler):
            timeout = node.config.get("read_timeout_s", 2)  # A stalled sender cannot hold a thread.

            def log_message(self, *_args):
                pass

            def do_POST(self):
                if self.path != "/inbox":
                    self.send_error(404)
                    return
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    if not 0 < length <= node.max_bytes:
                        # Refuse on the declared length, before reading the body.
                        self.close_connection = True
                        status, result = 413, {"error": "message_too_large"}
                    else:
                        status, result = node.receive(json.loads(self.rfile.read(length)))
                except OSError:  # Read timeout or reset: drop the connection, change nothing.
                    self.close_connection = True
                    return
                except (ValueError, TypeError):
                    status, result = 400, {"error": "invalid_json"}
                data = canonical(result)
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        operations = [self.deliver] if self.config.get("paused") else [self.consume, self.deliver]
        for operation in operations:
            threading.Thread(target=operation, daemon=True).start()
        ThreadingHTTPServer(("127.0.0.1", self.config["port"]), Handler).serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("config")
    args = parser.parse_args()
    with open(args.config) as source:
        Node(json.load(source)).run()
