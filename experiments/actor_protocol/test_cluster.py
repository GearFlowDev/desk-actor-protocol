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
                    cluster.messages.append(message)
                    cluster.condition.notify_all()
                data = json.dumps({"receipt": message["id"]}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.probe = ThreadingHTTPServer(("127.0.0.1", ports[0]), Probe)
        threading.Thread(target=self.probe.serve_forever, daemon=True).start()
        for name, port in zip(names[1:], ports[1:]):
            config = dict(id=name, port=port, key=self.peers[name]["key"], peers=self.peers,
                          db=str(Path(self.tmp.name) / (name + ".sqlite")),
                          worker=name == "worker", executor=name in ("worker", "desk-b"),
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

    def test_cancel_requires_owner_and_priority_cannot_force(self):
        work, _ = self.send("worker", "work.requested.v1")
        self.wait(work["id"])
        cancel, _ = self.send("worker", "work.cancel.requested.v1", {"request": work["id"], "priority": "urgent"}, sender="desk-b")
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
