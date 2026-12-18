# Actor Federation Protocol — core v1 candidate

Draft: 18 December 2026. Wire protocol identifier and signing domain:
`desk-actors/1`. Profile ID in hello: `core/1`.

These two names are not interchangeable. `desk-actors/1` is the exact value of
the `protocol` field and the prefix of the signed bytes. `core/1` is the name
that a node lists in hello for the behavior in this document. A node MUST NOT
list `desk-actors/1` as a profile.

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

Each key ID belongs to exactly one node ID. A receiver MUST select the key by
the pair (`from`, `key_id`). It MUST NOT verify a message from one node with a
key that is provisioned for another node.

Each provisioned key has one local state: active, retiring or revoked. The
receiver reads that state from its own durable trust store at admission.

| Key state | Signature check (step 2) | What admission accepts |
| --- | --- | --- |
| active | passes | Any message from its node |
| retiring, before its receive deadline | passes | Only a duplicate of a recorded message (step 3). A new ID gets `key_retired` (step 4) |
| retiring after its deadline, revoked or unknown | fails | Nothing. The answer is a transport rejection |

A core-only node changes key state only through local setup. A node that
implements authority/1 MUST apply a key rotation or revocation from its pinned
authority in the same commit that records the authority's message, and before
it admits any later envelope. It MUST process these trust messages ahead of
other inbox entries. A deployment that needs remote revocation MUST use
authority/1.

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
Treat lack of a valid signed receipt as an unknown delivery outcome.

A receiver can sign a receipt only after admission steps 1 and 2 pass (section
6): the envelope parses, `to` names this node and the signature verifies. Before
that point the receiver holds no trusted message ID and no trusted sender. A
node MUST NOT sign a receipt as a node ID that it does not hold, and MUST NOT
sign a receipt for an envelope that failed step 1 or 2. It closes the connection
or returns one of these unsigned transport rejections:

| HTTP status | Core code | Cause |
| --- | --- | --- |
| 400 | `invalid_envelope`, `unsupported_protocol` | The envelope or payload does not parse, or names another protocol |
| 401 | `unauthenticated` | No usable key for (`from`, `key_id`), or the signature does not verify |
| 413 | `too_large` | The body or payload exceeds a size limit |
| 421 | `wrong_recipient` | `to` does not name this node |
| 429 | `rate_limited` | A limit that applies before authentication |
| 503 | `temporarily_unavailable` | The service cannot read the request or sign an answer |

The response body is empty or the JSON object `{"error":"<code>"}`. It is an
untrusted hint. A transport rejection cannot establish that an authenticated
application operation occurred or did not occur, and it never releases an
outbox record.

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

The parser may inspect untrusted `from`, `to` and `key_id` to check the
recipient and select a provisioned key. After the signature verifies, the
duplicate lookup reads only `from` and `id`. The receiver MUST NOT act on any
other payload field of a new message until its schema checks pass.
Keys learned only from this message or a referral are not trusted keys.

A sender MUST write every integer without a fraction or an exponent: `65536`,
never `65536.0` or `6.5536e4`. A receiver MAY reject another spelling as
`invalid_schema`.

The payload digest is lowercase hexadecimal SHA-256 of those same signing bytes.
It identifies the immutable content for retries and receipts. The signature
bytes are not included in the digest; re-signing identical payload bytes with a
permitted key does not change the content digest. Because `key_id` is inside the
payload, changing it creates different content and requires a new message ID.

Maximum HTTP body: 65,536 bytes. Maximum UTF-8 payload text: 32,768 bytes.
Both limits apply, and both count bytes. The `maxLength` in core.schema.json
counts characters, so it is only an outer bound: enforce the byte limits
outside the schema, before parsing. A sender MUST check the encoded envelope
size, including JSON escaping. Larger artifacts require a separately authorized immutable byte store;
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
| `created_at` | UTC timestamp, exact `YYYY-MM-DDTHH:mm:ss.sssZ`. It MUST be a real calendar time, with seconds from 00 through 59 |
| `expires_at` | Timestamp in the same format, or null |
| `priority` | `low`, `normal`, `high` or `urgent` |
| `correlation_id` | Original request ID for this exchange; null for unsolicited events and receipts |
| `causation_id` | Immediately causing message ID, or null for an original request/event |
| `body` | Object. When the receiver supports `type`, the body MUST pass the exact registered schema of that type. The body of an unsupported type is not validated (section 6, step 4) |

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
   On failure return a transport rejection (section 3).
2. Verify the protocol, the recipient and the signature with the provisioned
   key state of (`from`, `key_id`) (section 2). A key that is active, or
   retiring before its deadline, can pass. On failure return a transport
   rejection. Only after this step can the receiver sign a receipt.
