# Elixir actor protocol reference

This cluster exercises the [original actor design](../../docs/inspiration.md). The [Python cluster](../actor_protocol/README.md) provides a second experimental wire format. The Mix harness compiles the source in [lib/desk/federation](../../lib/desk/federation).

Requires Elixir 1.19 and OTP 28. It uses OTP JSON, crypto and TCP; no packages are
required. Run from this directory:

```sh
mix test --warnings-as-errors
mix run demo.exs
```

The demo starts four separate BEAM OS processes: a directory, a client-only desk,
a desk that can execute tasks, and a worker. It discovers nodes through an inbox,
runs desk-to-worker, desk-to-desk and worker-to-desk tasks, then kills and restarts
the worker after acceptance to show recovery. It prints results and the requester's
projection. It stops all child processes and removes temporary files when done.

## What the cluster implements

Every node uses `Desk.Federation.Actor`, a GenServer with private state. Its
configuration selects behaviors; worker and client are not separate peer types.
There is no peer state-read method, remote file operation or remote process control.
The harness has process controls for faults. Those are outside the protocol.

An initiating node receives an application message such as:

```json
{"type":"task.submit.requested.v1","body":{"target":"worker","payload":{"task":{"op":"sum","values":[4,7,9]}}}}
```

The initiating node sends `work.requested.v1` through its own outbox. The target
independently accepts or refuses. An executing node calculates the result locally
and sends `work.completed.v1` or `work.failed.v1`. The initiating node projects
the result into its task record and sends the outcome to the original requester.
Supported task operations are `sum`, `sha256` and the test-only `hold`.
`task.submit` is example application behavior, not a mandatory federation method.

`conversation.requested.v1` and `conversation.completed.v1` exercise a direct peer
exchange. `task.cancel.requested.v1` asks the initiating node to request cancellation
from its peer. Both stages check the requesting owner. The target decides whether
to cancel. Only the owner can cancel, and a busy worker refuses a second task.
The example worker allows cancellation before its bounded computation starts.

Accepted delayed work stores a local execution deadline. It wakes on a timer rather
than a polling threshold. Inbound messages wake the consumer immediately; committed
outbound messages wake delivery immediately. Only failed delivery has a retry timer.
There is no sleep between receipt and dispatch. The computations are small and run
inside the actor; this does not prove responsiveness during long CPU work.

## Delivery and state

The inbox records the sender, message ID and digest before returning its receipt.
Retries with the same content get a duplicate receipt. Reuse with different content
is refused. Processing commits the private state change, removal from the pending
inbox and new outbox messages in one atomic snapshot. Outbound delivery retains the
same envelope until a receipt names the same ID. Recovery resumes inbox processing,
outbox delivery and the local execution deadline.

Each actor stores its own snapshot file, mode 0600. `Store` writes and syncs a new
file, then renames it over the prior snapshot. This is a small crash-recovery store,
not a production database. It does not sync the parent directory after rename and
does not claim power-loss durability. Every change rewrites the snapshot; the format
is an internal Erlang term with safe decoding, not a peer transport format.

The test probe receives signed inbox messages. Tests observe the public projection
through inbox requests; they do not read actor files or call `:sys.get_state`.
The projection contains recent received facts, published work facts and task outcomes.

## Tests

The real-process tests cover:

- Desk-to-worker, desk-to-desk and worker-to-desk task execution, including sums and hashes.
- A conversation during delayed work, with the work still pending when the reply arrives.
- Inbox discovery and refusal of execution by a client-only node.
- Two initiating desks competing for the worker's one slot.
- Failure and cancellation, followed by successful new work on the freed slot.
- Cancellation by a peer that does not own the work is refused.
- A worker process killed after acceptance, then one logical completion after restart.
- A requester offline when its result is published; the worker then restarts with the
  undelivered result before the requester returns.
- Durable duplicate receipts and conflicting reuse of an ID after restart.
- Invalid signatures, malformed task input and refusal of a remote-state request.
- Self-protection: a full inbox and a per-sender share, an oversized and a stalled
  frame, an oversized reply, the same ID from two senders, a permanent and a
  transient delivery error, malformed delivery responses, a stored message whose
  handler raises, and a task whose computation raises.

Some tests restart a node with changed local config through the harness. The
`consume: false` flag is test-only: it stops the consumer so the inbox stays full.
One test writes a malformed entry into a stopped node's snapshot, as fault injection.

