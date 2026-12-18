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
to cancel. Priority is only message intent; it cannot bypass ownership or capacity.
The example worker allows cancellation before its bounded computation starts.

Accepted delayed work stores a local execution deadline. It wakes on a timer rather
than a polling threshold. Inbound messages wake the consumer immediately; committed
outbound messages wake delivery immediately. Only failed delivery has a retry timer.
There is no sleep between receipt and dispatch. The computations are small and run
inside the actor; this does not prove responsiveness during long CPU work.

## Delivery and state

The inbox records the immutable message ID and digest before returning its receipt.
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
- Cancellation ownership despite an urgent priority hint.
- A worker process killed after acceptance, then one logical completion after restart.
- A requester offline when its result is published; the worker then restarts with the
  undelivered result before the requester returns.
- Durable duplicate receipts and conflicting reuse of an ID after restart.
- Invalid signatures, malformed task input and refusal of a remote-state request.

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
5. Bounded retention, sender queues, connection limits, retry backoff, permanent-error
   handling and dead letters. Inbox and frame bounds exist; other storage is unbounded.
   Projection replies also need pagination to remain within the frame limit.
6. TLS, authenticated receipts, key rotation, full envelope schemas, and version negotiation.
7. OS and credential isolation. Separate BEAM processes prove the message API boundary;
   same-user processes can still reach each other's files. No artifact or privacy
   security conformance claim follows from these tests.

The next protocol tests should add an effect-service actor and a controllable clock
for fencing and reconciliation, then a fault transport for explicit lost receipts,
duplication and event reordering.
