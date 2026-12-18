# Identity and authority profile 1

Profile ID: `authority/1`. Normative candidate; inherits core/1. All operations
are inbox messages. MUST, MUST NOT, SHOULD and MAY have the meanings in the core.
The local policy for granting permission remains private to the receiving actor.

## Identities and enrollment

An office has an opaque, stable office ID and a provisioned authority-node ID.
A principal is a person, agent or service with an opaque stable principal ID.
Neither a node key nor office membership alone proves a principal's action.
Bootstrap must pin office/authority identity and public keys through a trusted
setup channel. A referral is not a trusted setup channel.

`identity.enrollment.requested.v1` sends a proposed node ID, public key, key ID,
inbox URI, profile IDs, principal ID and an invitation reference to the authority.
The authority responds with `identity.challenge.issued.v1`, containing a random
32-byte base64url challenge, enrollment ID and expiry no more than five minutes
away. The proposed node returns `identity.challenge.answered.v1`, signed by its
proposed key, with that enrollment ID and challenge. The authority verifies
proof of key possession and local invitation policy before emitting
`identity.enrollment.completed.v1`. Before enrollment, the invitation permits
only these challenge messages, subject to rate and size limits.

Enrollment completion names the node, approved public key, key ID, address,
principal association and office. It does not grant an application capability.
Reject expired/reused invitations, challenge mismatch, changed proposal or an
unapproved principal association. Admission of a proposed key is restricted to
this enrollment exchange; it does not enter the general peer trust store early.

Node key rotation uses `identity.rotation.requested.v1`, signed with the current
key, carrying the replacement public key and a proof signed by that replacement
key over the same rotation intent. The authority approves or refuses it. A signed
`identity.rotation.completed.v1` names the old and new key IDs, node ID, effective
time and old-key receive deadline. From the effective time the old key is
retiring (core section 2). Until the deadline a receiver admits an old-key
envelope only as a duplicate of a message that it already recorded. A receiver
cannot trust `created_at` to tell an old retry from a new message, so it answers
every other old-key envelope with `key_retired`. The sender then signs that body
as a new message with the new key, and gets a new attestation when the request
carries one. If a key is compromised, the authority
revokes it immediately. A revoked key verifies nothing, and retries signed only
with that key cease.

`identity.rotation.completed.v1` is the reply to the rotating node only. The
authority tells every other enrolled node that holds the old key with the
event `identity.rotated.v1`, which has the same body. It tells them of a
revocation with `authority.revoked.v1`. A node accepts both events only from
its pinned authority. It applies each one to its trust store in the same
commit that records the message, before it admits any later envelope (core
section 2). The authority retries each event until it has a valid receipt. A node that the authority cannot reach keeps its old trust store.
That node can still give a `stored` receipt to an old-key message. The online
check limits the damage only in part: a revoked grant, session or membership
fails every later check and use at the authority, but a check does not name the
signing key, so a key revocation alone does not fail it. When a key is
compromised, the authority MUST revoke the node's membership together with the
key, and restore membership only after the node has a new key. Unknown work outcomes remain uncertain; changing keys
does not authorize a new action attempt. Loss of the old key requires a fresh
trusted setup procedure, not a directory update.

Address changes use `identity.address.requested.v1`, signed by the current node
key. The authority challenges the new inbox and publishes a monotonic identity
revision only after a valid reply. A receiver accepts changes only from the pinned
authority and only if the identity revision increases. Old routes may forward
encrypted transport but may not rewrite signed messages or establish new trust.

## Human and agent proof

A privileged application request has exactly `context` and `params` in its body.
`context` names office ID, principal ID, grant IDs and an attestation ID. The
profile schema of the operation defines `params`. Reserve the core message ID
before requesting an attestation.

