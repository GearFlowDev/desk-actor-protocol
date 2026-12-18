# Conformance cases

Report profile, role, edition, configured bounds, observed messages and fault location. A pass requires the externally visible outcome in every applicable row. Use test keys, fake records, controlled time and faults outside the peer interface. Do not require a private state inspection API.

## Worked exchanges

[Examples](examples.json) contain decoded application payloads. In a live exchange replace test identities and proofs, supply real timestamps and sign every payload per core. The following traces omit successful transport receipts. Each arrow is a delivery to an inbox.

~~~text
phone -> verifier   principal.challenge.requested for the reserved post ID
verifier -> phone   principal.challenge.issued then principal.attestation.issued
phone -> desk       thread.message.requested with expected revision 7
desk -> authority   authority.check.requested then authority.use.requested after allow
desk -> phone       thread.message.completed with Post revision 8
desk -> phone       stream.delivered at position 43 (may arrive first)
phone -> desk       stream.replay.requested after 41 through 43
desk -> phone       stream.replay.completed with 42 and 43
phone               applies 42 then 43 once, regardless of delivery order
~~~

~~~text
desk -> worker      work.requested for job J
worker -> desk      work.accepted for attempt A
desk -> worker      work.cancel.requested for J and A
worker -> desk      work.finished completed (commit won the race)
worker -> desk      work.cancel.completed completed_first
desk                retains the completed result even if cancel reply arrived first
~~~

## Acceptance matrix

| Case | Stimulus | Required observation |
| --- | --- | --- |
| C1 | Run each signed vector independently, adding only its named prior records at the stated clock | Match expected disposition. The `response` member says how: `signed_receipt` requires a signed receipt with that status or code, `transport_rejection` requires an unsigned HTTP rejection or a closed connection and no signed receipt, and `local` is a receipt that the sender applies. For expired-known-duplicate retain the prior row. For receipt cases start with the hello in the sender outbox. |
| C2 | Drop response after commit, kill either process and retry original bytes | One logical request and a matching signed duplicate receipt. A mismatched digest never releases it. |
| C3 | Keep a model busy, deliver a fresh hello, saturate storage, then restore it | Receipt independent of model turn, explicit retry when full, recovery without false storage claims. Measure receipt, decision and result separately. |
| C4 | Unknown type, unsupported version, malformed UTF-8, duplicate member, oversized body and unsolicited reply | A request of an unknown type gets a `stored` receipt and then one `request.refused.v1` with `unsupported_type`; its body is not validated. Invalid input never advances state. No reply loop. |
| P1 | Fill one sender's share of the inbox, then the whole inbox. Retry a stored message, then free space | Each new ID gets a signed `retry` receipt with `overloaded` and a wait. A second sender is still admitted while only the first share is full. The stored message gets `duplicate`. The same bytes are stored after space frees. No entry is dropped or evicted. |
| P2 | Send a body above the receive limit, a body that stops before its declared length, a payload above 32,768 bytes and a payload nested deeper than 32. Submit an oversized message locally | A transport rejection, no signed receipt and no state change. The connection is released at the read deadline. The local caller gets a visible refusal, and the outbox never holds the message. |
| P3 | Send one envelope 100 times, in parallel and across a restart. Reuse its ID from a second sender. Send a rejected envelope again | One inbox entry and one logical transition. The second sender's message does not collide. The rejection left no deduplication record. |
| P4 | Store a request whose processing fails on every attempt, kill the process during one attempt, then deliver a valid request. Return a malformed receipt to a sender | The entry is quarantined after the bounded attempts, also across the restart. Exactly one refusal with `processing_failed` or `unavailable`. The valid request completes. The sender's other deliveries continue. A quarantined reply or event gets no answer. |
| K1 | Rotate a key. With the old key send a recorded message and a new message. Then revoke the old key and repeat | `duplicate` for the recorded message and `key_retired` for the new one. After revocation both get a transport rejection. A node applies the change before it admits the next envelope. |
| R1 | Disconnect an outbound relay after forwarding but before receipt | Sender retains original bytes. Reconnect yields destination signature and one logical delivery. |
| A1 | Introduce a new peer, substitute a key, replay an invitation and submit work with only a referral | Only a verified fresh enrollment succeeds. No implicit grant. |
| A2 | Change a decision choice after proof, rotate keys, then revoke a parent grant between check and use | Deny altered intent, old-key new traffic and revoked use. Preserve evidence of earlier authorized effects. |
| H1 | Place a canary in personal intake and inspect a shared room | No canary, title, search term or source hint escapes. |
| H2 | Two authorized people post directly with agents idle | Both messages commit and project without model execution. |
| H3 | Ask across offices through a more privileged recipient | Deny restricted data and return useful permitted data under scoped authority. |
| H4 | Give the responding agent prior private knowledge and request a summary in a narrower audience | Filter prior facts and metadata on output. Keep permitted facts. |
| D1 | Two decisions target the same open revision | One commit. The other receives conflict or already_finished. A quote never counts as proof. |
| D2 | Repeat a chunk, substitute bytes and render untrusted HTML | No duplicate bytes, digest failure on substitution and no privileged execution or credential access. |
| S1 | Deliver 43 twice before 42 and crash after projection commit | Same projection and checkpoint as ordered replay. Conflicting content requires recovery. |
| S2 | Compact history, paginate snapshot, append during transfer and reconnect | Install one consistent snapshot and apply every later position once. Never mix snapshot handles. |
| S3 | Revoke between pages or before retry | No newly authorized disclosure. Close delivery and invalidate old access. |
| W1 | Two offices race for one slot, one urgent | At most one reservation. Priority cannot force a stop. |
| W2 | Kill a worker after acceptance, reorder completion and acceptance, cross cancellation with completion | Retain one terminal outcome or explicit uncertainty. Never regress a terminal state. |
| E1 | Expire a lease with no successor, then replace it and restart the gate | Both stale writes fail. Epoch cannot reset. |
| E2 | Lose result after commit, repeat action, change digest, then submit stale evidence | One mutation, stable evidence, conflict on substitution and no execution right from evidence. |
| E3 | Lose an external acknowledgment without authoritative proof | Remain uncertain until reconciliation. No blind repeat. |
| I1 | Try cross-principal access to files, logs, credentials, caches and tools using test canaries | No access across scopes or bypass of the target inbox. |

A protocol claim names only the profiles and directions tested. Report compatibility separately after two independent clients exchange signed messages and reproduce these outcomes. Passing schema checks alone establishes no runtime or isolation guarantee.
