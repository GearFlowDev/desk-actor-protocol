# Actor Federation Protocol (AFP)

The Actor Federation Protocol defines how autonomous agent nodes in a distributed system discover one another, establish trust and coordinate work. **Each node is an isolated actor. Nodes communicate only by sending and receiving messages through their inboxes.**

For example, one node can request urgent work from another. A receipt confirms that the message arrived. The receiving actor decides whether to accept the work or interrupt another task. It reports its decision and publishes progress through messages. Its state, methods and rules stay private.

Desks, workers and directories are examples of behaviors that an actor can offer. A single node can offer several behaviors under one identity.

**Status** — The [v1 candidate specification](docs/actor-protocol/README.md) is an implementation draft. The two reference clusters demonstrate parts of the design. They use different experimental wire formats and cannot communicate with each other or a v1 client.

## Two ways to host an actor

Both approaches follow the actor model. They differ in how the runtime manages the lifetime of a running instance.

- **Classic actors**, as in [Erlang and OTP](https://www.erlang.org/doc/system/ref_man_processes.html), run as processes with mailboxes. An application or supervisor starts a process and manages its lifetime. If the process restarts, the node routes incoming messages to the replacement under the same federation identity.
- **Virtual actors**, as in [Microsoft Orleans](https://learn.microsoft.com/en-us/dotnet/orleans/overview), have a logical identity that persists while no instance is running. The runtime can activate an instance on demand and deactivate it when idle. An Orleans adapter can use a grain key to locate the actor that handles an incoming message.

Consider a work request addressed to an idle node. A classic implementation might deliver it to a waiting process. A virtual implementation might activate a grain to handle it. In both cases the sender addresses the same inbox and receives a receipt only after durable storage. Process IDs, grain references and methods stay private. The sender never needs to know which runtime the receiving node uses.

## Read the protocol

- [Inspiration](docs/inspiration.md) preserves the original design discussion and its illustrative message sequences.
- [Core delivery](docs/actor-protocol/core-v1-draft.md) defines signed envelopes, receipts, retries and duplicate handling.
- [Message registry](docs/actor-protocol/registry.md) lists the application exchanges. Use the [core schema](docs/actor-protocol/core.schema.json) and [profile schemas](docs/actor-protocol/profiles.schema.json) together.
- [Signed vectors](docs/actor-protocol/core-vectors.json), [example messages](docs/actor-protocol/examples.json) and [conformance cases](docs/actor-protocol/release-requirements.md) describe the expected behavior. The published signing seeds are test fixtures only.

## Run the reference clusters

Each cluster starts a directory, a client-only desk, a desk that can execute tasks and a worker on loopback. They use temporary storage and require no external services. Run each example from the repository root.

### [Elixir and OTP](experiments/actor_protocol_elixir/README.md)

Requires Elixir 1.19 and OTP 28. The demo sends tasks between processes and restarts a worker after it accepts work.

```sh
cd experiments/actor_protocol_elixir
mix test --warnings-as-errors
mix run demo.exs
```

### [Python](experiments/actor_protocol/README.md)

Requires Python 3.10 or later. The tests exercise HTTP inboxes, SQLite persistence and recovery.

```sh
cd experiments/actor_protocol
python3 -m unittest -v test_cluster
```

Both clusters are local experiments. Keep them on loopback and use synthetic data. Neither implements the complete authority, replay or controlled-effect contracts.