An action intent is this object: `message_id`, `type`, `to`, `office_id`,
`principal_id`, and `params`. Its digest is lowercase SHA-256 of the UTF-8 JSON
Canonicalization Scheme serialization defined by
[RFC 8785](https://www.rfc-editor.org/rfc/rfc8785). Intent numbers must be integers
within ±9,007,199,254,740,991; decimals use strings with a declared unit. Duplicate
keys and non-finite values are forbidden before canonicalization.

The principal verifier is a trusted node provisioned by the office. It authenticates
the principal using an independently configured login or signing method; that
adapter is not inferred from a requesting node's assertion. Its public contract is:

1. `principal.challenge.requested.v1`: principal ID, client-node ID, office ID,
   intent digest and requested proof level (`session` or `action`).
2. `principal.challenge.issued.v1`: challenge ID, nonce, approved verification URI,
   expiry, principal ID and bound intent digest. The URI must use the pinned
   verifier origin. The client must not follow arbitrary peer login links.
3. The principal completes the configured login/approval at that verifier.
   Credentials and login proof do not enter application messages or peer logs.
4. The verifier sends `principal.attestation.issued.v1` to the client inbox: opaque
   attestation ID, issuer, principal ID, office ID, client-node ID, intent digest,
   proof level, issued time, expiry and session revision.

Attestations are signed core messages and are retained at the verifier. Handles
alone are not bearer authority: validation binds client node, principal, exact
intent, office and current session revision. `session` proves an authenticated
session authorized the intent; `action` additionally proves the verifier presented
the exact action and received a fresh affirmative action. Decisions, permission
changes, enrollment approval, new spending approval and credential disclosure
require action proof. A quote or relayed chat message is never action proof.
How a verifier authenticates a human can differ; the issuer's attestation contract
and trust are the interoperability boundary. An implementation without a real
verifier must refuse such actions, not substitute a node signature.

Attestation expiry is at most five minutes. A verifier must not attest a broader
intent than was authenticated. A client must display the office, resource,
operation, material parameters and digest-bound content before an action proof.
If any parameter changes, obtain another attestation for a new request ID.

## Proof for continuing and unattended work

Every marked request needs its own attestation, because the intent names the
message ID. That rule does not require a person for every request. Only the
operations that the previous section lists need `action` proof. Every other
marked request needs `session` proof, and a node gets `session` proof without a
new human step:

1. The node sends `principal.challenge.requested.v1` with level `session`,
   the intent of the request that it will send, and in `grant_ids` the grants
   that it will list in the request context. A person's client can send an
   empty list here.
2. The verifier authenticates the node by its pinned key. It then accepts one
   of two bases. For a person's client, the basis is that person's current
   login session at the verifier. For an enrolled service node, such as a
   worker, the basis is a current delegation grant that names the original
   principal, this node, the operation type and every resource in the intent.
   The verifier reads each listed grant at the authority with
   `authority.grant.resolve.requested.v1`, which only the pinned verifier may
   send. It does not trust a grant that the node only asserts.
3. When a basis holds, the verifier answers with
   `principal.attestation.issued.v1` and sends no
   `principal.challenge.issued.v1`. A client MUST accept an attestation that
   has no earlier challenge message. When a person's client has no current
   session, the verifier sends `principal.challenge.issued.v1` and the person
   logs in, as in the previous section. When a service node has no valid
   delegation, the verifier refuses with `proof_required`.

The attestation names the original principal. Its expiry is no later than the
session or the grant that is its basis. A `session` attestation that rests on a
delegation never satisfies an `action` requirement.

This is how long work continues. A requester that offers gated work first gets
`action` proof for one `authority.grant.requested.v1`. That child grant names
the worker node, every operation type that the worker will send (the lease and
effect operations, and any stream operation), the one resource, and an expiry
no later than the job deadline. During the job, the worker gets a `session`
attestation for each of those requests on that basis. No person acts again until the grant expires or is revoked. A lease
renewal, a replay page, a snapshot page, a subscription renewal and a retry of
`thread.message.requested.v1` after `version_conflict` all use `session` proof.

## Grants and authorization

Initial setup pins the verifier, creates the first owner grant and supplies its
ID to the owner. This local trust anchor terminates the grant chain. Subsequent
grants require an existing owner or delegation grant. An issuer MUST deliver
the approved grant ID and scope to its subject through trusted provisioning
before use. A client lists applicable grant IDs in context. All listed grants
must apply, and the effective scope is their intersection. Reject an empty list.
For autonomous work a verifier can authenticate an enrolled service through
its pinned node key and a prior, bounded delegation. Verify that delegation
independently and bind the proof to the original subject. Such a session may
never satisfy a fresh human action requirement.

The verifier recomputes the intent from exactly the six fields above. The
application receiver independently reconstructs it from the signed request.
The authority computes the expected verifier and receiver from provisioned
office routes. Only an approved receiver for the operation may request checks.
The authority binds each decision to its authenticated caller. A check alone
cannot spend a grant. The authority must serialize use, reservation and
revocation. An authority checking its own admin operations uses the same ledger
locally. It never grants itself a new permission through a peer request.

The authority ledger stores each grant: grant ID, office ID, issuer, subject
principal ID, permitted acting-node IDs, operation types, resource IDs, permitted
audiences, purpose, valid-from time, expiry, maximum cost in declared currency,
delegation allowance, parent grant ID or null, and monotonic grant revision.
An empty scope grants nothing. Resource IDs are exact IDs; no implicit prefix
matching or wildcards exist in profile 1. A special `office:<ID>:all` resource is
allowed only in an explicit owner grant and is never inferred from membership.

`authority.grant.requested.v1` asks the authority to issue or narrow a grant. Its
own authority is checked using the same mechanism. `authority.grant.issued.v1`
returns the grant or `operation.refused.v1` explains refusal. A child grant must
be a subset of every parent restriction, have no later expiry, and use a smaller
delegation depth (maximum chain depth eight). No receiving actor can lend its own
privileges to an incoming request. The original principal and purpose persist
through delegation. The delegator must have an explicit permission to delegate.

Before applying a privileged request, the receiver sends
`authority.check.requested.v1` to the office's authority node with sender-node ID,
core request ID, context, intent digest, operation/resource IDs, audience and
proposed cost. The authority verifies the principal attestation with its trusted
issuer and checks the full current grant chain. Fail closed on missing evidence,
expired session/grant, stale revision, office mismatch, over-budget request or an
unreachable verifier. The reply `authority.check.completed.v1` is allow/deny with
decision ID, intent digest, grant revisions, expires-at, the earliest expiry of
the checked grants in `grants_expire_at` (null on deny) and stable code. An allow
expires within 30 seconds and is specific to that request and receiver.

An allow is evidence for preparation; it does not authorize an external effect.
`authority.use.requested.v1` presents the decision ID, intent digest and stable
action ID to the authority immediately before the operation's commitment gate.
The authority rechecks current validity and atomically records one use. Its
`authority.use.completed.v1` binds action ID, receiver, resource, intent, use ID,
authorization position and expiry. Repeating the same action ID and digest
returns the same use; changing the digest is `action_conflict`. A use record is
not a transferable token. The receiving gate must verify its binding and record
the action outcome idempotently. External-effect details are in `worker/1`.

Authorization linearizes when a valid use commits in the authority ledger.
Revocation blocks later uses; it cannot undo a use or bytes already authorized
and sent. Never claim that network-delayed delivery erases previously authorized
disclosure. A consumer displaying a cached record must label its freshness and
apply local cache policy. Failed online checks do not use stale cached allow decisions.

## Revocation, audit and privacy

`authority.revocation.requested.v1` names grant, session, key or membership ID,
expected revision and reason code. The authority first marks it invalid and
increments its revision, then publishes `authority.revoked.v1`. Every later check
or use must see that invalidation. Affected nodes discard unsent sensitive facts
when they process the revocation, stop subscriptions, and retain only the audit
and evidence their policy permits. In-flight, previously authorized bytes cannot
be recalled. Cached disclosure must not be mistaken for current access.

Each authority decision records principal, acting node, office, intent/action
digests, grants/revisions, disposition and causation. Audit publication is itself
scoped. Do not leak private resource existence through a denial; unauthorized
`not_found` and `forbidden` are indistinguishable to callers without listing rights.
Credentials are held behind scoped action handles. A returned handle does not
mean a disclosed value was erased. Host administrators are outside this profile.

## Subscription disclosure

When the issuer commits a subscription, preserve its authorization decision,
use and original scope until closure. For every push or retry the issuer calls
`authority.delivery.requested.v1` with that decision ID, subscription ID,
recipient, stream and the core digest of the outgoing payload. Bind the first
subscription ID to that use and reject changes. Only its authenticated issuer
may call. Recheck session, subject, resource, membership and grant chain.
The original short-lived proof authorized creation only. A valid continuing
subscription can outlive that proof. Issue a fresh one-send use valid for at
most 30 seconds and no later than subscription expiry. Refuse on uncertainty.
This exchange is part of stream/1 at its authority endpoint.

## Failure codes

`operation.refused.v1` uses a registered code: `forbidden`, `proof_required`,
`proof_expired`, `invalid_challenge`, `unknown_invitation`, `identity_conflict`,
`stale_revision`, `scope_exceeded`, `budget_exceeded`, `delegation_exceeded`,
`revoked`, `action_conflict` or `authority_unavailable`. It states effects=`none`
unless a separate effect operation has already committed. A failure after an
unknown effect belongs to reconciliation, not a retroactive claim of refusal.
