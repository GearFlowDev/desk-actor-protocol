# Actor Federation Protocol — core v1 candidate

Draft: 18 December 2026. Proposed profile ID: `desk-actors/1`.

This is a technical companion to the architecture document. It proposes exact
wire choices where revision 3 leaves choices open. It is not an approved or
conformance-tested release. The published experimental implementations use other
profiles and do not pass this specification by implication.

## 1. Normative words and scope

MUST and MUST NOT are requirements. SHOULD states a recommendation whose
exception must be documented. MAY states an optional behavior. Examples do not
override requirements. No requirement exposes a node's private implementation.

The core profile covers authenticated node-to-node inbox messages, durable
receipt, immutable retries, correlation and explicit failure. Desk records,
human approvals, event replay and controlled external effects require separately
versioned profiles. An implementation MUST NOT claim those profiles from core
conformance alone.

## 2. Actors and trust

The federation has one peer type. Each agent node is an isolated actor. Worker,
desk and directory are behaviors a node can advertise. A client is the connection
engine used by a node. An office defines membership and authority.

Nodes MUST communicate with one another only by sending and receiving messages
through inboxes. This requirement applies even when two nodes share a host or
runtime. A node MUST NOT expose its internal state, methods or rules to peers.
Peers MUST NOT use shared memory, files, process controls or remote method calls
to bypass the inbox. Only the receiving actor can change its own state. Scheduling,
priority, cancellation and preemption remain local decisions. A host operator's
out-of-band lifecycle actions are outside this protocol.

The base trust profile uses explicit peer provisioning. Setup supplies the node
ID, current public key IDs, Ed25519 public keys and inbox URI of each permitted
peer. A directory response does not install trust or confer authority. Dynamic
enrollment and rotation use authority/1. Node identity persists
when an approved address or key changes.

Core requests act as the sending node only. They MUST NOT claim to be an
authenticated human or imply an office grant. A node MUST refuse an operation
that requires an authority profile it does not implement. A signature proves
possession of the node key, not authorship or approval by a person.

## 3. Proposed transport binding

An inbox URI is an absolute HTTPS URI with no fragment, query or user information.
The entire path identifies the inbox; `/inbox` is a convention, not a requirement.
The client MUST verify the TLS certificate against the URI host. It MUST NOT
follow redirects automatically. TLS authenticates the endpoint; the signed
envelope authenticates the node. Delivery in each direction uses the same binding.

Send one JSON signed envelope with POST and `Content-Type: application/json`.
The HTTP response contains one signed core receipt envelope, also JSON. A peer
application response MUST go to the sender's separately provisioned inbox. It
MUST NOT be placed in the HTTP response instead of the transport receipt.

No GET, state-read or remote administration endpoint is defined. Returning a
receipt on the request's connection is a transport optimization; the receipt
remains a message from the receiving node's inbox service.

A server MUST NOT wait for an application turn to acknowledge durable inbox
storage. A client MUST initiate delivery when a message is committed to its
outbox and a route is available. A receiver MUST notify its local consumer when
an inbox entry commits. Fixed polling thresholds MUST NOT delay healthy delivery.
This does not prescribe how soon the actor must accept or execute work.

Connection or TLS failure is not a signed protocol response. HTTP 200 alone is
not a receipt. A response with invalid JSON, wrong signature, wrong sender,
wrong recipient or wrong request digest MUST NOT release the outbox record.
Unsigned HTTP 400/401/403/413/429/503 can describe a transport rejection but
cannot establish that an authenticated application operation occurred or did not
occur. Treat lack of a valid signed receipt as an unknown delivery outcome.

## 4. Encoding and signatures

All JSON is UTF-8. A parser MUST reject duplicate object member names, invalid
UTF-8, non-finite numbers and trailing data. Do not convert peer strings to
runtime atoms or executable terms. Reject inputs exceeding limits before further
processing where possible.

The outer envelope has exactly these two string members:

```json
{"payload":"<a JSON object encoded as a string>","signature":"<base64url Ed25519 signature>"}
```

