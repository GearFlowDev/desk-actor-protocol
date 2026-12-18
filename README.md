# Desk Actor Protocol

An inbox protocol for independent nodes. A client can ask another node to do work, receive a durable receipt and follow the outcome through published events. The receiving node decides whether to accept. Its state and scheduling rules stay private.

**Status** — The [v1 candidate specification](docs/actor-protocol/README.md) is an implementation draft. The two reference clusters demonstrate parts of the design. They use different experimental wire formats and cannot communicate with each other or a v1 client.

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
