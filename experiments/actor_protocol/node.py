"""Loopback reference actor. Only POST /inbox is exposed to peers."""
import argparse
import hashlib
import hmac
import json
import sqlite3
import threading
import time
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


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


class Node:
    def __init__(self, config):
        self.config = config
        self.wake = threading.Event()
        self.outgoing = threading.Event()
        self.wake.set()
        self.outgoing.set()
        self.db = sqlite3.connect(config["db"], check_same_thread=False)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.executescript("""
          CREATE TABLE IF NOT EXISTS inbox(id TEXT PRIMARY KEY, digest TEXT, message TEXT, done INTEGER DEFAULT 0);
          CREATE TABLE IF NOT EXISTS outbox(id TEXT PRIMARY KEY, target TEXT, message TEXT);
          CREATE TABLE IF NOT EXISTS state(key TEXT PRIMARY KEY, value TEXT);
        """)
        self.lock = threading.RLock()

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
        digest = hashlib.sha256(canonical(message)).hexdigest()
        with self.lock, self.db:
            old = self.db.execute("SELECT digest FROM inbox WHERE id=?", (message["id"],)).fetchone()
            if old:
                return (200, {"receipt": message["id"], "duplicate": True}) if old[0] == digest else (409, {"error": "id_conflict"})
            count = self.db.execute("SELECT count(*) FROM inbox WHERE done=0").fetchone()[0]
            if count >= self.config.get("capacity", 1000):
                return 429, {"error": "inbox_full", "retry_after_ms": 50}
            self.db.execute("INSERT INTO inbox(id,digest,message) VALUES(?,?,?)",
                            (message["id"], digest, canonical(message).decode()))
        self.wake.set()
        return 200, {"receipt": message["id"], "duplicate": False}

    def state(self, key, default):
        row = self.db.execute("SELECT value FROM state WHERE key=?", (key,)).fetchone()
        return json.loads(row[0]) if row else default

    def save(self, key, value):
        self.db.execute("INSERT OR REPLACE INTO state VALUES(?,?)", (key, json.dumps(value)))

    def reply(self, message, kind, body):
        body = dict(body, correlation_id=message["id"])
        return self.emit(message["sender"], kind, body)

    def emit(self, target, kind, body):
        outgoing = envelope(self.config["id"], target, kind, body, self.config["key"])
        self.db.execute("INSERT INTO outbox VALUES(?,?,?)", (outgoing["id"], outgoing["to"], canonical(outgoing).decode()))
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
            child = self.emit(target, operation, body.get("payload", {}))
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
            self.reply(message, "projection.published.v1", {"events": self.state("events", []), "tasks": self.state("tasks", {})})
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
            with self.lock:
                active = self.state("active", None)
                hold = active and isinstance(active["task"], dict) and active["task"].get("op") == "hold"
                timeout = max(0, active["ready_at"] - time.time()) if active and not hold else None
            self.wake.wait(timeout)
            self.wake.clear()
            with self.lock:
                row = self.db.execute("SELECT id,message FROM inbox WHERE done=0 ORDER BY rowid LIMIT 1").fetchone()
                if row:
                    with self.db:
                        self.handle(json.loads(row[1]))
                        self.db.execute("UPDATE inbox SET done=1 WHERE id=?", (row[0],))
                    self.wake.set()
                with self.db:
                    self.execute_ready()
            self.outgoing.set()

    def execute_ready(self):
        active = self.state("active", None)
        if not active or active["ready_at"] > time.time():
            return
        task = active["task"]
        if isinstance(task, dict) and task.get("op") == "hold":
            return
        try:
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
        self.save("active", None)

    def deliver(self):
        while True:
            self.outgoing.wait()
            self.outgoing.clear()
            with self.lock:
                rows = self.db.execute("SELECT id,target,message FROM outbox ORDER BY rowid").fetchall()
            for ident, target, message in rows:
                try:
                    receipt = post(self.config["peers"][target]["url"], json.loads(message))
                    if receipt.get("receipt") != ident:
                        continue
                except (OSError, ValueError, urllib.error.URLError):
                    continue
                with self.lock, self.db:
                    self.db.execute("DELETE FROM outbox WHERE id=?", (ident,))
            with self.lock:
                retry = self.db.execute("SELECT 1 FROM outbox LIMIT 1").fetchone()
            if retry:
                self.outgoing.wait(0.02)  # Failed delivery retry, not idle dispatch.
                self.outgoing.set()

    def run(self):
        node = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_POST(self):
                if self.path != "/inbox":
                    self.send_error(404)
                    return
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    if not 0 < length <= 65536:
                        self.send_error(413)
                        return
                    status, result = node.receive(json.loads(self.rfile.read(length)))
                except (ValueError, TypeError):
                    status, result = 400, {"error": "invalid_json"}
                data = canonical(result)
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        for operation in (self.consume, self.deliver):
            threading.Thread(target=operation, daemon=True).start()
        ThreadingHTTPServer(("127.0.0.1", self.config["port"]), Handler).serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("config")
    args = parser.parse_args()
    with open(args.config) as source:
        Node(json.load(source)).run()
