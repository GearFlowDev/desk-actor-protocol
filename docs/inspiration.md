# Inspiration for the Desk Actor Protocol

A message contract for building clients, desks and workers as isolated actors, with immediate delivery and views built from published events.

> This is the original revision 3 discussion draft, adapted for publication. The design questions and sample messages reflect that stage of the proposal. See the [v1 candidate](actor-protocol/README.md) for the current wire contract.

## Purpose

Build a client library that connects independent nodes through their inboxes. A client can support a phone interface, CLI, desktop application, worker or desk. It does not require a particular language, model harness or internal storage design.

A person can send a request from a phone, see receipt and progress without polling, and resume after a disconnect. A laptop can execute permitted jobs for its owner or an approved fleet. Offices can exchange scoped requests without exposing their internal staff, files or rules.

The common protocol covers identity, messages, delivery, discovery, event subscriptions and projections. Desk and worker contracts add application messages above that foundation. Office-specific practices and UI layouts stay outside the wire contract.

## Agreed boundaries

1. **Each node is an isolated actor.** It can only send and receive messages. Its state, methods and rules are private.
2. **The inbox is the only external control interface.** No remote method invocation, shared-state write, direct process start or filesystem control is part of this protocol. Request names describe public messages, not callable internals.
3. **Only the receiver changes its state.** A message requests behavior. Authentication and authority do not let the sender force the receiver to act.
4. **Urgency is a request.** Priority, deadlines, cancellation and preemption do not override local scheduling. A node can make an explicit commitment through an acceptance message.
5. **Delivery is event driven.** A connected node learns of messages as they arrive. Polling intervals must not impose routine delay.
6. **Events drive projections.** A node publishes permitted facts. Clients build views from those facts without reading the node's private state.

A node can choose to stop, refuse work or report failure. Protocol conformance describes promised behavior; it creates no mechanism to force a node to comply. A host operator can install or repair software outside this protocol, but other actor nodes receive no such administration channel.

## Nodes, clients and offices

**Node** is the one actor entity type. Every node has a stable identity and a public inbox address. It can support several public message contracts.

| Term | Meaning |
| --- | --- |
| Client library | The connection engine. It authenticates, sends and receives inbox messages, resumes delivery and supports subscriptions. It is not a separate federation entity type. |
| Worker behavior | Advertise approved capabilities, accept or refuse work, run it locally and publish progress and results. |
| Desk behavior | Maintain office records, enforce authority, coordinate requests and publish permitted event streams. |
| Directory behavior | Accept introductions and return permitted referrals through messages. |
| Office | A durable identity, membership and authority boundary. It is not a machine or a boolean property on a node. |

A phone can run a client with a node identity and no worker behavior. It can read permitted streams, send messages, submit requests and present authenticated user actions. It cannot execute fleet work unless it supports that contract. One laptop can support client, worker and desk behavior. One office can use several nodes; one node can serve several offices under separate scopes.

Keep node identity, authenticated human or agent identity, and office identity distinct. The node that sends a person's action is not the person who authored it.

## Message contract

Proposed v1 uses a JSON envelope. A message ID identifies one immutable message across retries. Create a new ID for a reply or event. Reusing an ID with different signed content is a protocol error.

```
{
  "protocol": "desk-actors/1",
  "id": "urn:uuid:9aa903e7-4d6f-44d1-8440-cb1d383e1f1e",
  "kind": "request",
  "type": "work.requested.v1",
  "from": "node:laptop-a",
  "to": "node:worker-b",
  "correlation_id": "urn:uuid:91c16f7a-032a-47b5-9723-51993e158cb0",
  "causation_id": null,
  "created_at": "2026-12-16T16:00:00Z",
  "expires_at": "2026-12-16T16:05:00Z",
  "priority": "high",
  "principal": "person:example",
  "office": "office:example",
  "audience": ["office:example"],
  "authority_ref": "grant:example",
  "body": {
    "job_id": "job:example",
    "brief": "Build the requested preview.",
    "deadline": "2026-12-16T16:10:00Z"
  },
  "auth": {
    "key_id": "key:laptop-a/1",
    "signature": "BASE64URL_SIGNATURE"
  }
}
```

The identifiers above are illustrative. Production identities must be globally unambiguous and bound to trusted keys. Required fields are protocol, ID, kind, type, sender, receiver, creation time, priority, principal, audience, body and authentication. Requests need a correlation ID. Replies and events caused by a message also name that message in `causation_id`. Office and authority references are required when acting under office authority. Expiry is required for bounded offers and action authorization; ordinary durable chat need not expire.

