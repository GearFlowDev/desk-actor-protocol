# Python actor protocol reference

This cluster exercises the [original actor design](../../docs/inspiration.md). Compare it with the [Elixir cluster](../actor_protocol_elixir/README.md). It needs Python 3.10 or later and no packages.

Run from this directory:

```sh
python3 -m unittest -v test_cluster
```

Each test starts four OS processes: a directory, a client-only desk, a desk with
execution behavior and a one-slot worker. A test probe receives replies through its inbox. Each node owns a
separate SQLite database. Peer traffic uses JSON over HTTP on loopback. The harness
owns process start, stop and fault injection; those operations are outside the protocol.
Tests do not query actor databases or use a remote state API. The published projection
is an explicit request/reply behavior.

The tests cover discovery, refusal by a client-only node, durable inbox receipt,
duplicate delivery after restart, conflicting reuse of a message ID, signature
failure, recovery with an offline recipient, two desks competing for one slot,
and cancellation ownership. They use deadlines and condition notifications rather
than a fixed wait to infer success. Temporary files and child processes are removed
at test end.

Other tests check that a node protects itself from hostile or broken peers: a full
inbox and a per-sender share, oversized and stalled request bodies, an oversized
reply, the same message ID from two senders, a permanent refusal, a transient
failure with backoff, malformed delivery responses, a message whose handler raises,
and a peer that accepts connections but never answers. One test restarts a node
with `paused: true`, a test-only config flag that stops its consumer so its inbox
stays full.

The end-to-end tests ask an originating node to send the work request itself.
They check desk-to-worker, desk-to-desk and worker-to-desk execution, peer
conversation, failure followed by new work, cancellation through the originating
desk, responsiveness during delayed work, and restart during execution. The target
computes a sum or SHA-256 locally and returns a completion message. The originating
actor stores the result in a durable task projection and reports it to the requester.
These paths do not impersonate the originating actor from the harness.

For example, send `task.submit.requested.v1` to desk A with this body:

```json
{"target":"worker","payload":{"task":{"op":"sum","values":[4,7,9]}}}
```

Desk A sends `work.requested.v1` to the worker. The worker sends `work.accepted.v1`,
computes 20, then sends `work.completed.v1` to desk A. Desk A updates its projection
and sends `task.completed.v1` to the original requester. `task.submit` is an example
application behavior, not a mandatory federation control method. A node can refuse it.
For a text exchange, set `operation` to `conversation.requested.v1` and the payload
to `{"text":"hello peer"}`. For cancellation, send `task.cancel.requested.v1` to
desk A with `{"request":"<original task.submit message ID>"}`.

## Implementation choices

- `POST /inbox` is the only peer endpoint. Receipt follows a database commit.
- An inbox row, state change, reply outbox row and processed marker are committed
  in one transaction. A crash can repeat delivery but cannot repeat the state change.
- The sender retains an outbox row until it gets a receipt for that message ID.
  Retries preserve the original bytes and ID. A duplicate gets a new transport receipt.
- One actor consumer serializes work decisions. Only the owner can cancel work, and
  a busy worker refuses a second task. Cancellation is a request that this example worker accepts
  when its owner asks. Completion and failure free the slot. Tasks are bounded pure
  computations; there is no shell execution or model call. `hold` is a test task
  that stays active until cancellation. `delay_ms` schedules local execution, so
  restart can test recovery of accepted work without an external timing dependency.
- Discovery returns configured references. A directory entry does not enroll a node:
  local peer configuration supplies the trust boundary.
- The receiver wakes on committed delivery. Its next local execution deadline can
  also wake it. Outbound messages wake delivery after commit. There is no idle polling
  delay before processing a received message.

## Self-protection

- **Inbox full.** The inbox holds at most `capacity` unprocessed messages (default
  1000), and at most `sender_capacity` from one sender (default 250). Over either
  limit the node answers 429 `inbox_full` and stores nothing. It never drops or
  evicts a stored message. A retry of a message that is already stored still gets
  its receipt. A processed row keeps its digest for deduplication, but its content
  is deleted and it does not count against capacity.
- **Message too large.** The receiver checks `Content-Length` before it reads the
  body and answers 413 `message_too_large` above 64 KiB, with no state change. A
  read timeout (`read_timeout_s`, default 2 s) closes a connection whose body is
  shorter than it declared. The sender checks each envelope's size before it
  queues it. An oversized reply becomes a small `request.refused.v1` with reason
  `message_too_large`; an oversized forwarded task becomes `task.refused.v1`.
  An oversized message never enters the outbox.
