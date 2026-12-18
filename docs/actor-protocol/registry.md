# Message registry

Append `.v1` to every message name. Each request line gives its normal reply after `>`. A leading `!` requires the Context wrapper. `+` denotes an additional reply and `@` an event. All other bodies are direct objects. Every field is required. Bare fields use id. `?` permits null and `*` means a list of zero to 64 entries. Vertical bars separate literal alternatives. Every list of id values holds unique values. See profiles.schema.json for exact primitive constraints.

| Additional reply | Permitted request |
| --- | --- |
| principal.attestation.issued | principal.challenge.requested after the verifier accepts proof |
| stream.cursor_expired | stream.subscription.requested or stream.replay.requested |
| work.deferred, work.refused | work.requested before acceptance |
| work.finished | work.requested after the worker commits acceptance |
| operation.refused | Any profile request before commitment, including a failed proof after a challenge |

The four core types are protocol.hello.v1, protocol.hello.completed.v1, delivery.receipt.v1 and request.refused.v1. Their schemas are in core.schema.json. request.refused.v1 has the codes unsupported_type and processing_failed only. `AAA` means three uppercase letters. Item choices hold 2 to 64 unique values. Registry headings group exchanges by profile. They do not change the actor type.

~~~text
Context office_id principal_id grant_ids:*id attestation_id
Peer node_id key_id public_key:b32 inbox:url revision:n profiles:*id capabilities:*id valid_until:t
Grant grant_id office_id issuer principal_id nodes:*id operations:*id resources:*id audiences:*id purpose valid_from:t expires_at:t cost:Money depth:n parent:?id revision:n
Money minor:n currency:AAA
Version id revision:n
Room room_id title:text revision:n audience
Thread thread_id room_id title:text revision:n stream_id
Post post_id thread_id principal_id text:text artifacts:*id revision:n
Item item_id thread_id title:text choices:*id choice:?id revision:n
Artifact artifact_id origin attempt_id:?id sha256:h media_type size:n audience
Fact event_id issuer stream_id sequence:p occurred_at:t audience record:Record
Record kind:room|thread|post|item|artifact|membership|work value:obj
Lease lease_id work_key attempt_id holder gate scope epoch:p expires_at:t
Outcome job_id attempt_id state:running|completed|failed|cancelled|uncertain result:?obj evidence:*id effects:none|known|unknown actions:*id
Membership room_id principal_id role:reader|writer|owner|removed revision:n