- **Request:** asks the receiver to do something. It may be refused.
- **Reply:** responds to a request with a defined result or error.
- **Event:** states a fact from its issuer's perspective. Its schema defines what that fact means.

Proposed priority values are `low`, `normal`, `high` and `urgent`. They express sender intent. The receiver can apply quotas, fairness and its own priority policy. A message expiry bounds when it can be accepted; a work deadline bounds a requested outcome. Neither proves that execution stopped.

Publish machine-readable schemas for each message type, its reply and its events. Unknown message types receive an explicit unsupported response. Negotiate supported contracts through `protocol.hello.v1` messages. Extensions must not change the meaning of an existing type.

## Delivery and responsiveness

Provide durable delivery with retries and deduplication, not an exactly-once execution claim. A sender retains an outbound message until the destination inbox durably receives it. The receiver records the ID before acknowledging receipt. A duplicate returns the recorded receipt and does not create another inbox entry.

Transport receipts are messages from the destination node's inbox service. They do not assert that application behavior ran. A delivery failure known to occur before receipt differs from an unknown outcome after a connection loss.

| Signal | What the sender may rely on |
| --- | --- |
| Received | The destination inbox durably stored this message. |
| Accepted | The actor agreed to the stated commitment. |
| Progress | The actor reports a defined intermediate fact. |
| Completed | The contract's result and evidence are recorded. |
| Refused / unable to finish | The actor declined or cannot meet its commitment. The response states whether effects may already have occurred. |

Keep inbox receipt independent of model turns or long-running work. Connected transports notify on arrival. Reconnect resumes from acknowledged delivery. Long-poll can hold a connection open but must return immediately when a message arrives; its timeout is a connection maintenance limit, not a work delay. Disconnected nodes may receive a wake hint that means only “mail is pending.”

No fixed polling delay is on the healthy path. Measure receipt, acceptance and completion latency separately. Set service targets per deployed desk or worker rather than pretending every actor must process immediately. Failure timeouts bound waits; they do not schedule routine work.

Bound payloads, inbox storage, pending requests and retry traffic. Report overload promptly with stable error codes and retry guidance. Use reconnect backoff after failures. A full inbox must not acknowledge storage it did not complete. Rate-limit abusive priority claims.

## Discovery and relationships

1. **Bootstrap:** setup or a scoped invitation supplies one known inbox address and expected identity.
2. **Introduce:** send `node.introduction.requested.v1` with identity, return inbox, supported versions and selected capability advertisements.
3. **Discover:** send `directory.lookup.requested.v1` for a permitted public capability or office address.
4. **Refer:** the directory replies with permitted introductions, their issuer and validity period.
5. **Verify:** message the discovered node directly through its inbox. Verify its identity before trusting its reply. Negotiate any relationship through messages.

Advertisements are chosen public outputs. They are neither live internal-state inspection nor proof of current capacity. Directories can refer to other directories. No global registry is required.

**Connect** establishes transport and authentication. **Enroll** permits a node to support a scoped behavior. **Federate** establishes a relationship between offices. None implies the others. Discovery does not confer authority. Revocation, key rotation and address changes are authenticated messages with defined provenance; do not accept an identity change solely on a directory's assertion.

## Events, subscriptions and projections

A published event is an output contract, not a window into internal state. Nodes choose what they publish and to which audience. Event-driven behavior does not require every node to use event sourcing internally.

A subscriber sends `stream.subscription.requested.v1` to an inbox, naming stream, cursor, delivery inbox and filter. The issuer accepts or refuses. Events are delivered as messages to the subscription's inbox. A streaming connection is a transport for those messages; it is not a second control API.

Each event has an event ID, issuer, namespaced stream ID, stream sequence, event schema version, occurrence time, audience and payload. A retransmission preserves the event ID. Delivery uses a message ID as well, so delivery retries and event identity remain distinct.

- No global order is promised. Sequence numbers order one published stream only. Correlation and causation link exchanges across nodes.
- Projections deduplicate events and apply them in stream order. On a gap, buffer within a bound and request replay through the inbox.
- A projection displays its cursor and freshness. Its contents are published facts as of that position, not live authoritative state.
- For an expired cursor, reply `cursor_expired` and offer an authorized snapshot. The snapshot names the stream position it covers; replay starts after that position.
- Define retention and snapshot support for each contract. Persist a projection and its checkpoint together, or make replay application idempotent.
- Recheck access during replay and delivery. Use audience-scoped streams or opaque cursors so private event gaps do not leak activity.
- Revocation stops future delivery. It cannot erase previously disclosed facts; clients must apply the contract's cache and retention rules.