`payload` is the original, unmodified JSON text of the message object. Sign these
bytes: UTF-8 `desk-actors/1`, one zero byte, then the UTF-8 bytes of `payload`.
Use Ed25519 as specified in [RFC 8032](https://www.rfc-editor.org/rfc/rfc8032).
`signature` uses the URL-safe base64 alphabet, without `=` padding, and encodes
exactly 64 signature bytes. Do not sign a parse-and-reserialize result. Receivers
MUST verify the exact received payload bytes. Whitespace and field order can
differ between implementations but are immutable within one signed message.

The parser may inspect untrusted `from` and `key_id` to select a provisioned key.
It MUST NOT act on any payload field until signature and schema checks pass.
Keys learned only from this message or a referral are not trusted keys.

The payload digest is lowercase hexadecimal SHA-256 of those same signing bytes.
It identifies the immutable content for retries and receipts. The signature
bytes are not included in the digest; re-signing identical payload bytes with a
permitted key does not change the content digest. Because `key_id` is inside the
payload, changing it creates different content and requires a new message ID.

Maximum HTTP body: 65,536 bytes. Maximum UTF-8 payload text: 32,768 bytes.
Both limits apply. A sender MUST check the encoded envelope size, including JSON
escaping. Larger artifacts require a separately authorized immutable byte store;
they are not embedded in a larger core envelope.

## 5. Message fields

Every field below is required; nullable fields are explicitly marked. No other
top-level payload fields are permitted in this profile. Extensions belong in a
versioned `body` schema, not ad hoc top-level members.

| Field | JSON value and meaning |
| --- | --- |
| `protocol` | Exact string `desk-actors/1` |
| `id` | 32 lowercase hexadecimal characters from at least 128 random bits |
| `kind` | `request`, `reply`, `event` or `receipt` |
| `type` | Namespaced contract identifier, maximum 128 ASCII characters |
| `from` / `to` | Provisioned node IDs, maximum 256 ASCII characters each |
| `key_id` | Provisioned signing key ID, maximum 256 ASCII characters |
| `created_at` | UTC timestamp, exact `YYYY-MM-DDTHH:mm:ss.sssZ` |
| `expires_at` | Timestamp in the same format, or null |
| `priority` | `low`, `normal`, `high` or `urgent` |
| `correlation_id` | Original request ID for this exchange; null for unsolicited events and receipts |
| `causation_id` | Immediately causing message ID, or null for an original request/event |
| `body` | Object validated against the exact registered type schema |

Node IDs and key IDs use printable ASCII without whitespace. Their spelling is
case-sensitive and is not normalized. Node ID allocation is a trust-bootstrap
concern, not an HTTP hostname or public-key hash convention in this version.

For an initial request, `correlation_id` MUST equal `id`; `causation_id` MUST be
null. An application reply MUST echo that request's `correlation_id`, set
`causation_id` to the message it answers, and have a new `id`. A delegated request
starts a new exchange; the delegating actor keeps the relationship privately.
It MUST NOT present a forwarded quote as an authority grant.

For a receipt, `correlation_id` is null and `causation_id` names the envelope
being receipted. A fact caused by a message names that cause. Stream event identity
is a separate field in stream/1. It differs from the delivery ID.

`expires_at` bounds first durable receipt, not deletion of a chat record or proof
of stopped execution. If non-null, it MUST be later than `created_at`. Reject a
new message whose expiry is not later than the receiver's current UTC time.
Reject a new message created more than 30 seconds into the receiver's future.
Implementations MUST monitor clock uncertainty; this core rule does not authorize
time-critical external effects. Those need the controlled-effect profile.

## 6. Receipt and deduplication state machine

Deduplication key: `(from, id)`. The destination's durable record contains at
least the content digest and admission disposition. A duplicate comparison uses
the signed payload digest, not parsed-object equality.

Admission runs in this order:

1. Enforce frame bounds; parse the envelope and payload without duplicate keys.
2. Verify profile, recipient and signature with provisioned sender trust.
3. Look up `(from, id)`. If the digest matches, return a signed `duplicate`
   receipt. Do not enqueue again, even if this retry is now expired. If the digest
   differs, return `rejected` with `id_conflict`. Never overwrite the prior record.
4. For a new ID, enforce payload schema, timestamps, authorization and capacity.
5. Atomically commit deduplication identity and one pending inbox entry before
   returning a signed `stored` receipt. If the commit fails, do not claim storage.

A sender persists the original payload text before sending. A retry MUST preserve
that text and ID. It retains the outbound record until it receives a valid receipt
or records an explicit local terminal delivery decision. A timeout is never proof
that the receiver did not store or act on the message.

Receipt type is `delivery.receipt.v1`. Body has exactly:

```json
{"message_id":"<original ID>","payload_sha256":"<64 lowercase hex>","status":"stored","code":null,"retry_after_ms":null}
```

`status` is `stored`, `duplicate`, `rejected` or `retry`. For stored/duplicate,
`code` and `retry_after_ms` are null. For rejected, `code` is a permanent error
from section 8 and `retry_after_ms` is null. For retry, `code` is `overloaded`
or `temporarily_unavailable`; `retry_after_ms` is an integer from 1 to 300,000.
The signed receipt has sender/recipient reversed from the original message.

A receipt MUST NOT itself solicit a receipt or create an application inbox item.
It is validated and applied to local delivery state. It does not prove acceptance,
completion, absence of effects or a human decision. Duplicate receipt IDs MUST
have no second effect on delivery state. Invalid or mismatched receipts are ignored
and recorded as delivery faults without logging private content.

State transitions:

| Sender state | Input | Next state |
| --- | --- | --- |
| pending | valid stored/duplicate receipt | delivered |
| pending | valid retry receipt | pending; schedule indicated retry |
| pending | valid rejected receipt | rejected; expose error to local caller |
| pending | disconnect, invalid receipt or timeout | pending/unknown; retry immutable message |
| pending | local expiry reached without valid receipt | delivery_unknown; stop new sends and expose uncertainty |
| delivered/rejected/delivery_unknown | late valid stored receipt | retain evidence; never initiate a replacement action automatically |

On an unresponsive route, the initial retry delay is 250 ms, then doubles to a
maximum 30 seconds, with uniform random jitter from 0 through 25% of that delay.
A valid retry receipt replaces that delay for the next attempt. This policy
applies only after failure. It MUST NOT delay a newly queued message on a known
healthy route. Resource exhaustion must be explicit; silent local dropping is forbidden.

Retain deduplication records at least until `expires_at` for bounded messages.
After removal, the expiry check prevents a stale retry from being admitted anew.
For a message with null expiry, retain its identity for the life of the node
identity. A deployment MAY refuse unbounded messages before receipt if it cannot
provide that storage contract. It MUST NOT accept and then silently shorten it.
An actor may compact processed content while retaining the required digest record.

The storage boundary covers process and host restart under the advertised storage
failure model. It does not imply survival of destroyed storage. On loss of
deduplication state, an operator MUST recover it or provision a new node identity;
silently reusing an identity with forgotten accepted messages is nonconforming.

## 7. Dispatch and application outcomes

After admission, the receiver owns scheduling. No global message order is promised.
Priority is an authenticated sender hint, not an ordering guarantee. Local fairness
and admission policy MAY override it. A receiver MUST NOT represent a transport
receipt as acceptance of application work.

Processing MUST prevent duplicate logical application transitions under retries.
An implementation can commit private state, its processed marker and outbound
facts atomically, or use an equivalent recoverable journal. It need not expose
that storage model or use event sourcing internally. Arbitrary outside effects
need their own action-idempotency and reconciliation contract.

Each application contract MUST define its permitted input kinds, authorization,
acceptance commitment, intermediate facts, terminal outcomes and concurrency
rules. An unsupported request type is durably receipted then answered with
`request.refused.v1`; it is not silently ignored. The refusal has body
`{"code":"unsupported_type","details":{}}`, original correlation and new ID.
A malformed payload that cannot be safely correlated is rejected at admission.

Unknown or unsolicited replies/events MAY be durably received, then quarantined
locally. They MUST NOT advance a pending request unless sender identity, type,
correlation and the contract's transition permit it. A terminal outcome MUST NOT
regress to accepted because delivery reordered facts. Conflicting terminal
outcomes are recorded as a contract fault and exposed as uncertainty.

## 8. Core errors

| Code | Disposition | Meaning |
| --- | --- | --- |
| `invalid_envelope` | reject | Required syntax or bounds failed |
| `unauthenticated` | reject | No trusted identity proof; a signed response is not required |
| `wrong_recipient` | reject | `to` does not name this node |
| `unsupported_protocol` | reject | This profile is not supported |
| `invalid_schema` | reject | Registered envelope/body constraints failed |
| `forbidden` | reject | Identified sender lacks the requested admission scope |
| `expired` | reject | New delivery is past its signed expiry |
| `clock_skew` | reject | Creation time exceeds allowed future offset |
| `id_conflict` | reject | Existing sender/ID has different signed content |
| `overloaded` | retry | Bounded inbox cannot accept another entry now |
| `temporarily_unavailable` | retry | Storage or service cannot currently commit receipt |
| `unsupported_type` | application refusal | Message was stored; behavior is unsupported |

Do not include private state, credentials or a private resource's existence in an
error. Detailed diagnostics belong in permitted local records. An authentication
failure may be closed without a signed rejection to avoid exposing identity data.

## 9. Proposed hello contract

`protocol.hello.v1` is a request with body `{"profiles":["core/1"],"max_wire_bytes":65536}`.
The profile array is unique strings, from 1 through 32 entries, each at most 128
ASCII characters. `max_wire_bytes` is an integer from 1,024 through 65,536.
The response is `protocol.hello.completed.v1`, with the same body shape and the
receiver's supported profiles and receive limit. Every node claiming core/1 MUST
support this exchange. The effective send bound is the lower receive bound; the
fixed profile maxima remain upper bounds. Authentication precedes negotiation.

Hello advertises contracts; it does not grant access or change the wire version.
A later incompatible protocol uses another `protocol` value. Do not downgrade
security or retry with a different signature profile merely because a hello fails.

## 10. Validation

Use the supplied schemas and signed vectors. A valid signed receipt uses HTTP
200 for every disposition. Set receipt priority to normal and expiry to null.
Both causation_id and message_id MUST match the original ID. A sender MUST
verify the destination signature and digest even for a negative disposition.
When an authenticated rejection cannot be constructed safely, close the
connection or return a transport error. Never acknowledge an uncertain commit.
If an expired ID was compacted, expired cannot prove the absence of earlier
effects. Preserve that uncertainty after any ambiguous earlier transmission.

No current reference implementation conforms to this candidate. The Elixir
experiment uses TCP and another envelope; the Python experiment uses HTTP/HMAC.
Both establish useful actor behavior and recovery evidence, but not wire
compatibility or the proposed core's complete delivery guarantees.
