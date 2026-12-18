"""Real process cluster; all observations arrive as inbox messages."""
import json
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from node import envelope, post


class ClusterTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.processes = {}
        self.messages = []
        self.condition = threading.Condition()
        # A test may set respond(message, attempt) to answer the probe's deliveries itself.
        self.respond = None
        self.attempts = {}
        ports = []
        for _ in range(5):
            with socket.socket() as sock:
                sock.bind(("127.0.0.1", 0))
                ports.append(sock.getsockname()[1])
        names = ["probe", "directory", "desk-a", "desk-b", "worker"]
        self.peers = {name: {"url": f"http://127.0.0.1:{port}", "key": name + "-test-key"}
                      for name, port in zip(names, ports)}
        cluster = self

        class Probe(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_POST(self):
                message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                with cluster.condition:
                    text = message["body"].get("text")
                    cluster.attempts[text] = cluster.attempts.get(text, 0) + 1
                    answer = cluster.respond(message, cluster.attempts[text]) if cluster.respond else None
                    if answer is None:
                        cluster.messages.append(message)
                        cluster.condition.notify_all()
                if answer is None:
                    answer = 200, json.dumps({"receipt": message["id"]}).encode(), None
                status, data, length = answer
                self.send_response(status)
                self.send_header("Content-Length", str(len(data) if length is None else length))
                self.end_headers()
                self.wfile.write(data)

        self.probe = ThreadingHTTPServer(("127.0.0.1", ports[0]), Probe)
        threading.Thread(target=self.probe.serve_forever, daemon=True).start()
        for name, port in zip(names[1:], ports[1:]):
            config = dict(id=name, port=port, key=self.peers[name]["key"], peers=self.peers,
                          db=str(Path(self.tmp.name) / (name + ".sqlite")),
                          worker=name == "worker", executor=name in ("worker", "desk-b"),
                          retry_base_ms=20, retry_cap_ms=300,
                          directory=[{"id": "worker", "url": self.peers["worker"]["url"]}])
            Path(self.tmp.name, name + ".json").write_text(json.dumps(config))
            self.start(name)

    def tearDown(self):
        for process in self.processes.values():
            process.terminate()
        for process in self.processes.values():
            process.wait(timeout=5)
        self.probe.shutdown()
        self.probe.server_close()
        self.tmp.cleanup()

    def start(self, name):
        self.processes[name] = subprocess.Popen(
            [sys.executable, str(Path(__file__).with_name("node.py")), str(Path(self.tmp.name, name + ".json"))],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                # Socket readiness is a harness lifecycle check, not actor discovery.
                port = int(self.peers[name]["url"].rsplit(":", 1)[1])
                with socket.create_connection(("127.0.0.1", port), timeout=.1):
                    return
            except OSError:
                time.sleep(.01)
        self.fail("node did not start: " + name)

    def send(self, target, kind, body=None, sender="probe", message_id=None):
        message = envelope(sender, target, kind, body or {}, self.peers[sender]["key"], message_id)
        return message, post(self.peers[target]["url"], message)

    def wait(self, correlation, kind=None):
        deadline = time.monotonic() + 5
        with self.condition:
            while True:
                match = next((m for m in self.messages if m["body"].get("correlation_id") == correlation
                              and (kind is None or m["type"] == kind)), None)
                if match:
                    return match
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self.fail("no reply for " + correlation)
                self.condition.wait(remaining)

    def test_discovery_and_client_only_refusal(self):
        message, _ = self.send("directory", "directory.lookup.requested.v1")
        self.assertEqual(self.wait(message["id"])["body"]["nodes"][0]["id"], "worker")
        message, _ = self.send("desk-a", "work.requested.v1")
        self.assertEqual(self.wait(message["id"])["body"]["reason"], "unsupported_type")

    def test_lost_receipt_duplicate_and_restart(self):
        message, receipt = self.send("worker", "work.requested.v1")
        self.assertFalse(receipt["duplicate"])
        self.assertEqual(self.wait(message["id"])["type"], "work.accepted.v1")
        self.processes["worker"].kill()
        self.processes["worker"].wait()
        self.start("worker")
        self.assertTrue(post(self.peers["worker"]["url"], message)["duplicate"])
        second, _ = self.send("worker", "work.requested.v1")
        self.assertEqual(self.wait(second["id"])["body"]["reason"], "busy")

    def test_two_desks_compete_for_one_slot(self):
        def offer(sender):
            self.send("worker", "work.requested.v1", sender=sender)
        threads = [threading.Thread(target=offer, args=(name,)) for name in ("desk-a", "desk-b")]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        outcomes = []
        deadline = time.monotonic() + 5
        while len(outcomes) < 2 and time.monotonic() < deadline:
            outcomes = []
            for name in ("desk-a", "desk-b"):
                query, _ = self.send(name, "projection.requested.v1")
                outcomes.extend(m["type"] for m in self.wait(query["id"])["body"]["events"])
        self.assertCountEqual(outcomes, ["work.accepted.v1", "work.refused.v1"])

    def test_only_the_owner_can_cancel_work(self):
        work, _ = self.send("worker", "work.requested.v1")
        self.wait(work["id"])
        cancel, _ = self.send("worker", "work.cancel.requested.v1", {"request": work["id"]}, sender="desk-b")
        # Observe the refusal through desk-b's published projection.
        deadline = time.monotonic() + 5
        events = []
        while not events and time.monotonic() < deadline:
            query, _ = self.send("desk-b", "projection.requested.v1")
            events = self.wait(query["id"])["body"]["events"]
        self.assertEqual(events[0]["body"]["reason"], "not_owner_or_not_active")
        cancel, _ = self.send("worker", "work.cancel.requested.v1", {"request": work["id"]})
        self.assertEqual(self.wait(cancel["id"])["type"], "work.cancelled.v1")

    def test_outbox_recovers_when_recipient_returns(self):
        self.processes["desk-a"].terminate()
        self.processes["desk-a"].wait()
        self.send("worker", "work.requested.v1", sender="desk-a")
        self.processes["worker"].terminate()
        self.processes["worker"].wait()
        self.start("worker")
        self.start("desk-a")
        deadline = time.monotonic() + 5
        events = []
        while not events and time.monotonic() < deadline:
            query, _ = self.send("desk-a", "projection.requested.v1")
            events = self.wait(query["id"])["body"]["events"]
        self.assertEqual(events[0]["type"], "work.accepted.v1")

    def test_auth_conflict_and_no_remote_methods(self):
        message, _ = self.send("worker", "work.requested.v1")
        altered = envelope("probe", "worker", "other.v1", {}, self.peers["probe"]["key"], message["id"])
        with self.assertRaises(urllib.error.HTTPError) as error:
            post(self.peers["worker"]["url"], altered)
        self.assertEqual(error.exception.code, 409)
        error.exception.close()
        message["body"]["tamper"] = True
        with self.assertRaises(urllib.error.HTTPError) as error:
            post(self.peers["worker"]["url"], message)
        self.assertEqual(error.exception.code, 403)
        error.exception.close()
        with self.assertRaises(urllib.error.HTTPError) as error:
            urllib.request.urlopen(self.peers["worker"]["url"] + "/state")
        self.assertEqual(error.exception.code, 501)
        error.exception.close()

    def submit(self, target, task, origin="desk-a", delay_ms=0):
        message, _ = self.send(origin, "task.submit.requested.v1", {
            "target": target, "payload": {"task": task, "delay_ms": delay_ms}})
        submitted = self.wait(message["id"], "task.submitted.v1")
        return message, submitted["body"]["child"]

    def test_desk_tasks_worker_and_projects_actual_result(self):
        message, _ = self.submit("worker", {"op": "sum", "values": [4, 7, 9]})
        completed = self.wait(message["id"], "task.completed.v1")
        self.assertEqual(completed["body"]["result"]["result"], 20)
        self.assertEqual(completed["body"]["result"]["executed_by"], "worker")
        query, _ = self.send("desk-a", "projection.requested.v1")
        task = self.wait(query["id"])["body"]["tasks"][message["id"]]
        self.assertEqual(task["status"], "work.completed.v1")
        self.assertEqual(task["result"]["result"], 20)

    def test_desk_tasks_other_desk_and_worker_can_task_desk(self):
        for origin in ("desk-a", "worker"):
            message, _ = self.submit("desk-b", {"op": "sum", "values": [3, 8]}, origin=origin)
            completed = self.wait(message["id"], "task.completed.v1")
            self.assertEqual(completed["body"]["result"]["result"], 11)
            self.assertEqual(completed["body"]["node"], "desk-b")

    def test_real_peer_conversation(self):
        message, _ = self.send("desk-a", "task.submit.requested.v1", {
            "target": "desk-b", "operation": "conversation.requested.v1", "payload": {"text": "hello peer"}})
        completed = self.wait(message["id"], "task.completed.v1")
        self.assertEqual(completed["body"]["result"]["text"], "hello peer")
        self.assertEqual(completed["body"]["node"], "desk-b")

    def test_task_failure_returns_and_releases_capacity(self):
        message, _ = self.submit("worker", {"op": "sum", "values": ["bad"]})
        failed = self.wait(message["id"], "task.failed.v1")
        self.assertEqual(failed["body"]["status"], "work.failed.v1")
        message, _ = self.submit("worker", {"op": "sum", "values": [1, 2]})
        self.assertEqual(self.wait(message["id"], "task.completed.v1")["body"]["result"]["result"], 3)

    def test_restart_during_execution_returns_one_logical_result(self):
        message, child = self.submit("worker", {"op": "sum", "values": [10, 20]}, delay_ms=600)
        # Acceptance must reach the requesting actor before fault injection.
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            query, _ = self.send("desk-a", "projection.requested.v1")
            tasks = self.wait(query["id"])["body"]["tasks"]
            if message["id"] in tasks:
                self.assertEqual(tasks[message["id"]]["status"], "work.accepted.v1")
                break
        else:
            self.fail("acceptance missing")
        self.processes["worker"].kill()
        self.processes["worker"].wait()
        self.start("worker")
        completed = self.wait(message["id"], "task.completed.v1")
        self.assertEqual(completed["body"]["result"]["result"], 30)
        query, _ = self.send("desk-a", "projection.requested.v1")
        events = self.wait(query["id"])["body"]["events"]
        results = [event for event in events if event["type"] == "work.completed.v1"
                   and event["body"]["correlation_id"] == child]
        self.assertEqual(len(results), 1)

    def test_receives_conversation_while_executing(self):
        work, _ = self.submit("worker", {"op": "sum", "values": [5, 6]}, delay_ms=700)
        message, _ = self.send("desk-b", "task.submit.requested.v1", {
            "target": "worker", "operation": "conversation.requested.v1", "payload": {"text": "still responsive?"}})
        reply = self.wait(message["id"], "task.completed.v1")
        self.assertEqual(reply["body"]["result"]["text"], "still responsive?")
        self.assertFalse(any(m["type"] == "task.completed.v1" and m["body"].get("correlation_id") == work["id"]
                             for m in self.messages))
        self.assertEqual(self.wait(work["id"], "task.completed.v1")["body"]["result"]["result"], 11)

    def test_cancel_through_requesting_desk_releases_worker(self):
        work, _ = self.submit("worker", {"op": "sum", "values": [99]}, delay_ms=5000)
        cancel, _ = self.send("desk-a", "task.cancel.requested.v1", {"request": work["id"]})
        self.wait(work["id"], "task.cancelled.v1")
        query, _ = self.send("desk-a", "projection.requested.v1")
        self.assertEqual(self.wait(query["id"])["body"]["tasks"][work["id"]]["status"], "work.cancelled.v1")
        next_work, _ = self.submit("worker", {"op": "sum", "values": [1]})
        self.assertEqual(self.wait(next_work["id"], "task.completed.v1")["body"]["result"]["result"], 1)

    # Self-protection against hostile or broken peers.

    def restart(self, name, **changes):
        """Harness fault control: stop a node, change its local config, start it again."""
        self.processes[name].kill()
        self.processes[name].wait()
        path = Path(self.tmp.name, name + ".json")
        path.write_text(json.dumps(dict(json.loads(path.read_text()), **changes)))
        self.start(name)

    def refusal(self, target, message):
        with self.assertRaises(urllib.error.HTTPError) as error:
            post(self.peers[target]["url"], message)
        with error.exception:
            return error.exception.code, json.loads(error.exception.read())

    def test_full_inbox_refuses_without_eviction_and_sender_retries(self):
        self.restart("worker", paused=True, capacity=4, sender_capacity=2)
        first, receipt = self.send("worker", "conversation.requested.v1", {"text": "one"})
        self.assertFalse(receipt["duplicate"])
        self.send("worker", "conversation.requested.v1", {"text": "two"})
        # One sender cannot take more than its share of the inbox.
        extra = envelope("probe", "worker", "conversation.requested.v1", {"text": "three"}, self.peers["probe"]["key"])
        self.assertEqual(self.refusal("worker", extra), (429, {"error": "inbox_full", "retry_after_ms": 250}))
        for text in ("four", "five"):
            self.send("worker", "conversation.requested.v1", {"text": text}, sender="desk-b")
        other = envelope("directory", "worker", "conversation.requested.v1", {}, self.peers["directory"]["key"])
        self.assertEqual(self.refusal("worker", other)[0], 429)
        # A retry of a stored message still gets its receipt while the inbox is full.
        self.assertTrue(post(self.peers["worker"]["url"], first)["duplicate"])
        # Desk A's request to the full worker is refused; desk A keeps it and retries.
        work, child = self.submit("worker", {"op": "sum", "values": [2, 3]})
        self.restart("worker", paused=False)
        self.assertEqual(self.wait(work["id"], "task.completed.v1")["body"]["result"]["result"], 5)
        # Nothing stored was evicted: both stored probe messages got their replies.
        self.wait(first["id"], "conversation.completed.v1")
        self.assertEqual(self.attempts.get("two"), 1)

    def test_receiver_refuses_oversized_and_stalled_bodies(self):
        port = int(self.peers["worker"]["url"].rsplit(":", 1)[1])
        with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
            sock.sendall(b"POST /inbox HTTP/1.1\r\nHost: x\r\nContent-Length: 70000\r\n\r\n")
            self.assertIn(b" 413 ", sock.recv(200))
        # A body shorter than its declared length must not hold the connection open.
        with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
            sock.sendall(b"POST /inbox HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n{")
            started = time.monotonic()
            try:
                closed = sock.recv(10) == b""
            except ConnectionResetError:
                closed = True
            except socket.timeout:
                closed = False
            self.assertTrue(closed and time.monotonic() - started < 4.5, "stalled connection stayed open")
        message, _ = self.send("worker", "conversation.requested.v1", {"text": "still here"})
        self.wait(message["id"], "conversation.completed.v1")

    def test_oversized_reply_is_refused_once_instead_of_retried(self):
        big = "x" * 40000
        for _ in range(2):
            message, _ = self.send("desk-a", "task.submit.requested.v1", {
                "target": "desk-b", "operation": "conversation.requested.v1", "payload": {"text": big}})
            self.wait(message["id"], "task.completed.v1")
        # The projection now exceeds the message limit, so desk A sends a small refusal.
        query, _ = self.send("desk-a", "projection.requested.v1")
        reply = self.wait(query["id"])
        self.assertEqual((reply["type"], reply["body"]["reason"]), ("request.refused.v1", "message_too_large"))
        later, _ = self.send("desk-a", "conversation.requested.v1", {"text": "after"})
        self.wait(later["id"], "conversation.completed.v1")
        self.assertEqual(len([m for m in self.messages if m["body"].get("correlation_id") == query["id"]]), 1)

    def test_same_id_from_two_senders_does_not_collide(self):
        shared = "shared-id"
        _, first = self.send("worker", "conversation.requested.v1", {"text": "from probe"}, message_id=shared)
        _, second = self.send("worker", "conversation.requested.v1", {"text": "from desk-b"},
                              sender="desk-b", message_id=shared)
        self.assertEqual((first["duplicate"], second["duplicate"]), (False, False))
        self.assertEqual(self.wait(shared, "conversation.completed.v1")["body"]["text"], "from probe")
        _, again = self.send("worker", "conversation.requested.v1", {"text": "from probe"}, message_id=shared)
        self.assertTrue(again["duplicate"])

    def test_permanent_refusal_stops_retries_and_others_flow(self):
        self.respond = lambda message, _attempt: (
            (409, b'{"error":"id_conflict"}', None) if message["body"].get("text") == "reject me" else None)
        rejected, _ = self.send("desk-a", "conversation.requested.v1", {"text": "reject me"})
        later, _ = self.send("desk-a", "conversation.requested.v1", {"text": "after"})
        self.wait(later["id"], "conversation.completed.v1")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            query, _ = self.send("desk-a", "projection.requested.v1")
            records = self.wait(query["id"])["body"].get("rejected", [])
            if records:
                break
        else:
            self.fail("rejection not recorded")
        self.assertEqual([(r["to"], r["error"]) for r in records], [("probe", "id_conflict")])
        self.assertEqual(self.attempts["reject me"], 1)

    def test_transient_failure_backs_off_then_delivers(self):
        started = time.monotonic()
        self.respond = lambda message, _attempt: (
            (503, b"{}", None) if message["body"].get("text") == "busy" and time.monotonic() - started < 1.2 else None)
        message, _ = self.send("desk-a", "conversation.requested.v1", {"text": "busy"})
        self.wait(message["id"], "conversation.completed.v1")
        # A fixed 20 ms retry would make about 60 attempts in 1.2 s; backoff makes far fewer.
        self.assertTrue(2 <= self.attempts["busy"] <= 14, self.attempts["busy"])

    def test_hostile_responses_do_not_release_or_stop_delivery(self):
        answers = {1: (200, b"[]", None), 2: (200, b'{"receipt":"some-other-id"}', None),
                   3: (200, b"not json", None), 4: (200, b'{"rec', 100)}
        self.respond = lambda message, attempt: (
            answers.get(attempt) if message["body"].get("text") == "hostile" else None)
        message, _ = self.send("desk-a", "conversation.requested.v1", {"text": "hostile"})
        self.wait(message["id"], "conversation.completed.v1")
        self.assertEqual(self.attempts["hostile"], 5)
        later, _ = self.send("desk-a", "conversation.requested.v1", {"text": "after"})
        self.wait(later["id"], "conversation.completed.v1")

    def test_poison_message_is_quarantined_and_queue_keeps_flowing(self):
        poison, _ = self.send("desk-a", "task.submit.requested.v1", {"target": []})
        healthy, _ = self.send("desk-a", "conversation.requested.v1", {"text": "next"})
        self.wait(healthy["id"], "conversation.completed.v1")
        refusal = self.wait(poison["id"])
        self.assertEqual((refusal["type"], refusal["body"]["reason"]), ("request.refused.v1", "processing_failed"))
        self.restart("desk-a")
        after, _ = self.send("desk-a", "conversation.requested.v1", {"text": "after restart"})
        self.wait(after["id"], "conversation.completed.v1")
        self.assertEqual(len([m for m in self.messages if m["body"].get("correlation_id") == poison["id"]]), 1)

    def test_dead_peer_does_not_delay_a_healthy_peer(self):
        # Replace desk-b with a socket that accepts connections and never answers.
        self.processes["desk-b"].kill()
        self.processes["desk-b"].wait()
        port = int(self.peers["desk-b"]["url"].rsplit(":", 1)[1])
        with socket.socket() as silent:
            silent.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            silent.bind(("127.0.0.1", port))
            silent.listen(50)
            started = time.monotonic()
            message, _ = self.send("desk-a", "task.submit.requested.v1", {
                "target": "desk-b", "operation": "conversation.requested.v1", "payload": {"text": "hello"}})
            self.wait(message["id"], "task.submitted.v1")
            self.assertLess(time.monotonic() - started, 0.8)


if __name__ == "__main__":
    unittest.main(verbosity=2)