## Self-protection

- **Inbox full.** The inbox holds at most `inbox_limit` unprocessed messages
  (default 1000), and at most `sender_limit` from one sender (default 250). Over
  either limit the node answers `inbox_full` and stores nothing. It never drops or
  evicts a stored message. A retry of a message that is already stored still gets
  its receipt. A processed message leaves the queue; only its digest stays.
- **Message too large.** The server reads the 4-byte frame length itself. Above
  64 KiB it answers `message_too_large` before it reads the body. The body must
  arrive within 1 s, or the connection closes with no state change. The sender
  checks each envelope's size before it queues it. An oversized reply becomes a
  small `request.refused.v1` with reason `message_too_large`; an oversized forwarded
  task becomes `task.refused.v1`. An oversized message never enters the outbox.
- **Duplicates.** The dedupe key is {sender, ID}, with a SHA-256 digest of the signed
  payload. The same content again gets a duplicate receipt and is processed once,
  also after a restart. Different content gets `id_conflict`, and the stored record
  is not changed. Two senders can use the same ID.
- **Delivery errors.** `id_conflict`, `invalid_or_unauthorized` and
  `message_too_large` are permanent: the sender stops retrying, removes the message
  from the outbox and keeps a record of the last 50 rejections in the published
  projection. Other errors, connection failures and malformed responses are retried
  with capped exponential backoff and jitter (`retry_base_ms`, default 250;
  `retry_cap_ms`, default 30000; the tests use 20 and 300). Each message is
  delivered by its own process, so a dead peer delays only its own messages.
- **Inbox poisoning.** The actor saves the attempt count before it processes an
  entry. If the handler raises, the state change is discarded. After 3 failed
  attempts the entry moves to a quarantine map, which survives restart and no
  longer blocks the queue. A quarantined request gets one `request.refused.v1` with
  reason `processing_failed`. A quarantined reply, event or refusal gets no answer.
  A task whose computation raises fails with `processing_failed`; its attempts are
  also saved first, so a task that kills the node is given up after 3 tries.
- **Receipts.** An outbox entry is released only by a JSON object whose `receipt`
  is exactly that message ID, read from the connection to the configured peer port.
  Receipts and errors are not signed, so anything that can answer on that port can
  forge a receipt or a permanent error.

Still not covered: a limit on open connections (each gets a process), a limit on
the outbox or on quarantined entries, retention of dedupe digests, and a way to
retry or inspect quarantined entries. Retry backoff is kept in memory and restarts
from the base delay after a restart. The snapshot format changed with these fields;
an older snapshot file is not migrated.

## Wire profile and remaining gaps

This profile is `desk.actor/0-elixir`. It uses length-prefixed JSON frames over
loopback TCP, capped at 64 KiB. An envelope carries a JSON payload string and an
Ed25519 signature over that exact string. Each node has its own private key; peers
have only public keys. There is one envelope and receipt per connection. There is
no Erlang distribution between nodes. This is not wire-compatible with the earlier
Python HMAC/HTTP profile, and neither encoding is the final negotiated protocol.

The following are still open, not covered by a passing cluster run:

1. Office membership, human principal proof, per-action authority, bounded delegation,
   audience checks and revocation. Configured test peers can request the published
   projection and ask an actor to submit work. This is not a safe production policy.
2. Dynamic enrollment, address changes and trust verification after directory referral.
   Discovery returns references; local configuration supplies identity trust.
3. Stream sequences, subscriptions, cursor replay, snapshots and access checks during
   replay. The 200-event projection is not a replay implementation. Outbound delivery
   can reorder messages; task completion cannot regress to acceptance once terminal.
4. Leases, fencing, safe preemption of running tools and idempotent external effects.
   Pure computations can repeat after a crash; there is no exactly-once effect claim.
5. Bounded retention, sender queues, connection limits and dead letters. Inbox and
   frame bounds, backoff and permanent-error handling exist (see Self-protection);
   other storage is unbounded. A projection larger than one frame is refused, not
   paginated.
6. TLS, authenticated receipts, key rotation, full envelope schemas, and version negotiation.
7. OS and credential isolation. Separate BEAM processes prove the message API boundary;
   same-user processes can still reach each other's files. No artifact or privacy
   security conformance claim follows from these tests.

The next protocol tests should add an effect-service actor and a controllable clock
for fencing and reconciliation, then a fault transport for explicit lost receipts,
duplication and event reordering.