- **Duplicates.** The dedupe key is (sender, ID), with a SHA-256 digest of the
  signed content. The same content again gets a duplicate receipt and is processed
  once, also after a restart. Different content under the same key gets 409
  `id_conflict`, and the stored row is not changed. Two senders can use the same ID.
- **Delivery errors.** A 4xx response other than 429 is permanent: the sender stops
  retrying, marks the outbox row `rejected` with the error, and keeps delivering
  other rows. The published projection lists recent rejected rows. A 429, a 5xx, a
  connection failure or a malformed response is retried with capped exponential
  backoff and jitter (`retry_base_ms`, default 250; `retry_cap_ms`, default 30000;
  the tests use 20 and 300). Each target has its own delivery thread, so a peer
  that never answers delays only messages to itself.
- **Inbox poisoning.** The consumer records each attempt in the database before it
  processes a message. If the handler raises, the transaction rolls back. After 3
  failed attempts the row moves to `quarantined`, which survives restart and no
  longer blocks the queue. A quarantined request gets one `request.refused.v1` with
  reason `processing_failed`. A quarantined reply, event or refusal gets no answer.
  Execution of an accepted task uses the same attempt limit.
- **Receipts.** An outbox row is released only by HTTP 200 with a JSON object whose
  `receipt` is exactly that message ID, from the configured peer URL. The receipt
  is not signed, so anything that can answer on that loopback port can forge it or
  forge a permanent error.

Still not covered: connection count limits (each connection gets a thread), a limit
on the outbox or on quarantined rows, retention of dedupe digests, and a way to
retry or inspect quarantined rows. Retry backoff is kept in memory and restarts
from the base delay after a restart.

## Gaps found and limits

This is a runnable contract experiment, not a conforming production client.
The following decisions need protocol text and further implementations:

1. **Receipt identity and validity.** A successful HTTP status alone cannot release
   an outbox row. This implementation requires the same message ID in the receipt.
   Production must also authenticate the endpoint and define receipt rejection.
2. **Message ID namespace and conflict.** The example keys IDs by (sender, ID) and
   refuses different signed bytes for an existing key (409). The spec must define
   key rotation on retry.
3. **Retention.** Durable deduplication currently has no expiry. A bounded store needs
   a retry horizon, retention agreement and behavior when an old ID reappears.
4. **Authority on discovery and projections.** Static trust permits all configured
   peers to request the small published projection. Real office, principal, audience,
   subscription and revocation checks are still required. Membership alone must not
   grant private event access.
5. **Failure and overload.** A full inbox returns 429 with a retry hint. The sender
   treats other 4xx answers as permanent and backs off on the rest (see
   Self-protection). The spec must still define retryable errors, dead letters,
   the retry horizon and sender queue limits.
6. **Projection continuity.** The example keeps the last 200 received facts. It has
   no stream sequence, gap detection, cursor, replay, snapshot boundary or compaction.
   It must not be used to claim the projection conformance cases pass.
7. **Worker outcomes.** A single slot tests acceptance races. Lease expiry, fencing,
   deadline checks, safe preemption, tool idempotency and uncertain external effects
   need a fake effect service and controllable clock next. Pure computation can be
   repeated safely after a crash; this does not establish exactly-once external effects.
8. **Wire compatibility.** `desk.actor/0` is an experimental profile. It uses a reduced
   envelope and HMAC with preconfigured test keys. It does not implement the doc's
   principal, office, authority reference, cryptographic negotiation or full schemas.
9. **Isolation.** Separate processes and inbox-only endpoints test the API boundary.
   Same-user processes can access each other's files. This does not prove OS isolation,
   credential isolation, artifact safety or cross-office privacy.
10. **Delegation authority.** The example lets trusted peers ask a node to submit
    work to another configured peer. This is a test policy, not a safe production
    default. Principal propagation, bounded delegation and per-action grants must
    constrain this path before it can run tools or handle private office data.

The next useful increment is a fault proxy and fake effect actor. They can test lost
receipts on the wire, delayed and reordered events, lease expiry without a replacement
worker, and reconciliation after an effect succeeds but its result is lost.