3. Look up `(from, id)`. If the digest matches, return a signed `duplicate`
   receipt. Do not enqueue again, even if this retry is now expired. If the digest
   differs, return `rejected` with `id_conflict`. Never overwrite the prior record.
4. For a new ID:
   - If the signing key is retiring, return `rejected` with `key_retired`.
   - Enforce the core message schema and the timestamps. If the receiver
     does not admit a null expiry, return `rejected` with `expiry_required`.
   - If the receiver supports `type`, enforce the registered body schema of
     that type. If it does not support `type`, do not validate the body: the
     message passes this step on the core message schema alone, and section 7
     decides its outcome.
   - Enforce admission scope, then capacity (section 11).
5. Atomically commit deduplication identity and one pending inbox entry before
   returning a signed `stored` receipt. If the commit fails, do not claim storage.

A rejected message leaves no deduplication record. The receiver judges a later
envelope with that ID as new. A valid `rejected` receipt ends delivery of that
envelope: the sender MUST NOT send the same envelope again. `key_retired` shows
that the receiver holds no record of that ID. Unless the message has expired,
the sender can then send the same body as a new message, with a new ID and its
current key. This is not a blind repeat after a lost reply, because the signed
rejection is evidence. A request that carries an attestation needs a new
attestation for the new ID, because the attested intent names the message ID.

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
that section 8 marks as a signed receipt, and `retry_after_ms` is null. For retry, `code` is `overloaded`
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
identity. A deployment MAY refuse unbounded messages with `expiry_required` if it
cannot provide that storage contract. It MUST NOT accept and then silently shorten it.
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

`request.refused.v1` has two codes only: `unsupported_type`, and
`processing_failed` for a request that the receiver quarantined (section 11.4).
When a receiver supports a profile request and refuses it for any other reason,
it uses that profile's refusal, `operation.refused.v1`.

Unknown or unsolicited replies/events MAY be durably received, then quarantined
locally. They MUST NOT advance a pending request unless sender identity, type,
correlation and the contract's transition permit it. A terminal outcome MUST NOT
regress to accepted because delivery reordered facts. Conflicting terminal
outcomes are recorded as a contract fault and exposed as uncertainty.

## 8. Core errors

The Response column says how the code reaches the sender. A transport code
travels only in an unsigned transport rejection (section 3) and never in a
signed receipt. A receipt code travels only in a signed receipt.

| Code | Disposition | Response | Meaning |
| --- | --- | --- | --- |
| `invalid_envelope` | reject | transport | Required syntax or nesting bounds failed |
| `unsupported_protocol` | reject | transport | `protocol` is not `desk-actors/1` |
| `unauthenticated` | reject | transport | No usable key, or the signature does not verify |
| `wrong_recipient` | reject | transport | `to` does not name this node |
| `too_large` | reject | transport | The body or payload exceeds a size limit |
| `rate_limited` | retry | transport | A limit before authentication applies |
| `invalid_schema` | reject | signed receipt | The core message schema failed, or the body of a supported type failed its schema |
| `forbidden` | reject | signed receipt | Identified sender lacks the requested admission scope |
| `expired` | reject | signed receipt | New delivery is past its signed expiry |
| `clock_skew` | reject | signed receipt | Creation time exceeds allowed future offset |
| `id_conflict` | reject | signed receipt | Existing sender/ID has different signed content |
| `key_retired` | reject | signed receipt | A retiring key signed a message that the receiver has not recorded |
| `expiry_required` | reject | signed receipt | The receiver does not admit a message with null expiry |
| `overloaded` | retry | signed receipt | Bounded inbox cannot accept another entry now |
| `temporarily_unavailable` | retry | signed receipt, or transport when the node cannot sign | Storage or service cannot currently commit receipt |
| `unsupported_type` | application refusal | `request.refused.v1` | Message was stored; behavior is unsupported |
| `processing_failed` | application refusal | `request.refused.v1` | Message was stored; the receiver quarantined it after repeated failure |

Do not include private state, credentials or a private resource's existence in an
error. Detailed diagnostics belong in permitted local records. A transport
rejection carries no node signature, so it exposes no identity data.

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

## 11. Self-protection

A node protects itself with local limits. Every limit in this section gives the
sender an explicit answer. A node MUST NOT drop a message silently. It MUST NOT
evict or overwrite a stored inbox entry to make room for another.

### 11.1 Inbox full

- The inbox has a fixed bound in entries and in bytes. Each provisioned sender
  has a share that is smaller than the whole inbox, so one sender cannot fill it.
- An entry counts against both bounds from its commit until it is processed.
  A quarantined entry (section 11.4) keeps its count until a local operator
  clears it. The digest record that stays for deduplication does not count.
- When the inbox or the sender's share is full, answer a new ID with a signed
  `retry` receipt, code `overloaded` and a `retry_after_ms`. Store nothing.