A UI sends an intent message to the authoritative actor. It does not edit a projection and treat that as a committed decision. The actor's published outcome updates the view.

## Client library contract

The library provides identity loading, signed envelopes, durable outbox and inbox delivery, receipts, retries, deduplication, connection recovery, request correlation, subscription cursors and schema validation. It exposes received messages to local application code. Those local functions are implementation details, not network endpoints.

A client-only node can discover permitted offices, read published records, subscribe to threads and items, send chat and requests, upload authorized artifacts and present a person's authenticated decision. It holds no authority beyond its principal and scopes. It does not advertise compute or accept jobs unless worker behavior is enabled.

The desk contract must define schemas for office discovery, room and thread listing, message history, new messages, item and decision actions, artifact registration and fetch references, subscriptions, membership changes and version conflicts. “Read” requests also go through an inbox and return messages or authorized data references.

For v1, use authenticated TLS and JSON. Bind the sender to its key and the human or agent principal to a verified authorization context. The cryptographic profile must specify canonical bytes, covered fields, replay protection, rotation and revocation before implementation. A node signature alone does not prove that a person authored or approved its payload.

## Worker message contract

A worker publishes capabilities and capacity estimates through messages. Another node sends a work request with job ID, brief and digest, needs, principal, authority, audience, isolation requirements, urgency, requested deadline, cost limit and completion criteria. It can also name a preferred worker.

The worker chooses whether to accept, defer or refuse. Push and pull describe transport or discovery behavior, not control rights. A worker may request more work, but no coordinator can directly assign execution or preempt it.

An acceptance identifies the attempt, commitment, any estimated start time, deadline agreement and supported cancellation or preemption behavior. Workers should favor urgent user work and safe preemption, but their implementation decides scheduling. A promise to prioritize is explicit; silence creates no promise.

A worker serving several offices reserves capacity locally before accepting. A remote capacity projection cannot allocate its last slot. Placement checks needs, served-office policy, authority, isolation and local capacity. A laptop starts owner-only; widening that policy is a separate authenticated request subject to its owner's rules.

### Execution rights and uncertainty

Where a job can write controlled shared resources, its acceptance includes a scoped execution lease, attempt ID, work key, epoch and expiry. Issuance and renewal are message exchanges. A gate checks the current lease, expiry, revocation, scope and any target version before allowing an effect. This is the gate actor applying its own rules.

Lease expiry limits permitted effects; it cannot stop another node's CPU. A stale attempt can submit evidence through a reconciliation message but does not regain execution rights. Persist lease and epoch decisions through issuer restarts. A lease must fail after expiry even if no replacement exists.

Cancellation and preemption are requests. The worker replies stopped, completed first, deferred or unable to stop safely. An unanswered cancel remains unresolved. Never turn missing contact into proof that nothing happened.

Default to no automatic repeat for work with ambiguous effects. Safe retries need an explicit contract. Each external action uses a stable action key and payload digest where the receiving system supports deduplication. Otherwise reconcile an uncertain send before repeating it. Separate branches do not prevent two merges; the merge gate must check authority and whether the result already landed.

Failure can cause duplicate computation, repeated uncontrolled actions and work that awaits reconciliation. This protocol preserves that limit. It promises neither one live process nor exactly-once arbitrary external effects.

## Authority, privacy and artifacts

An office pairing permits scoped communication, not general access. Requests preserve the original principal, source, purpose, audience and authority reference. The receiver decides what it may disclose or do. A relayed quote is data; it does not become a person's ruling.

Preserve these privacy boundaries for each office, including private personal intake; direct human participation in shared rooms while agents are idle; scoped office requests; and no inherited privilege from the receiving head. Check outgoing facts against audience even when the node learned them in an earlier turn. Do not leak private queries in titles, logs, source references or search requests. A colleague who already has access must still receive a useful answer.

Actor isolation also applies to tools and credentials. A worker must not receive SSH, shared-volume or process-control access that bypasses another node's inbox. Shared hardware must isolate files, browser profiles, model context, credentials, caches and logs between principals. The protocol specifies the boundary and tests; it does not claim that an OS user alone proves isolation.