#authority
identity.enrollment.requested node_id key_id public_key:b32 inbox:url profiles:*id principal_id invitation >identity.challenge.issued enrollment_id challenge:b32 expires_at:t
identity.challenge.answered enrollment_id challenge:b32 >identity.enrollment.completed peer:Peer office_id principal_id
identity.rotation.requested node_id old_key_id key_id public_key:b32 revision:n proof:b64 >identity.rotation.completed peer:Peer old_key_id effective_at:t receive_until:t
@identity.rotated peer:Peer old_key_id effective_at:t receive_until:t
identity.address.requested node_id inbox:url revision:n >identity.address.completed peer:Peer
identity.probe.requested nonce:b32 >identity.probe.completed nonce:b32
identity.resolve.requested node_id >identity.resolve.completed peer:Peer
principal.challenge.requested principal_id client_node office_id intent_digest:h level:session|action intent:obj grant_ids:*id >principal.challenge.issued challenge_id nonce:b32 verification_uri:url expires_at:t principal_id intent_digest:h
+principal.attestation.issued attestation_id issuer principal_id office_id client_node intent_digest:h level:session|action issued_at:t expires_at:t session_revision:n
principal.verify.requested attestation_id client_node principal_id office_id intent_digest:h >principal.verify.completed valid:b level:session|action expires_at:t
!authority.grant.requested grant:Grant >authority.grant.issued grant:Grant
authority.grant.resolve.requested grant_id >authority.grant.resolve.completed grant:Grant
authority.check.requested sender request_id context:Context intent_digest:h operation resources:*id audience cost:Money >authority.check.completed allowed:b decision_id intent_digest:h grants:*Version expires_at:t grants_expire_at:?t code:?id
authority.use.requested decision_id intent_digest:h action_id >authority.use.completed action_id receiver resources:*id intent_digest:h use_id position:p expires_at:t
!authority.revocation.requested kind:grant|session|key|membership id expected_revision:n reason >authority.revocation.completed id revision:n
@authority.revoked kind:grant|session|key|membership id revision:n
#directory
node.introduction.requested peer:Peer >node.introduction.completed revision:n valid_until:t
directory.lookup.requested capability:?id office_id:?id cursor:?id >directory.lookup.completed issuer peers:*Peer next:?id
!office.pair.requested remote_office remote_authority operations:*id resources:*id expires_at:t >office.pair.completed pair_id revision:n
!office.exchange.requested pair_id source_office purpose audience resource_id text:text >office.exchange.completed text:text sources:*id
#stream
!stream.subscription.requested stream_id after:n >stream.subscription.accepted subscription_id stream_id through:n expires_at:t
@stream.delivered subscription_id fact:Fact
authority.delivery.requested subscription_id decision_id recipient stream_id digest:h >authority.delivery.completed use_id expires_at:t
!stream.replay.requested stream_id after:n through:?n >stream.replay.completed stream_id through:n facts:*Fact more:b
+stream.cursor_expired stream_id snapshot_id through:n expires_at:t
!stream.snapshot.requested snapshot_id cursor:?id >stream.snapshot.completed snapshot_id stream_id through:n records:*Record next:?id
!stream.unsubscribe.requested subscription_id >stream.unsubscribe.completed subscription_id
@stream.closed subscription_id reason:expired|revoked|overloaded|closed
#desk
!room.list.requested office_id cursor:?id >room.list.completed rooms:*Room next:?id
!thread.list.requested room_id cursor:?id >thread.list.completed threads:*Thread next:?id
!thread.history.requested thread_id cursor:?id >thread.history.completed posts:*Post next:?id
!thread.message.requested post_id thread_id expected_revision:n text:text artifacts:*id >thread.message.completed post:Post
!item.list.requested thread_id cursor:?id >item.list.completed items:*Item next:?id
!item.create.requested item_id thread_id title:text choices:*id >item.create.completed item:Item
!decision.requested item_id expected_revision:n choice >decision.completed item:Item
!membership.change.requested room_id principal_id role:reader|writer|owner|removed expected_revision:n >membership.change.completed membership:Membership
!artifact.register.requested artifact:Artifact >artifact.register.completed artifact:Artifact
!artifact.put.requested artifact_id offset:n bytes:data >artifact.put.completed next_offset:n ready:b
!artifact.fetch.requested artifact_id offset:n >artifact.fetch.completed artifact:Artifact offset:n bytes:data more:b
#worker
!work.requested job_id work_key scope:?id brief:text brief_sha256:h needs:*id isolation:pure|isolated deadline:t cost:Money criteria:text audience gate:?id >work.accepted job_id attempt_id deadline:t cancellation:b preemption:b lease:?Lease
+work.deferred retry_at:t
+work.refused reason:busy|unsupported|deadline|policy|duplicate_job
@work.progressed job_id attempt_id step:p text:text
+work.finished outcome:Outcome
!work.cancel.requested job_id attempt_id >work.cancel.completed disposition:stopped|completed_first|deferred|unsafe|unknown
!work.preempt.requested job_id attempt_id >work.preempt.completed disposition:stopped|completed_first|deferred|unsafe|unknown
!work.status.requested job_id >work.status.completed outcome:Outcome
#effect
!lease.acquire.requested work_key attempt_id scope ttl_ms:p >lease.acquire.completed lease:Lease
!lease.renew.requested lease:Lease ttl_ms:p >lease.renew.completed lease:Lease
!lease.revoke.requested lease:Lease >lease.revoke.completed lease_id
!effect.apply.requested lease:Lease action_id resource_id expected_revision:n operation arguments:obj digest:h >effect.apply.completed action_id status:committed|failed|uncertain evidence:*id
!effect.reconcile.requested work_key action_id digest:h evidence:*id >effect.reconcile.completed action_id status:committed|absent|uncertain evidence:*id
#common
+operation.refused code:id effects:none|known|unknown revision:?n
~~~