- The duplicate lookup (step 3) runs before the capacity check. A retry of a
  stored message gets `duplicate` even when the inbox is full.
- Keep capacity that new requests cannot use. Keep it for a reply or event that
  matches a pending exchange of this node, and for trust messages from the
  pinned authority. A receipt never uses inbox capacity.
- A receiver that cannot keep a deduplication record for the life of its
  identity answers a message with null expiry with `rejected` and
  `expiry_required`.
- Limit traffic that is not yet authenticated by connection and by source
  address, before signature verification. Answer with HTTP 429 or close.

A sender that receives `retry` keeps the record pending and waits at least
`retry_after_ms`. A `retry` receipt is not a route failure. A sender whose own
outbox is full MUST refuse a new local submission visibly.

### 11.2 Message too large

- When a request declares its length, check that length before reading the
  body. Refuse a declared length above the receive limit with HTTP 413 and
  close the connection. A request can omit the length, as a chunked request
  does. In every case stop reading at the receive limit, answer with HTTP
  413 and close the connection.
- Apply a read deadline of 10 seconds or less to each request. A body that is
  slow, or shorter than its declared length, MUST NOT hold a connection beyond
  that deadline.
- The receive limit is the `max_wire_bytes` that the node sends in hello. The
  payload limit is 32,768 bytes. The maximum nesting depth of the decoded
  payload is 32. A payload above the payload limit gets HTTP 413. A payload
  above the depth limit gets HTTP 400.
- A message that fails a size or depth limit changes no state. It leaves no
  deduplication record and gets no signed receipt.
- A sender checks the encoded envelope against the lower of its own bound and
  the peer's bound before it commits the message to its outbox. It refuses an
  oversized message to its local caller. An oversized message never enters the
  outbox.
- When a reply cannot fit, the replier sends a refusal that fits. Larger
  content goes through a separately authorized byte store (section 4).
- An unsigned 413 is a hint. The sender sends hello again to read the peer's
  current bound. If the envelope exceeds that bound, the sender stops, records
  a local terminal delivery decision and exposes the failure. If it does not,
  the sender treats the response as a route failure.

### 11.3 Duplicate messages

- One `(from, id)` creates at most one inbox entry for the life of its
  deduplication record (section 6). The receiver compares digests of the signed
  bytes.
- A `duplicate` answer uses no inbox capacity and starts no application turn.
  A receiver MAY keep the signed receipt of a recorded message and return the
  same bytes again.
- The same content under a new ID is a new message to the core. Each
  application contract MUST carry its own stable key for a logical action, such
  as a job, post or action ID, so that a request sent twice under two message
  IDs causes one logical transition.
- A receiver MAY limit the rate of requests from one sender before it reads
  them. Above that limit it answers with HTTP 429. Once it has verified a
  duplicate, it answers `duplicate`.
- A reply that its contract does not permit after the terminal reply is
  recorded and quarantined. It cannot change the outcome (section 7). A
  contract with a registered sequence of several replies, such as
  worker/1, processes each reply that the sequence permits.
- A receipt that arrives again has no second effect on delivery state. A
  receipt changes only the outbox record that it names, so it needs no
  deduplication record of its own.

### 11.4 Inbox poisoning

A poisoned entry is a stored message that makes local processing fail on every
attempt, or whose content tries to steer the receiving actor.

- Only a supported type whose body passed its schema reaches a handler. A
  handler MUST treat every value in the body as untrusted input.
- Record an attempt durably before each processing attempt. A crash during
  processing then counts as a failed attempt after restart.
- The number of attempts is bounded. The default bound is 3. After the last
  failed attempt, quarantine the entry. A quarantined entry keeps its
  deduplication record and its content for local inspection. The node does not
  process it again without a local operator action.
- One failing entry MUST NOT stop or delay the processing of other entries.
  This also applies after a restart.
- For a quarantined request, send exactly one refusal on the original
  exchange. A core request gets `request.refused.v1` with body
  `{"code":"processing_failed","details":{}}`. A profile request gets
  `operation.refused.v1` with code `unavailable`. Never answer a quarantined
  reply, event or receipt.
- If a failed attempt could have started an outside effect, report unknown
  effects under the profile's rules. Never report that nothing happened.
- Quarantine is bounded, because each quarantined entry keeps its count
  against the sender's share (section 11.1). When that share is full, new
  IDs from that sender get `retry` with `overloaded` until a local operator
  clears the quarantine. The condition is temporary, so the answer is never
  `rejected`.
- Message content is data. Text in a body carries only the authority of its
  authenticated sender. It never changes local rules. An agent MUST NOT treat
  text in a body as an instruction from its own operator or principal.
- A malformed or hostile response to a delivery MUST NOT stop the sender's
  delivery of other messages or to other routes.
