# Actor Federation Protocol (AFP) · v1 candidate

**Implementation draft · 18 December 2026 · edition 0.1**

AFP defines how autonomous agent nodes participate in a distributed system. Each node is an isolated actor with a stable identity. All communication between actors consists of messages sent to and received through inboxes. This rule applies to discovery, trust, delegation, work requests, receipts and published events.

The receiver alone decides how to act. A client library provides the same connection and recovery services to a phone, a desk or a worker. The v1 wire identifier remains `desk-actors/1`. In hello, a node lists the core profile as `core/1`. A node can participate without implementing the desk profile.

Start with a client that sends a message to a thread and reconstructs its view after disconnection. It needs no executor. For example, when the client sees position 43 after 41, it retains 43, asks for the missing range and commits 42 before 43. A receipt for a post cannot fill that gap.

## Implementation map

| Read in order | What to implement |
| --- | --- |
| [Core](core-v1-draft.md) | Signed bytes, inbox admission, authenticated receipts, exact retries and negotiation |
| [Client and routing](client-v1.md) | Exchange matching, discovery, delegation, interoffice requests and optional relay |
| [Authority](authority-v1.md) | Enrollment, keys, grants, principal proof and revocation |
| [Desk and streams](desk-stream-v1.md) | Rooms, history, messages, decisions, membership, artifacts, live delivery and recovery |
| [Worker and effects](worker-v1.md) | Commitments, cancellation races, fencing and uncertain outcomes |
| [Message registry](registry.md) | Request and reply pairs, events and exact body fields |
| [Conformance cases](release-requirements.md) | Observable results, examples and claim boundaries |

Use [core.schema.json](core.schema.json) and [profiles.schema.json](profiles.schema.json) with [signed core vectors](core-vectors.json) and [application examples](examples.json). Schemas govern shape. The text governs semantics, cross-field constraints and ordering. Both apply. A contradiction is a draft defect. Do not silently substitute an experimental implementation.

## Capability claims

Every node implements core/1. A client implements the initiating and receiving sides of the exchanges it uses. Hello advertises **served** profiles only. All nodes understand operation.refused and identity.probe. An authority/1 provider serves identity, principal and grant exchanges, possibly through separately provisioned verifier and authority endpoints. A directory/1 provider serves introduction and lookup. Office authorities serve office pairing and exchange under directory/1. A stream/1 issuer serves replay, subscriptions and snapshots. A desk/1 provider serves desk records and stream/1. A worker/1 provider serves job requests and stream/1. An effect/1 gate serves leases and actions. All privileged providers use authority/1. A node can combine roles and keep separate office scopes. relay/1 is optional. A full desk client consumes the desk, authority, directory and stream contracts and can request worker behavior independently.

The actor boundary and sender priority semantics come from [architecture revision 3](../inspiration.md). This edition proposes the precise transport, trust, timing and application choices for review. It supersedes illustrative names and envelope examples for implementers targeting this candidate. A changed required shape or incompatible meaning needs a new type or profile version. A changed signing domain requires a new protocol identifier.

## Reference material

The [Elixir prototype](../../experiments/actor_protocol_elixir/README.md) and [Python prototype](../../experiments/actor_protocol/README.md) demonstrate peer execution and recovery. Their wire formats differ from each other and this candidate. No implementation has demonstrated v1 interoperability. This draft grants no new publication license.