Prefer scoped credential handles whose holder performs the authorized action after a message. If a task must receive a value, bound its scope and lifetime. A disclosed secret cannot be recalled by a “return” message. Do not confuse credential lease expiry with erasure.

Artifact messages carry origin, attempt if applicable, digest, media type, size and audience. A reference grants no execution or broader read right. Large bytes can use an authorized immutable data path; that path must not provide node control. Render worker HTML as untrusted content, without the viewer's desk privileges.

## Required message sequences

These are logical messages. Transport adapters may batch frames but must preserve their meaning.

```
User request
Client → Desk inbox: thread.message.requested
Desk → Client inbox: delivery.received
Desk → Client inbox: request.accepted OR request.refused
Desk → Client inbox: thread.message.appended [event]
Desk → Client inbox: request.completed OR request.unable_to_finish

Delegated work
Desk → Worker inbox: work.requested
Worker → Desk inbox: delivery.received
Worker → Desk inbox: work.accepted OR work.refused
Worker → Desk inbox: work.progressed [events]
Desk → Worker inbox: work.cancel.requested [optional]
Worker → Desk inbox: work.cancelled OR work.completed
                    OR work.unable_to_finish

Reconnect and projection rebuild
Client → Issuer inbox: stream.subscription.requested(cursor)
Issuer → Client inbox: subscription.accepted + replayed events
  OR cursor_expired + authorized snapshot reference
Client → Issuer inbox: snapshot.requested [if needed]
Issuer → Client inbox: snapshot.provided(through_sequence)
Client → Issuer inbox: subscription.requested(after_sequence)
```

Define terminal states per request type. A cancellation may cross a completion in transit; preserve both facts and their causation, and report the actual outcome. Receipt of an acceptance after a sender timeout must not create a second job. Retry the same immutable request or reconcile its status.

Every contract needs stable errors: unauthorized, forbidden scope, unsupported version or type, invalid schema, duplicate-content conflict, overloaded, expired, stale lease, version conflict and cursor expired. Error replies state whether the request was received, accepted or may have caused effects. A generic timeout cannot answer those questions.

## Conformance and rollout

Ship one versioned schema bundle, fixtures and black-box conformance runner. Test nodes through inbox messages and observable responses only. Do not require access to private state or one internal storage model.

1. Discover a node from a bootstrap address. Reject an unverified identity and prove discovery grants no work or data authority.
2. Send a message on a healthy connection. Observe prompt durable receipt while application work is busy, without a polling tick.
3. Drop the connection after receipt but before its acknowledgment. Retry the same ID; observe one application request.
4. Restart sender and receiver independently. Recover outbound delivery and subscriptions under the advertised durability contract.
5. Deliver duplicate and out-of-order events. Rebuild the same projection through replay, and through snapshot plus replay.
6. Remove subscription permission. Stop new disclosure and reject unauthorized replay.
7. Send urgent work, cancellation and preemption. Verify explicit responses without assuming the sender controls scheduling.
8. Have two desks request a worker's final slot. Observe at most one acceptance that reserves it.
9. Expire execution rights with and without a replacement attempt. Refuse stale controlled effects; permit evidence-only reconciliation.
10. Test ambiguous external sends, action deduplication, overload, unsupported contracts and bounded retries.
11. Test access control with private canaries, metadata leakage and facts already in memory. Include a permitted colleague answer.
12. Verify credential scope, shared-host isolation and untrusted artifacts with fake secrets and test data.

First build the common client and an owner-only desk workflow: send a user message, project its thread, disconnect and resume. Then prove worker execution and one scoped office exchange. Retire older control paths only after equivalent behavior and recovery cases pass.

Watchers are actors too. They receive health events and send probe messages. A separate host can report missing responses, but cannot inspect or restart another node through a hidden control path.

## Open implementation decisions

- Choose the canonical schema repository, release owner and reference client language.
- Finish the authenticated transport binding: inbox address format, connection framing, signature profile and principal delegation proof.
- Set payload limits, receipt targets, retention windows, subscription quotas and replay budgets for the first deployment.
- Define the first complete desk application schemas, including threads, decisions and artifacts.
- Choose supported isolation profiles, model-seat billing and cost limits for shared workers.
- Define who may reconcile uncertain work and approve a fresh attempt under existing grants.

These choices must not reopen the agreed actor boundary. Transport, performance settings and internal implementation may differ while nodes remain isolated and communicate only through messages.
