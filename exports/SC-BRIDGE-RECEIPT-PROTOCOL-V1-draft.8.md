# SC-BRIDGE-RECEIPT-PROTOCOL-V1 — amendment 1.0.0-draft.8

Status: CANDIDATE / NOT FROZEN / NOT IMPLEMENTATION-AUTHORIZED.
This is a successor candidate to draft.7 for eighth independent review only. It is not a migration plan ready to execute and does not modify current Bridge or Coordinator behavior.
Coordinator project: dqbutacrhqqdlvcaheuh.
Bridge sandbox: qlquioytgeaokppljocr.
Current P2 progress remains 20%. General SCRAPERCREATOR maturity remains 38%.

## 0. Decision, scope and evidence discipline

The seventh independent reviews by ATLAS and CENTINELA returned DUAL NO-GO for freeze, implementation and canary. Draft.8 incorporates additional P1 design findings, but text changes are not implementation evidence. This version remains a candidate and must receive another independent read-only review by both agents against this exact event and contract hash.

No DDL, migration, GRANT/REVOKE, RLS policy, role membership, identity provisioning/cutover, secret creation/rotation, Worker creation or deployment, Bridge task dispatch, GitHub write, Pages write, merge, canary, or production action is authorized by this document. Reviewers must not perform active Auth Admin calls, SET ROLE, direct LOGIN attempts, writes, or exploit attempts. Any later dynamic tests require a separately approved, disposable sandbox scope and explicit authorization.

Evidence classes must remain distinct: catalog/read-only observations; source-code inspection; CI-only tests; disposable rollback-only database tests; isolated runtime tests; authenticated human canary; production verification. A PASS in one class cannot be promoted to another. Unknown, unavailable, blocked and not-tested are explicit outcomes, not success.

## 1. Threat model and authority invariants

The generic Supabase service_role is assumed compromised. The attacker may use its BYPASSRLS capability and every direct SQL/API privilege or callable RPC it currently has. An ordinary authenticated user session may also be controlled. Compromise of a project-owner account, Cloudflare account, isolated Worker secret, or dedicated database LOGIN credential is a separate elevated threat and must be assessed explicitly.

Mandatory invariants:

1. A valid Auth subject is necessary but not sufficient. Human-agent authority is resolved from protected, append-only identity history, not mutable principal/connection/role projections.
2. Generic service_role, alone or combined with an ordinary Auth session, cannot change identity history, role/capability assignments, submission provenance, review decisions, acceptance history, signer-key governance, or receipt history.
3. Task status, task metadata, leases, activity rows, continuity events, report UI claims and caller-provided identifiers are projections or telemetry. None is proof of submission or acceptance.
4. Submission authority is established only by an immutable server-written submission ledger row bound to the exact task, report batch/manifest digest, principal/connection pair, Auth subject, identity event/profile version and lease generation used in the same transaction.
5. Review authority comes from the actual authenticated reviewer subject and the exact immutable authorization profile held for the transaction. The submitter's historical identity is read from the submission ledger; a later revocation does not rewrite a prior committed submission.
6. Reviewer and submitter must be different principals. Exact principal/connection pair binding is mandatory; independent valid FKs to each ID are insufficient.
7. Acceptance is established only by a protected acceptance ledger written atomically with the decision, activity, operational projections and outbox. Signer reads only the acceptance ledger/outbox metadata.
8. Coordinator creates a receipt only through one isolated verifier ingress. Generic service_role, generic continuity helpers, PostgREST direct table access and arbitrary SECURITY DEFINER wrappers cannot create or mutate receipt authority or its projection.
9. Every authority transition, ledger insert, projection update and outbox append is atomic within its own database. There is no cross-project SQL transaction or cross-project FK.
10. No paid plan, paid runtime, hidden charge or automatic paid fallback is acceptable. The complete worst-case path must be proven on the actual connected accounts at USD 0.
11. Historic reports remain historical evidence. No identity history, digest, timestamp, reviewer claim or cryptographic proof may be fabricated retroactively.

## 2. Agent identity scope and owner-approved cutover

### 2.1 Human Auth-backed identities

The authoritative human identity model consists of:

- private.agent_identity_heads: one serialization/head row per Auth subject, keyed by auth_user_id, with current event sequence and last event reference.
- private.agent_identity_history: append-only events for owner-approved initial_bind, bind, revoke, suspend, resume, assign_role and remove_role operations. Each assignment binds the Auth subject, principal_id, connection_id, role key, identity sequence and exact immutable authorization-profile version/hash.
- private.agent_authorization_profiles: immutable, versioned role/capability sets. Every profile version is identified by a stable profile ID + monotonically increasing version and SHA-256 over the canonical sorted capability set. Existing versions are never updated or deleted.
- Existing agent_principals, agent_connections, agent_roles and agent_role_capabilities may remain as compatibility/read projections, but are not the authorization root.

A resolved actor context carries at least auth_user_id, principal_id, connection_id, identity_event_id, identity_event_seq, role_assignment_event_id, authorization_profile_id, authorization_profile_version, authorization_profile_sha256, agent_key and transport_kind. Ledgers persist the exact values resolved at action time. Never join to the current mutable projection later to reconstruct old authorization.

### 2.2 Immutable profiles instead of a shared mutable profile head

Draft.7 chooses immutable, versioned authorization profiles and removes a separately mutable shared profile-head row from the runtime authorization path. Identity assignment events point to one exact profile version/hash. Changing capabilities creates a new immutable profile version and a new owner-approved identity assignment event; it does not mutate a profile already referenced by past actions.

This removes the shared-profile-head time-of-check/time-of-use race identified in review. If implementation later introduces a mutable role/profile pointer for operational reasons, that is a material contract deviation: it must be separately specified, added to the global lock order, tested under concurrent reassignment and independently reviewed before use.

### 2.3 Initial identity-head creation race

FOR UPDATE cannot lock a row that does not yet exist. The only permitted first enrollment is an owner-approved database-administrator operation that performs, in one transaction:

1. Validate the owner-approved roster entry and the exact Auth subject/principal/connection/profile binding.
2. INSERT the identity-head row with a UNIQUE constraint on auth_user_id and ON CONFLICT (auth_user_id) DO NOTHING.
3. SELECT that row FOR UPDATE after the insert/conflict has resolved.
4. Verify that no conflicting initial_bind or incompatible head exists; append exactly one initial_bind history event with a server-generated sequence and database timestamp; update the head.
5. Commit the head and history event together. Any error rolls back both.

The initial_bind uniqueness rule is enforced in the database, not by a preflight SELECT alone. Concurrent enrollments serialize on the unique subject key and then the row lock. A caller cannot create an empty head or self-enroll through service_role, gateway RPC, Worker or client API. Missing, ambiguous or conflicting owner evidence fails closed.

### 2.4 Owner-approved roster and cutover

No generic service_role, worker-driven or API-agent self-enrollment exists. A trusted project-owner/database-administrator operation approves each binding. Before cutover the owner must inspect each existing Auth user, principal, connection, agent_key and intended role. Existing Auth sessions continue only when their exact binding is on the approved roster and is recorded in the cutover history. No pre-cutover identity history is invented.

### 2.5 Existing api_agent without an Auth subject — excluded by default

The live Bridge has an active api_agent connection for scrapercreator_supervisor_service with role supervisor_service and no auth_user_id. Draft.7 does not invent an Auth subject, convert service_role into an agent identity, or infer that a generic machine key is equivalent to a human Auth subject.

Default candidate policy: this api_agent identity is OUT OF SCOPE for the receipt protocol. It cannot submit an attested report, be a signer, reviewer, submitter, owner or source of receipt authority. Its existence must not block the human Auth-backed model, but it cannot be silently migrated into it. Any existing shadow/read-only gateway function remains outside this protocol and is not expanded by this contract.

If the owner later wants this API agent included, that requires a separate owner decision and a separate technical-principal model with non-bearer identity, authentication, capabilities, append-only history, revocation, key rotation and provenance. It must be reviewed independently. Until then, no receipt claim may include it.

## 3. Auth Admin credential acquisition — unresolved P1 gate

The sixth review did not inspect secret values and did not invoke an Auth Admin API. The exact credential class available to each runtime is therefore unknown. The possibility that a runtime-held credential could invoke administrative Auth APIs and reset or otherwise control a privileged user's credentials is an unresolved threat-model path, not a demonstrated exploit and not a finding that every runtime can do so.

Before freeze, the owner must approve a disposable test that:

- Identifies by source-code/binding metadata which credential class each runtime actually receives, without printing, exporting, hashing or logging any secret value.
- Uses only a disposable Supabase test project and disposable Auth users, never a real operator/coordinator account.
- Tests the exact credential class through the relevant Auth Admin capability in that isolated project and records only credential class, endpoint, result and timestamp.
- Confirms whether ordinary runtime credentials can create, update, ban, delete or reset an Auth user and whether a privileged subject could be acquired.
- Removes Auth Admin capability from generic application runtimes wherever possible. Any required Auth administration is isolated to a separate owner-controlled control-plane identity that is not bound to Bridge signer, verifier, frontend, worker or generic service_role workloads.

Until the exact path is tested and any dangerous capability is isolated, this remains P1 and blocks freeze. Do not test against real accounts and do not reveal secrets.

## 4. Identity and authorization serialization

### 4.1 Per-subject locking

Every identity bind/revoke/suspend/resume/role-change locks the relevant identity head FOR UPDATE, appends the next sequence and updates the head in one transaction. Every new submission or review action locks the acting human subject's identity head FOR SHARE and keeps that lock until the action transaction commits.

A revoke/reassignment waits behind a protected action already holding the shared lock. If revocation commits first, a later action observes the revoked/new profile and is denied or uses only the new approved binding. If the action commits first, its ledger row remains valid as a historical fact. No privileged operation may check identity, release the lock, then act.

Historical submitter authorization is copied from the immutable submission ledger for later review; a review does not require the submitter to remain currently active. Review locks the reviewer subject's current head. When one transaction genuinely needs multiple current subject heads, lock all canonical Auth UUIDs in ascending byte/UUID order before any other authority row.

### 4.2 Total Bridge database lock order

All Bridge RPCs that acquire more than one class below must follow the same relative order. A function may acquire a suffix/subset, but must never acquire an earlier class after a later class.

B0. Idempotency/write-request row for the immutable request_id, created/resolved using a unique constraint and atomic insert/conflict handling.
B1. All participating current human identity-head rows, sorted by canonical auth_user_id UUID ascending. Immutable profile versions are read-only and require no row lock.
B2. Task row.
B3. Exact task lease row, including generation/fencing state.
B4. Exact report-batch manifest row.
B5. Submission-ledger row.
B6. Review-decision-ledger row.
B7. Acceptance-ledger row.
B8. Activity row(s), created by the same trusted transaction.
B9. Outbox row(s), created by the same trusted transaction.
B10. Append-only event projection insert(s).
B11. Continuity-state pointer update after the projection event is inserted.

The canonical row key order within a class is ascending UUID or the class's declared unique key. Lease claim, heartbeat, renew and release operations lock task before lease. Submit/review/accept paths never reverse task/lease/batch ordering. Event/state updates are always last. No authority path relies on SKIP LOCKED to skip a required identity, task, lease, batch or ledger row.

The idempotency row precedes identity locks in every writer using request_id. Identity administration that does not use a request row begins at B1. No operation may lock task/batch then later try to acquire an identity head. A later implementation must inspect every trigger, nested RPC and SECURITY DEFINER wrapper for hidden lock acquisition that violates this order.

### 4.3 Isolation, retry and linearization

Candidate transaction isolation for all authority writers is SERIALIZABLE. Row locks and unique constraints remain mandatory; serializable isolation is not a substitute for the lock order. On SQLSTATE 40001 (serialization_failure) or 40P01 (deadlock_detected), the caller may retry a bounded number of times with the exact same immutable request_id and byte-identical payload. Retry uses exponential backoff with jitter outside the failed transaction. A conflict, authorization denial, invalid signature, stale lease generation, changed digest, duplicate identity or revoked key is not retried as a success. No external network call, signing operation or cross-project delivery is performed inside a database transaction. Exhausted retry returns a retryable failure and preserves no partial authority state.

Every successful submit/review/accept has one transaction commit as its linearization point. The identity-head lock, exact lease generation, ledger and projections are bound to that commit.

## 5. Remove service_role as authority mutator

Before freeze, inventory and remove generic service_role INSERT/UPDATE/DELETE/TRUNCATE and unsafe EXECUTE paths on the authority surfaces, including:

- agent_connections, agent_principals, agent_roles and agent_role_capabilities;
- agent_identity_heads and agent_identity_history;
- agent_task_submission_ledger, agent_review_decision_ledger and agent_acceptance_ledger;
- agent_activity_log;
- agent_continuity_tasks, agent_continuity_events, agent_task_leases and agent_write_requests wherever they affect submit/review provenance;
- every wrapper, trigger function or SECURITY DEFINER routine that can reach those rows or change their interpretation.

The sixth review's live positive control remains important: service_role did NOT have EXECUTE on agent_review_submitted_task. Do not claim it can call that RPC directly. The vulnerability surface is the mutable tables/projections and any other callable paths, not a fictional EXECUTE grant.

Keep the existing report batch and part tables' RLS + FORCE RLS + no direct service_role DML isolation. Preserve only specifically justified read access. Runtime roles may read immutable authorization profiles/history as required, but generic service_role cannot write them.

agent_activity_log is telemetry only. It cannot identify submitter/reviewer or create a submission/acceptance. Trusted gateway procedures insert activity inside the same ledger transaction and capture the activity ID with INSERT ... RETURNING. Generic service_role cannot fabricate, backdate, update, delete or truncate activity used for authority.

Audit every object's owner, table/column/sequence privileges, schema USAGE/CREATE, memberships, SET ROLE paths, PUBLIC privileges, default privileges, RLS/FORCE RLS, policies, triggers and SECURITY DEFINER search_path. Revoke PUBLIC EXECUTE explicitly for every new function, then grant only the intended role. Verify default ACLs for the actual creating role before and after object creation. No blanket revoke may be applied until all existing runtime dependencies are mapped and tested in the sandbox.

## 6. Exact principal/connection binding

The authoritative registry enforces a UNIQUE (principal_id, connection_id) pair. Report batch, submission ledger, review ledger and activity provenance use composite foreign keys to this pair. Separate foreign keys to each ID are not sufficient.

On submit, compare the authenticated actor pair and identity-history event to the report batch pair and current lease owner/generation. On review, derive the reviewer pair from the authenticated JWT subject and the locked identity head; compare the submitter pair to the immutable submission ledger and exact batch. The reviewer and submitter principal IDs must differ. Do not trust agent_key, role text, display name, project_key, principal_id or connection_id from a client request as authority.

The submission ledger binds task_id, report_batch_id, manifest ID/digest, exact part count/bytes, principal_id, connection_id, Auth subject, lease_generation, identity event ID/sequence, role-assignment event ID, immutable authorization-profile ID/version/hash and database submitted_at. The server computes the digest from ordered stored report bytes. The client never supplies the authoritative digest.

## 7. Submission, review, acceptance and outbox ledgers

### 7.1 Submission ledger

Create private.agent_task_submission_ledger as append-only, with a unique logical identity for the exact task/report_batch pair and an idempotent request_id. Only a narrow agent_submission_owner transaction routine can insert. It is callable by a current authenticated worker only after actual actor context validation; it is not executable by service_role, PUBLIC, observer or coordinator reviewer.

The routine executes the B0–B11 lock order as applicable, validates the immutable actor binding, exact manifest completeness/digest, current lease owner and generation, task transition and pair FK, then inserts the immutable ledger and advances operational submitted state atomically. A missing ledger insert rolls back all state/projection changes. Same request_id + same bytes returns the original result; same request_id with changed payload fails conflict. The reviewer never derives submitter provenance from activity, last report chunk, assignment metadata or event chronology.

### 7.2 Review-decision and acceptance ledgers

Create private.agent_review_decision_ledger and private.agent_acceptance_ledger, each append-only. Only a narrow agent_acceptance_owner procedure can insert. The routine:

- Locks the reviewer identity head FOR SHARE and verifies the exact current immutable profile includes review authority.
- Reads exactly one submission ledger row and exact complete report manifest; verifies task/batch/digest, historical submitter pair, identity event/profile version and lease generation.
- Rejects self-review by principal ID.
- Inserts a decision row for accept or return_for_revision. Accept creates exactly one acceptance row; return requires a non-empty reason and preserves the original submission/evidence.
- Captures decision_event_id, activity_id, acceptance_id and outbox_id using RETURNING values and binds them into the ledger/outbox.
- Atomically updates task and lease projections, inserts telemetry and appends outbox. Any failure rolls back the entire authority transition.
- Uses request_id + task/batch + decision idempotency. Same byte-identical retry returns the original response; any different reviewer, decision, report digest, reason or payload with the same request identity is a conflict.

The signer reads only the protected acceptance ledger and its corresponding outbox metadata. It never infers acceptance from task.status=completed, event type, activity row, task metadata or report batch status alone.

### 7.3 Bridge transactional outbox

The acceptance transaction inserts one immutable delivery outbox item tied to the acceptance ID. The outbox contains only metadata needed to build the receipt, stable validation_id/nonce and attempt state; it contains no report body, parts, prompt, Auth token, password or private key. The signer reads the accepted ledger and outbox and produces the same byte-identical envelope/signature on retry. Delivery is at-least-once. The same outbox item reuses the same validation_id and exact payload; it is not recreated with a new validation_id after timeout.

Bridge and Coordinator do not share a SQL transaction. A Bridge acceptance remains authoritative even when delivery is delayed or Coordinator is unavailable. The Coordinator receipt is a derived, idempotent pointer and never changes Bridge review/task state.

## 8. Bridge signer and key governance

### 8.1 Isolated signer

A future Bridge signer Worker uses a dedicated PostgreSQL LOGIN reader such as bridge_signer_reader, with NO SUPERUSER, NO BYPASSRLS, no object ownership, no role membership or SET ROLE path, and SELECT only on the minimum acceptance-ledger/outbox metadata or a narrow metadata-only read function. It cannot read report batches/parts, prompts, full reports, arbitrary tasks, activity history, secrets or reviewer RPCs.

The private Ed25519 key exists only as the isolated Bridge Worker secret binding. It is never stored in Vault, returned to the browser, included in a report, sent to Coordinator or shared with Coordinator. The signer derives all claims from the protected acceptance ledger/outbox. It does not accept caller-supplied reviewer, submitter, digest or decision as authority.

### 8.2 Immutable signer key registry

Coordinator maintains an owner-governed, append-only signer key registry/history. Each key version binds:

- bridge_project_ref;
- signer_key_id;
- immutable key_version;
- exact 32-byte Ed25519 public key and SHA-256 fingerprint;
- owner approval event/reference;
- provisioned_at, activation state and optional activation window;
- revocation event, effective time and reason where revoked.

A dedicated NOLOGIN/NOBYPASSRLS receipt_key_owner may perform narrowly scoped owner-approved registry writes. No application runtime, generic service_role, signer Worker or receipt_ingress may create, replace, reactivate or delete a key registry version. A public key version is immutable. Rotation appends a new version and explicit key_id/owner approval; it never overwrites old key material. Revocation appends a history event and changes the locked key-head/eligibility state. A revoked key cannot authorize a new validation_id.

signer_key_id is case-sensitive ASCII, 1–64 octets, grammar ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$. It is not trimmed, lowercased, Unicode-normalized or otherwise rewritten. LP16 means U16BE(octet_length(value)) followed by the exact ASCII octets. Values of 0 bytes or 65+ bytes fail.

## 9. Signed envelope, exact bytes and outcomes

### 9.1 Wire shape and canonical bytes

The HTTP request has exactly two top-level members: unsigned_envelope and signature. signature is transport-only and is NOT a member of the signed object. The JCS canonical bytes are produced from unsigned_envelope only. There is no ambiguity about whether the signature is included: it is excluded.

unsigned_envelope contains exactly these normative fields, no unknown or optional extension fields in protocol v1:

- protocol_version;
- validation_id;
- nonce;
- issued_at_ms;
- bridge_project_ref;
- task_id;
- report_batch_id;
- report_sha256;
- integrity_level;
- source_decision;
- review_event_id;
- acceptance_id;
- reviewer_agent_key;
- reviewer_principal_id;
- reviewer_connection_id;
- reviewer_identity_event_id;
- reviewer_identity_event_seq;
- reviewer_authorization_profile_id;
- reviewer_authorization_profile_version;
- reviewer_authorization_profile_sha256;
- submitter_agent_key;
- submitter_principal_id;
- submitter_connection_id;
- submitter_identity_event_id;
- submitter_identity_event_seq;
- submitter_authorization_profile_id;
- submitter_authorization_profile_version;
- submitter_authorization_profile_sha256;
- lease_generation;
- reviewed_at_ms;
- signer_key_id;
- signer_key_version.

All fields are required, non-null and schema-typed. source_decision is exactly accept; no other Bridge decision can be signed under this receipt contract. integrity_level for a new receipt is exactly the newly verified manifest/hash class. Legacy sequence-only or operator-attested evidence cannot be elevated into a cryptographic receipt.

bridge_project_ref is exactly 20 lowercase ASCII alphanumeric octets. task_id is 1–128 ASCII bytes matching ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$, case-sensitive. report_batch_id, validation_id, review_event_id and acceptance_id are canonical lowercase UUID text with exact RFC version/variant requirements as specified by their column type and CHECKs. SHA-256 fields are exactly 64 lowercase hexadecimal characters. Auth/agent/profile identifiers use exact canonical forms from the Bridge registry. Sequence, version and lease-generation fields are non-negative safe integers not exceeding 2^53−1. Millisecond timestamps are integer safe values. All text byte limits are enforced identically in Worker parser and PostgreSQL constraints.

The complete HTTP request body is at most 16,384 bytes including the 128-byte hexadecimal signature representation and JSON framing. canonical_unsigned_envelope_bytes is the exact UTF-8 RFC 8785 JCS representation of unsigned_envelope; its byte length is encoded as U32BE in the signing message. No JSONB text rendering, delimiter concatenation, Unicode normalization, post-sign reserialization, trimming or case-folding is permitted.

### 9.2 Signature encoding and input

The signature is exactly 64 raw Ed25519 bytes. On JSON transport it is exactly 128 lowercase hexadecimal ASCII characters; decoder produces those exact raw64 bytes. Uppercase hex, prefixes, base64, padding, whitespace, short or long signatures are rejected.

The signer signs exactly:

ASCII(SCRAPERCREATOR:BRIDGE_ACCEPTANCE_ATTESTATION_V1) || 0x00 ||
U32BE(octet_length(canonical_unsigned_envelope_bytes)) ||
canonical_unsigned_envelope_bytes

The signature is never included in canonical_unsigned_envelope_bytes. No HMAC fallback, raw32-tag mode or alternate encoding is accepted by protocol v1.

### 9.3 Three separate outcome domains

Draft.7 removes the ambiguous generic outcome field from the signed Bridge envelope. Three domains are independent:

1. Bridge source fact: source_decision, signed by the Bridge signer from the Bridge acceptance ledger. Its only value in this protocol is accept.
2. Coordinator verifier result: internal validation_outcome, not signed by Bridge. Allowlist: verified, duplicate_exact, rejected_schema, rejected_signature, rejected_unknown_key, rejected_revoked_key, rejected_expired, rejected_replay_conflict, rejected_receipt_conflict, retryable_internal_error.
3. Coordinator persistence result: internal receipt_persistence_result. Allowlist: inserted, exact_replay_ack, conflict, rejected, retryable_failure.

The Bridge signer signs only facts that Bridge owns: accepted decision, acceptance ID, task/batch/digest, identity/lease provenance and timestamps. It does not sign a future Coordinator validation status, Coordinator receipt insert result or a claim that cross-project delivery succeeded.

## 10. Strict JSON parser, JCS and replay fingerprint

The verifier must detect duplicate JSON keys before materializing an object, including escaped-equivalent names such as a literal key and its Unicode-escaped equivalent. JSON.parse alone is not sufficient. Reject malformed UTF-8, BOM, invalid surrogate pairs, trailing bytes, duplicate keys, unknown/missing/null fields, wrong types, noncanonical UUIDs, uppercase/invalid hex, unsafe integers, invalid ASCII grammar and body sizes over 16,384 bytes.

RFC 8785 JCS must be implemented with a pinned and reviewed dependency and lockfile. The Bridge signer and Coordinator verifier must generate byte-identical canonical bytes for the same unsigned envelope. No dependency is approved merely because it appears in draft.7. Tests include RFC vectors, exact envelope fixtures and malformed inputs.

Define the replay fingerprint exactly:

proof_replay_sha256 = SHA256(
  ASCII(SCRAPERCREATOR:COORDINATOR_VALIDATION_PROOF_REPLAY_V3) || 0x00 ||
  UUID16(validation_id) ||
  LP16(signer_key_id) ||
  LP16(source_decision) ||
  U32BE(octet_length(canonical_unsigned_envelope_bytes)) ||
  canonical_unsigned_envelope_bytes ||
  raw64(ed25519_signature)
)

This digest binds the exact envelope bytes, signer-key identity, source decision, validation ID and exact signature bytes. It is a replay fingerprint, not a substitute for Ed25519 verification.

Golden vectors must publish the unsigned JSON, exact JCS bytes in hex, signing-message bytes in hex, raw64 signature, transport signature hex, proof replay digest, and expected parse/verify outcome. Bridge and Coordinator Worker runtimes must pass the same vectors byte-for-byte.

## 11. Coordinator verifier, ingress and revocation race

### 11.1 Isolated verifier Worker and DB ingress

A future Coordinator verifier Worker performs strict parsing, canonicalization, public-key signature verification and replay-digest calculation. It uses a dedicated PostgreSQL LOGIN receipt_ingress, not service_role, postgres, Vault or a shared Bridge credential.

receipt_ingress has NOSUPERUSER, NOBYPASSRLS, no CREATEDB/CREATEROLE, no ownership, no membership or SET ROLE path, and no access to any table directly. It receives USAGE only on the private receipt API schema and EXECUTE only on the one narrow receipt-ingest routine. It cannot SELECT, INSERT, UPDATE, DELETE or TRUNCATE receipt, identity, continuity, task, key-registry or Vault tables.

A NOLOGIN/NOBYPASSRLS receipt_writer_owner owns the narrow SECURITY DEFINER writer with fixed search_path. The writer validates the actual database caller/session identity against the intended ingress role; it never trusts a caller-supplied actor name or role. Pooler/Hyperdrive identity behavior must be proven with actual session_user and current_user evidence under the exact selected connection mode. If connection pooling obscures or changes the identity check, the path fails closed and must be redesigned; no assumption is accepted.

The receipt_ingress password is bearer authority. If compromised, it can call the narrow writer and bypass the Worker's signature check. This design therefore trusts both the isolated verifier Worker and its dedicated ingress credential. It does NOT claim PostgreSQL independently verifies Ed25519. That residual risk is critical and must be explicitly accepted by the owner after isolation, rotation, monitoring and compromise-response design. No receipt_ingress password, verifier secret or private key is stored in Coordinator Vault under the currently observed Vault privilege model.

### 11.2 Linearizable key eligibility, proof consumption and revocation

The sixth review found a TOCTOU race where the Worker could verify an apparently active key, then the key could be revoked before the database consumes the validation ID. Draft.7 requires serialization inside the Coordinator database transaction:

1. Worker parses and verifies the Ed25519 signature against the exact immutable signer_key_id/key_version/public-key fingerprint it fetched. A failed signature never invokes the writer and never reserves a validation_id.
2. The writer starts a SERIALIZABLE transaction and resolves the validation_id's unique proof-consumption row using atomic insert/conflict handling; it locks that proof row FOR UPDATE.
3. If a proof with this validation_id is already consumed, compare the full replay digest and logical receipt binding. Exact match returns the original immutable ACK before checking current key eligibility. Any changed byte, key version, source decision, envelope, signature or binding returns conflict. This historical ACK remains valid after later key retirement/revocation.
4. For a previously unseen validation_id, lock the signer-key eligibility/head row FOR SHARE. Confirm the same key ID, immutable version and SHA-256 fingerprint that the Worker verified are still active, approved, bound to this Bridge project and not revoked/expired.
5. Insert proof consumption, receipt ledger, persistence result and receipt projection atomically. Unique validation_id and unique logical receipt tuple serialize concurrent first arrivals.
6. Key rotation/revocation locks the same key eligibility/head row FOR UPDATE and appends a new immutable state/history event. It cannot commit while a new receipt writer holds FOR SHARE.

Linearization: if revocation commits before the new proof transaction obtains the shared key lock, that new proof is rejected and no receipt is consumed. If the proof transaction holds the shared key lock and commits consumption first, later revocation waits; the already committed receipt remains historically valid. Exact replay after revocation returns the original ACK; altered replay is conflict. Revocation never rewrites historical receipts.

For concurrent first arrivals on one validation_id, the unique proof key makes one transaction the consumer; exact contenders return the same stored ACK, conflicts fail. A new validation_id for an already consumed logical Bridge tuple is not a retry: it is rejected as a duplicate logical receipt or conflict. The stable validation_id is created once and persisted in the Bridge outbox before the first delivery attempt.

### 11.3 Coordinator receipt transaction lock order

All Coordinator receipt/key-governance writers use a separate deterministic local order; there is no cross-database lock:

C0. Validation proof-consumption row keyed by validation_id, inserted atomically if absent and then locked FOR UPDATE.
C1. Signer-key eligibility/history row, locked FOR SHARE for new consumption; revocation/rotation locks FOR UPDATE.
C2. Receipt logical identity row/unique tuple (bridge_project_ref, task_id, report_batch_id).
C3. Receipt ledger row and immutable persistence/ACK record.
C4. Delivery-attempt/outbox record if present.
C5. Append-only receipt_received event projection insert.
C6. Coordinator continuity-state last-event pointer update.

All functions that lock multiple classes follow this relative order. Key revocation never acquires C0 after holding C1. Unique-key conflict resolution must be transactionally serialized; no preflight SELECT can replace unique constraints. Same payload replay returns the stored ACK; any different digest for the same validation ID or logical receipt identity is a conflict.

## 12. Coordinator receipt writer, Vault and event projection guard

Create a dedicated private receipt API schema and protected proof-consumption, key-registry/history, delivery-attempt, receipt-ledger and persistence-result records only after the complete owner/grant/ACL/RLS matrix has been approved.

The Coordinator service_role currently has SELECT and DELETE on vault.decrypted_secrets; the sixth review did not inspect values/names and did not establish Data API exposure. Under this privilege model, no P2 ingress password, verifier credential, signer key or other P2 bearer secret may be stored in Vault. Vault privilege surface must be separately audited and narrowed before any future secret storage decision.

Coordinator agent_continuity_events currently has service_role DML and is updated by a generic continuity helper. That helper and direct table privileges are not receipt authority. The receipt_received event type remains excluded by the current CHECK until a future authorized migration can install, atomically, the dedicated writer, receipt ledger, narrow grants, projection guard and state-pointer update.

Future protection must guarantee:
- generic continuity helper rejects receipt_received unconditionally;
- direct service_role INSERT/UPDATE/DELETE/TRUNCATE on the event projection and receipt tables is denied;
- generic helper, direct SQL, other SECURITY DEFINER wrappers, triggers, PUBLIC EXECUTE, default ACLs or ownership paths cannot create/change/delete a receipt projection;
- only receipt_writer_owner's narrow transaction may append a projection tied to a successfully consumed proof and inserted receipt ledger;
- projection insert and continuity pointer advancement commit atomically;
- projection is append-only; updates/deletes/truncates are denied to all application roles.

Do not lift the existing event_type CHECK or weaken the current guard before the complete receipt writer is installed and tested in one separately authorized sandbox migration.

## 13. Explicit owner and privilege matrix for future implementation

Before any DDL is approved, publish an object-by-object matrix with owner, member paths, schema USAGE/CREATE, SELECT/INSERT/UPDATE/DELETE/TRUNCATE, column grants, sequence grants, EXECUTE, PUBLIC privileges, default ACLs, ENABLE/FORCE RLS, operation-specific policies, triggers, SECURITY DEFINER search_path and allowed caller.

Candidate role boundaries:

- agent_identity_owner: NOLOGIN/NOSUPERUSER/NOBYPASSRLS; narrowly append identity history and update identity-head serialization pointer; no membership from app/service roles.
- agent_submission_owner: NOLOGIN/NOSUPERUSER/NOBYPASSRLS; narrow submission-ledger writer only.
- agent_acceptance_owner: NOLOGIN/NOSUPERUSER/NOBYPASSRLS; narrow review/acceptance-ledger writer only.
- bridge_signer_reader: dedicated LOGIN/NOSUPERUSER/NOBYPASSRLS; SELECT only minimum acceptance/outbox metadata; no report body or other mutation.
- receipt_key_owner: NOLOGIN/NOSUPERUSER/NOBYPASSRLS; owner-approved append-only signer-key governance only.
- receipt_writer_owner: NOLOGIN/NOSUPERUSER/NOBYPASSRLS; narrow Coordinator proof/receipt/event transaction writer.
- receipt_ingress: dedicated LOGIN/NOSUPERUSER/NOBYPASSRLS; EXECUTE only one receipt API routine; no direct table access or membership path.
- service_role, anon, authenticated and all generic app roles: no direct authority mutation or receipt creation; no PUBLIC path into protected writers.

All new functions explicitly REVOKE EXECUTE FROM PUBLIC before granting only the intended role. All schemas explicitly revoke CREATE from PUBLIC/application roles. Default privileges are explicitly set for the object-creating role before object creation and verified afterwards. All new authority/receipt tables use RLS plus FORCE RLS, but RLS does not replace least-privilege grants, safe ownership or removal of BYPASSRLS callers. No TRUNCATE to application roles. No role may SET ROLE into an owner. No owner role may inherit from service_role or an app role. Every SECURITY DEFINER function has fixed search_path and is audited for nested calls.

## 14. Historical reports and migration compatibility

The current Bridge snapshot has 11 completed tasks, five report batches still marked submitted, nine task metadata acceptances, nine successful accept activities and nine accept decision events across nine task IDs. Five of those accept events have a currently retained batch row; four reference batch IDs with no current batch row. Preserve all records exactly. Do not update batch.status merely to match task status, rewrite report bytes, backfill hashes as though they were calculated at submission, edit created_at/submitted_at, change submitter attribution or fabricate historical identity events.

These five accepted reports remain legacy/operator-attested evidence with the integrity level actually recorded. They are not Ed25519 attested and cannot be promoted retroactively. After owner-approved identity cutover and implementation, any report requiring a new cryptographic receipt must be explicitly re-submitted and reviewed through the new ledger-backed workflow, producing new post-cutover provenance. Existing report evidence remains readable and unchanged.

## 15. Parser, isolation and operational falsification matrix

The seventh review must evaluate whether each test is specified and whether available evidence actually passes. No test is implied to have been run by this draft.

Identity / Auth:
- exact approved roster and initial_bind; invalid/duplicate binding, concurrent first-head creation and replay denial;
- service_role and ordinary Auth user cannot mutate identity heads/history/profiles or self-enroll;
- revoke-before-action denies; action-before-revoke commits and stays historical; concurrent reassignment/submit/review serialization;
- API agent without Auth subject cannot be used as submitter/reviewer/signer; no invented Auth subject;
- exact runtime Auth credential class and Auth Admin capability in disposable project; no real user or secret exposure.

Locking / ledgers:
- verify B0–B11 global order across every writer, nested RPC, trigger and lease lifecycle operation;
- concurrent task/lease/batch/submit/review/accept/revoke operations with SERIALIZABLE isolation;
- 40001/40P01 bounded retry with same request ID; no partial writes; semantic conflicts do not retry;
- principal/connection pair mismatch rejected by composite FK;
- future-dated/fabricated activity, task status, metadata, leases or arbitrary event cannot create submission/acceptance;
- ledger, task/batch/lease projection, activity, event and outbox roll back as one unit;
- no self-review by same principal; return preserves exact historical submission and reason.

Envelope / cryptography:
- exact JCS bytes and Ed25519 signing-input vectors on both runtimes;
- signature excluded from unsigned_envelope canonical bytes; malformed, uppercase, wrong-length and altered raw64 reject;
- duplicate literal/escaped-equivalent keys reject before object materialization;
- invalid UTF-8, BOM, surrogate, unknown/missing/null fields, wrong types, unsafe integers, noncanonical UUID, invalid SHA hex and body >16,384 bytes reject;
- wrong Bridge ref, task/batch/digest, acceptance ID, profile binding, lease generation, key version and integrity level reject;
- invalid signature or unknown/revoked key creates no consumed proof or receipt.

Replay / key lifecycle:
- exact duplicate validation_id + identical full proof returns original ACK;
- every altered envelope/signature byte/key ID/version/source decision with same validation_id is conflict;
- concurrent exact first delivery produces one receipt and identical ACK;
- revocation commits first -> unseen new receipt denied;
- consumption locks/commits first -> later revoke waits; historical exact replay still ACKs after revoke;
- same logical receipt with a new validation_id is rejected; stable outbox ID is reused;
- rotation creates a new immutable version; historical key versions remain auditable but cannot sign new receipts after revocation.

Coordinator trust boundary:
- receipt_ingress cannot directly read/write tables or reach any owner through membership/SET ROLE;
- session_user/current_user are proven under actual chosen pooler/Hyperdrive mode;
- service_role and generic helper cannot write receipt_received, proof, key, receipt or event pointer;
- Vault is not used for ingress or signing secrets;
- writer failure rolls back proof consumption, receipt ledger, persistence result and event projection atomically;
- no report body, raw report part, prompt, service credential or private key crosses project boundaries or appears in logs/traces/browser bundles.

Free-tier and cost:
- verify actual Cloudflare account plan/billing and actual feature eligibility; usage_model null or a successful deploy is not evidence of Free/zero cost;
- run complete worst-case 16,384-byte HTTP-body path: strict parse, duplicate detection, JCS, Ed25519 verify, SHA-256 replay, exact custom LOGIN connection, one DB writer transaction and ACK;
- capture cold/warm p50/p95/p99 CPU, CPU max, database statements, request counts, concurrency, retry behavior and actual charge evidence;
- demonstrate Worker CPU <=10 ms per HTTP request and all actual account quotas under load;
- test exact custom LOGIN identity over the proposed Hyperdrive/pooler mode, TLS, rotation, disconnect, quota exhaustion and fail-closed behavior;
- any paid plan requirement, actual charge, quota ambiguity or CPU overrun blocks the USD 0 gate; no paid fallback or surprise billing.

## 16. Freeze, canary and current status

Freeze remains NO-GO until independent evidence proves all of the following:

1. Owner-approved identity roster/cutover; immutable history and per-subject serialization; API identity explicitly excluded or separately designed and approved.
2. Auth Admin credential acquisition path tested with exact runtime credential classes in a disposable project and isolated from app runtimes.
3. service_role has no authority mutation path through direct grants, membership, default ACL, SECURITY DEFINER wrapper, trigger, event helper or projections.
4. Composite identity pair binding and append-only submission/review/acceptance ledgers; transaction atomicity and global lock order proven.
5. Bridge signer isolation, immutable key governance, strict parser/JCS and exact cross-runtime Ed25519 vectors proven.
6. Coordinator receipt_ingress identity and writer boundary proven under real pooler mode; Vault and event projection hardened; residual Worker/bearer-credential trust explicitly accepted by owner.
7. Replay, key rotation/revocation races, SQLSTATE retry and all denial-path tests pass.
8. Complete Free-only 16 KiB / <=10 ms / USD 0 benchmark and billing evidence pass on the actual account.
9. ATLAS and CENTINELA independently issue GO for this exact draft plus supporting test evidence; any disagreement or NOT TESTED P1 remains NO-GO.

Canary is a separate later gate and is not implied by freeze. It requires synthetic data only, Bridge/Coordinator sandbox only, no production signing key, no real report body, one explicit owner-approved run, exact end-to-end proof/receipt readback, retry/rollback proof, monitoring and written authorization for that attempt.

Current live evidence at 2026-12-30:
- Coordinator dqbutacrhqqdlvcaheuh and Bridge sandbox qlquioytgeaokppljocr both ACTIVE_HEALTHY.
- Bridge: 4 principals/connections; 3 Auth-backed human_operator; one active api_agent without auth_user_id; 11 tasks completed; 0 active leases; 5 report batches remain submitted; 9 task metadata/accept-activity/accept-event records across 9 tasks, of which 5 have current batch rows and 4 do not.
- Bridge service_role retains DML on identity, task, event, lease and write-request projections; report batch/part tables have FORCE RLS and deny direct service_role DML. agent_review_submitted_task remains authenticated-only; service_role EXECUTE is false.
- Coordinator service_role has event DML and SELECT/DELETE on vault.decrypted_secrets; no secret values/names were read.
- PR #148 remains open/draft/unmerged at HEAD 60b09d28fd4c2fca97625674a42fd34e5813ea1b. CI #806 success (3 jobs), but it is not an end-to-end cryptographic receipt test.
- Ed25519 POC run 52675443097 passed 13/13 primitive/domain checks at HEAD 929be58c4d7966f2f61614cc3542af43ab421d0d. It does not implement the signer, verifier, parser/JCS, DB LOGIN, receipts or replay protocol.
- Pages preview's latest deployment is the Ed25519 POC preview; the canonical Pages production-branch deployment remains a separate Pages environment and is not scraper production. Actual Cloudflare plan/billing remains unverified.
- No Bridge receipt writer, signer/verifier Worker, custom LOGIN ingress, identity history, submission/review/acceptance ledgers or strict parser/JCS chain has been implemented or proven.

P2 progress remains 20%. Draft.7 is a candidate for seventh independent read-only review only. Current verdict remains NO-GO for freeze, implementation and canary.

## 17. Seventh independent review questions

Both reviewers must read the exact draft.7 event and its exact contract hash, not a prior paste or summary. Independently mark each control PASS / PARTIAL / FAIL / NOT TESTED with exact source evidence and a statement of what was actually inspected.

Required questions:
- Does exclusion of the active api_agent close the missing-subject identity ambiguity without silently changing its existing authority?
- Does immutable profile versioning remove the shared-profile-head race, and is the initial identity-head unique insert + subsequent lock correct under PostgreSQL concurrency?
- Is B0–B11 a complete total order for every Bridge writer, nested function, trigger, lease lifecycle and retry path? Are C0–C6 and the key revocation ordering internally deadlock-safe?
- Does SERIALIZABLE plus fixed locks and bounded 40001/40P01 retries preserve exact idempotency and fail-closed semantics?
- Does the exact unsigned_envelope field registry, signature separation, JCS byte definition, Ed25519 domain separator, raw64 encoding and 16 KiB cap remove every signature ambiguity?
- Are source_decision, validation_outcome and receipt_persistence_result separated and allowlisted without signing Coordinator-owned facts?
- Does the key-registry model and proof-consumption lock actually close the key-revocation TOCTOU while preserving only identical historical replay?
- Does the Auth Admin unresolved credential path remain correctly blocked without claiming an untested exploit? Is the disposable test safe and sufficient?
- Does the service_role / Vault / event projection / default ACL / PUBLIC EXECUTE / FORCE RLS matrix prevent generic credential or helper paths from creating a receipt?
- Is the receipt_ingress Worker trust boundary described honestly, including bearer-password compromise and the lack of database-native Ed25519 verification?
- Is the historical-batch handling consistent with the actual distinction between task accepted and batch status submitted?
- Can the full maximum-wire-size path actually be tested at USD 0 on the connected Free accounts, or is the plan/CPU/database-login evidence still absent?

Reviewers must not execute any dynamic attack, Auth Admin operation, SET ROLE, login, DML/DDL, credential access, Worker deployment, or canary. Report current gaps and safe next evidence needed. Final recommendation is NO-GO/GO conditional for freeze only; it never authorizes implementation, dispatch, merge, deploy or canary.


## 18. Draft.8 normative amendments — precedence over conflicting earlier text

This section is normative and supersedes any inconsistent language in §§2–17. Draft.8 remains CANDIDATE / NOT FROZEN / NOT IMPLEMENTATION-AUTHORIZED. It does not amend any live database, role, grant, Worker, Pages deployment, secret or task. The seventh-round reports were supplied as owner-uploaded files; the Coordinator assignment records remained prepared_not_dispatched. No Bridge runtime task, lease, report batch or authenticated operator execution is claimed.

### 18.1 Seventh-round decision and evidence provenance

ATLAS and CENTINELA both returned NO-GO for freezing draft.7. They agree on the main live blockers and independently identify additional specification gaps: B0 request ownership/replay semantics; PostgreSQL lock-read privileges; exact key-history lookup and revocation behavior; default ACL and owner handling; missing ordinary continuity-event writer; and historical acceptance-count discrepancy.

Source evidence:
- ATLAS uploaded report: file reference turn99file0; SHA-256 8eb13f88e6996b049413e81f725f7baaa97e089682d4f40523ba71b789b84b25; 47,961 bytes; 687 lines.
- CENTINELA uploaded report: file reference turn99file1; SHA-256 3fc05f12885c0f336eb2bf0343b43055fe5ac603212d89e5536e7b79013eb3de; 18,315 bytes; 228 lines.
- CENTINELA's full report event exists in Coordinator: d82fb5d3-56d4-44c0-9bc7-d0baac7d39ec. ATLAS did not persist an event under its read-only interpretation; its uploaded file is the owner-supplied source record.
- Both assignments remain prepared_not_dispatched in Coordinator. Reports are owner-supplied review evidence, not authenticated Bridge task submissions.

### 18.2 Historical acceptance baseline corrected — nine accepts, five current batches

The Bridge baseline must distinguish:
- 11 completed tasks;
- 9 task metadata records with accepted review state;
- 9 successful accept activities;
- 9 decision/accept events across 9 task IDs;
- 5 currently retained rows in agent_report_batches, all still status=submitted;
- 5 of the 9 accept events whose report_batch_id joins to a current batch row;
- 4 of the 9 accept events whose batch_id has no current row.

The four missing batch rows are legacy references only. Do not reconstruct them, invent report bytes/digests, backfill batch rows, rewrite timestamps, reattribute actors or convert legacy evidence into cryptographic receipts. “Five accepted histories” is not an accurate total. Use “five currently manifest-backed acceptances” only when explicitly describing the current batch join; otherwise state nine acceptance records with the five/four split.

The five current batches retain status=submitted while their tasks are completed. Preserve this distinct historical state; do not normalize it with UPDATE.

### 18.3 Existing supervisor HMAC gateway — outside P2, not strictly read-only

The active scrapercreator_supervisor_service api_agent remains excluded by default from P2. The exclusion does not revoke, remove, disable or otherwise change its current identity or gateway.

The live public.agent_supervisor_shadow_gateway is SECURITY DEFINER and has anon EXECUTE. It validates an HMAC request and supports list_submitted, read_report and record_shadow:
- list_submitted returns task/report metadata;
- read_report can return report body content to the HMAC caller;
- record_shadow stores a shadow decision plus event/activity telemetry.
It does not accept or alter the task's formal review/acceptance state and is not the P2 signer or receipt writer.

Correct characterization: “outside the receipt protocol; shadow-only with report-read and telemetry/shadow writes; no formal task-state acceptance authority”. Do not call it database-read-only. No supervisor key or report body was read.

The helper private.agent_supervisor_get_hmac_secret is SECURITY DEFINER and is called by the shadow gateway; it reads the relevant secret from Vault internally. Direct service_role EXECUTE on this helper is false; direct service_role EXECUTE on the public gateway is false; anon EXECUTE on the gateway is true. Separately, Bridge service_role has direct SELECT and DELETE on vault.decrypted_secrets. Under the compromised-service_role threat model this is an independent P1 Vault exposure surface that may include supervisor HMAC material. No Vault value/name was read and no exposure was demonstrated. The api_agent exclusion does not mitigate that Vault privilege.

Before freeze, record the gateway/Vault risk as a separate cross-cutting owner decision. Do not alter the gateway or secret in this amendment.

### 18.4 B0 request idempotency — stable Auth-subject ownership

B0 is defined exactly for human Bridge RPC writers:
- Request owner is the Auth subject from the validated JWT via auth.uid(), before resolving that subject to a principal, connection, role or capabilities.
- Immutable idempotency key is (auth_user_id, request_id). request_id is canonical UUIDv4. A UNIQUE constraint enforces the pair.
- The first B0 row stores operation_name, canonical request_payload_sha256, created_at and the immutable minimal response/response digest after the operation commits. Operation and payload digest are part of request identity.
- service_role, anon, an absent JWT subject and the excluded api_agent cannot use the human B0 path. No fallback to connection_id, principal_id, agent_key, service_role or caller-supplied Auth subject exists.
- On duplicate B0 key, compare Auth subject, operation name and exact canonical payload digest. Any difference is conflict. Same committed operation/payload returns only the original minimal response; do not rerun identity resolution, mutate state or re-execute the action.
- Replay response is retrievable only by the same authenticated Auth subject. A different Auth subject cannot learn or reuse another subject's result.
- A subject whose agent identity was subsequently revoked may retrieve its own exact already-committed minimal response, but replay conveys no current capability and cannot execute a new protected operation. If the JWT is invalid, no replay is served.
- A request failing before the authority transaction commits leaves no successful response row. Retry reuses the same request_id and byte-identical operation/payload. Semantic conflicts never become success.

B0 precedes B1 without relying on mutable principal/connection projections. Coordinator receipt ingestion is separate and continues to use C0 keyed by validation_id.

### 18.5 Lock-read helpers for identity and key-head rows

PostgreSQL requires both SELECT and UPDATE privilege on at least one column for SELECT ... FOR SHARE and SELECT ... FOR UPDATE. Do not solve this by granting broad UPDATE on identity or signer-key authority rows to submission, acceptance or receipt writer roles.

Use narrow, non-public SECURITY DEFINER lock-read helpers:
- private.lock_agent_identity_head_for_share(auth_user_id uuid), owned by a dedicated NOLOGIN/NOSUPERUSER/NOBYPASSRLS agent_identity_lock_owner;
- private.lock_receipt_signer_key_head_for_share(bridge_project_ref text, signer_key_id text), owned by a separate NOLOGIN/NOSUPERUSER/NOBYPASSRLS receipt_key_lock_owner.

Each helper:
1. Selects and locks exactly one row FOR SHARE inside the caller's already-open authority transaction.
2. Returns only minimum immutable identifiers/version/status.
3. Performs no INSERT, UPDATE, DELETE, TRUNCATE, DDL, role change or dynamic SQL.
4. Has fixed search_path and explicitly revoked PUBLIC/anon/authenticated/service_role EXECUTE.
5. Grants EXECUTE only to the specific outer writer owner(s) requiring it.
6. Never starts or commits a separate transaction.

A nested helper's row lock remains held until the outer writer transaction commits/rolls back. Calling the helper as a separate HTTP/RPC request and then invoking a writer later is forbidden. Writers receive no direct UPDATE privilege on identity/key head tables. No application role may become a helper/table owner by membership or SET ROLE.

This remains design-only; helpers, grants and lock retention have not been implemented or tested.

### 18.6 Bridge B2/B3 lease lifecycle order

B0–B11 applies to claim, heartbeat, renew, release, submit, review, accept, return_for_revision, identity changes and outbox writes:
- Every lease lifecycle operation locks the task row at B2 FOR UPDATE before the exact lease row at B3 FOR UPDATE.
- claim locks task then lease/upsert; renew and release must also lock task then lease before checking/changing fencing state.
- A helper locking only the lease cannot be called before the task lock by any path that later acquires B2.
- Include nested functions, FK checks, unique-index conflict paths and triggers in the lock graph.
- A suffix-only operation is permitted only if it will not later acquire an earlier class in that transaction. Otherwise acquire B2 first.
- Live private.agent_assert_task_lease locks only the lease FOR UPDATE. Current renew/release RPCs invoke it without an earlier explicit task lock. Those current routines do not satisfy the target B2→B3 order and must be redesigned before implementation approval.

No live change is made here.

### 18.7 SERIALIZABLE mechanism and retry ownership

For PostgREST RPC writers, draft.8 chooses the documented per-function setting:
- Each authority-mutating Bridge/Coordinator writer is declared with PostgreSQL function configuration SET default_transaction_isolation TO 'serializable'.
- Read back pg_proc.proconfig and verify effective current_setting('transaction_isolation') = 'serializable' from inside the same RPC.
- Verify the deployed PostgREST/Supabase version and impersonated-role behavior. If the actual gateway does not apply the per-function setting, use an approved role-level setting or explicit transaction entrypoint. Do not claim serializable from source comments.
- Do not issue SET TRANSACTION after the RPC's first query; isolation must be effective at transaction start.
- The HTTP/RPC caller owns retries. On SQLSTATE 40001 or 40P01 only, retry at most three total attempts with the exact same Auth subject, request_id, operation and byte-identical payload, using bounded exponential backoff+jitter between transactions.
- SQLSTATE must remain machine-readable. Semantic conflict, authorization denial, stale lease, invalid signature or revoked key is not retried.
- Rollback/idempotency tests must prove at most one durable effect and no partial state.

PostgREST documents per-function transaction isolation settings; PostgreSQL documents the restrictions on changing transaction characteristics after the first query:
https://docs.postgrest.org/en/v14/references/transactions.html
https://www.postgresql.org/docs/17/ddl-priv.html
https://www.postgresql.org/docs/17/sql-select.html

The actual live gateway setting remains NOT TESTED until a rollback-only sandbox RPC readback.

### 18.8 Explicit signer-key versions, lockable eligibility head and read-only lookup

Coordinator key governance consists of:
- private.receipt_signer_key_versions: immutable rows keyed by (bridge_project_ref, signer_key_id, key_version), storing exact 32-byte Ed25519 public key, SHA-256 fingerprint and owner approval reference.
- private.receipt_signer_key_heads: exactly one current eligibility/head row keyed by (bridge_project_ref, signer_key_id), with current_key_version, state and last_history_event_id. This is the concrete C1 lock target.
- private.receipt_signer_key_history: append-only provision/activate/rotate/revoke events, binding prior/new version and head. Revoked key IDs are never reactivated/reused; rotation creates a new ID/version. Uniqueness is scoped to Bridge project_ref; ID is case-sensitive.

A separate receipt_key_reader LOGIN is used only by the verifier Worker for a narrow lookup routine receipt_api.lookup_signer_key(bridge_project_ref, signer_key_id, key_version). It has no DML, ownership, membership, SET ROLE path, Vault access or receipt-ingest EXECUTE. Lookup returns only public key, fingerprint, immutable key version, owner-approval reference and current eligibility. Historical versions remain readable when revoked so old proofs can be verified cryptographically. This role cannot write or reactivate keys.

The key-head lock helper from §18.5 is the only route for receipt_writer_owner to obtain FOR SHARE on current eligibility. receipt_key_owner revokes/rotates through an owner routine with FOR UPDATE on the same head. No membership to receipt_ingress, receipt_key_reader, service_role, anon or authenticated.

Worker replay/revocation sequence:
1. Look up the exact historical public-key version named by the signed envelope. Do not reject solely because it is now revoked; verify the signature against that immutable historical key.
2. After successful cryptographic verification, call the writer with exact envelope/signature and proof digest.
3. C0 checks an already-consumed validation_id first. Exact proof/envelope/signature/logical binding returns byte-identical historical ACK without current eligibility check; mismatch conflicts.
4. For unseen validation_id, C1 locks current key head and rejects a key not currently eligible.
5. A new validation_id for an already-consumed logical Bridge tuple fails the unique logical receipt constraint.

Thus a revoked key allows only verification and ACK of an already-consumed identical proof; it never authorizes a first-time receipt after revocation.

### 18.9 Durable Coordinator ACK schema

Coordinator stores one immutable ACK object on first receipt insertion. Canonical fields:
- ack_version exactly "1";
- validation_id;
- receipt_id;
- bridge_project_ref;
- task_id;
- report_batch_id;
- proof_replay_sha256;
- original_persistence_result exactly "inserted";
- receipt_event_id;
- persisted_at_ms.

ack_sha256 is SHA-256 over RFC 8785 JCS UTF-8 bytes of the ACK object without ack_sha256. Store exact canonical ACK bytes and digest. Exact replay returns those original bytes/digest unchanged; do not rewrite original_persistence_result to duplicate_exact. Per-attempt validation_outcome may be duplicate_exact, but it is not substituted into the immutable ACK. Any mismatch returns conflict and no success ACK.

Bridge outbox marks delivery acknowledged only after checking validation_id, logical receipt tuple and proof_replay_sha256 against the response. ACK does not change Bridge task, batch, review or acceptance state. It is a derived Coordinator persistence receipt only. HTTPS transport assumed; no cross-project SQL transaction exists.

### 18.10 Canonical authorization-profile fingerprint

Capability names must be unique lowercase ASCII and match ^[a-z][a-z0-9._-]{0,127}$. Reject duplicates before sorting; do not silently deduplicate. Sort by unsigned bytewise ASCII lexicographic order. Canonical object:
{"capabilities":[sorted unique strings],"profile_id":"<canonical UUIDv4>","profile_version":<non-negative safe integer>}
Serialize with RFC 8785 JCS, UTF-8 encode, then SHA-256 exact bytes. Result is authorization_profile_sha256. Profile row is immutable. Capability change creates a new profile_id/version and owner-approved identity assignment event. Historical profile rows cannot be changed/deleted/truncated/reinterpreted.

### 18.11 Ordinary Coordinator event writer separate from receipt writer

Revoking service_role direct DML on private.agent_continuity_events breaks current SECURITY INVOKER private.record_agent_continuity_event, which inserts events and updates private.agent_continuity_state. Draft.8 therefore requires two independent writers:
- coordinator_event_writer_owner: NOLOGIN/NOSUPERUSER/NOBYPASSRLS owner of a narrow ordinary continuity-event SECURITY DEFINER writer. It may append only an explicit allowlist of normal coordination event types and update ordinary last_event_id in the same transaction. It unconditionally rejects receipt_received/reserved receipt event types.
- receipt_writer_owner: only owner allowed to write receipt ledger row and receipt_received projection after successful C0/C1 proof consumption.

Coordinator REY service may invoke ordinary continuity writer for normal project memory, but has no direct event-table DML and no receipt-writer EXECUTE. Ordinary writer accepts no receipt_id/proof digest and cannot update/delete events. Readers requiring receipt validity must consult protected receipt ledger, never infer it from event type/last_event_id.

Current CHECK excluding receipt_received remains until a separately approved atomic sandbox migration installs both writers, ledgers, guards, grants, RLS/FORCE RLS and state-pointer semantics. No existing helper is modified by draft.8.

### 18.12 Vault and credential custody

Coordinator and Bridge both currently grant service_role SELECT and DELETE on vault.decrypted_secrets. No Vault value, secret name, password or key was read. Under compromised-service_role threat:
- Never store receipt_ingress, receipt_key_reader, verifier-worker, signer-private-key or P2 bearer credentials in Vault while this privilege exists.
- Existing Bridge supervisor HMAC/Vault path is a separate unresolved P1 boundary. Compromised service_role with direct Vault SELECT could potentially read values; this is not proof of a leak. Do not claim the supervisor gateway is retired or secured just because it is excluded from receipts.
- Any future credential storage path requires separate audit of access control, owner, readers, deploy permissions, rotation, monitoring, alerting and incident response. Cloudflare Worker secret binding is not automatically safe; verify exact account/role access model first.
- receipt_ingress remains bearer authority. If compromised, it can invoke narrow writer without Ed25519 verification. PostgreSQL does not independently verify signature. Owner must explicitly accept the residual trust after tests show no alternate writer, direct table privilege, owner membership, SET ROLE, PUBLIC EXECUTE, generic helper or trigger bypass.

### 18.13 Default ACL, PUBLIC EXECUTE and creator identity

Live catalog evidence:
- Bridge public-schema defaults for postgres and supabase_admin are broad: new functions default EXECUTE to anon/authenticated/service_role; new tables default DML to those roles; sequences are broad.
- Coordinator public-schema defaults differ by creator: postgres is narrower; supabase_admin remains broad. PostgreSQL default PUBLIC EXECUTE on new functions also needs explicit revoke.
- These observations are for queried public schemas. Do not infer same ACL in private or future receipt_api without querying.

Before any future DDL, identify and assert actual migration current_user. In the same migration transaction, before object creation, set ALTER DEFAULT PRIVILEGES for every possible creator role in target schema, revoking defaults from PUBLIC, anon, authenticated and service_role as applicable. Immediately after object creation explicitly REVOKE ALL on tables/sequences/functions from PUBLIC, anon, authenticated and service_role, then grant only object-matrix permissions. Commit only after catalog assertions prove tables, columns, sequences, functions, schemas, owners, memberships and default ACL. Missed creator or unexplained PUBLIC privilege is hard stop.

Nineteen public SECURITY DEFINER RPCs were observed with service_role EXECUTE in Bridge. This does not prove all nineteen bypass actor/capability checks. Audit each function and nested call graph. Preserve positive control: agent_review_submitted_task remains authenticated-only and service_role EXECUTE false. Supervisor shadow gateway is a separate anon/HMAC endpoint, not among those 19 service_role grants.

### 18.14 Logging, telemetry and operational boundaries

Signer, verifier, key lookup and receipt writer must not log/trace:
- complete HTTP request bodies;
- unsigned_envelope;
- signatures, private keys, passwords, JWTs or credential-bearing headers;
- report text/parts/prompts.

Logs may contain only allowlisted non-secret identifiers, outcome codes, request/validation IDs, latency/CPU/database metrics and correlation IDs. Sanitize exceptions; never serialize inputs. Cloudflare Worker and Supabase function/database logging configuration and sample logs require review before canary. No “no leaks” claim until settings/samples are reviewed without reading secrets.

### 18.15 Eighth-review and freeze gate

Freeze remains NO-GO until:
1. B0 implemented with Auth-subject ownership and exact same-subject replay.
2. Identity/key FOR SHARE lock helpers hold locks through outer transaction without granting writers direct UPDATE.
3. Bridge claim/renew/release/submit/review/accept/return lock graph follows B0–B11 including task-before-lease.
4. Writers use effective SERIALIZABLE through actual PostgREST path; machine-readable 40001/40P01 and caller-owned bounded retries.
5. Verifier has exact historical public-key lookup; key head/version/history and no-reuse constraints exist; revoked historical replay and new-consumption denial pass.
6. Durable canonical ACK stored and exact replay returns byte-identical original ACK.
7. Ordinary Coordinator event writer works while direct event-table DML denied; it cannot emit receipt_received; receipt writer separate and atomic.
8. Bridge supervisor HMAC/Vault exposure owner-dispositioned; Vault credentials remain prohibited.
9. Default ACL hardening applied before object creation for each migration creator; all 19 Bridge service_role RPC grants reviewed individually.
10. 9/5/4 historical acceptance count reconciled without rewriting evidence.
11. Auth Admin exact runtime credential class tested in disposable project; Worker/ingress credentials and logs governed.
12. Actual USD 0 / 16,384-byte / <=10 ms / quota / custom LOGIN / pooler proof passes.
13. ATLAS and CENTINELA independently review exact draft.8 event/hash. No implementation, dispatch, merge, deploy or canary follows automatically.

The eighth review is strictly read-only. Tests requiring writes, Auth Admin, SET ROLE, direct LOGIN, concurrency, DDL, DML, ACL/RLS, secrets or Worker deployment require a later exact and separately authorized scope. P2 remains 20%; general maturity remains 38%.

## 19. Eighth independent review questions

ATLAS must independently falsify B0 ownership/replay, FOR SHARE lock helpers and privilege scope, Bridge task→lease ordering, PostgREST per-function SERIALIZABLE, profile hash serialization, key lookup, ACK and historical count.

CENTINELA must independently falsify the receipt trust boundary, revoked-key replay, receipt_key_reader/receipt_ingress separation, Vault exposure, supervisor HMAC gateway scope, 19 SECURITY DEFINER/service_role grants, creator-specific default ACL closure, ordinary continuity writer, log minimization and zero-cost assumptions.

Both reviewers must:
- read the exact draft.8 event/hash;
- distinguish verified live evidence from design-only proposals and NOT TESTED items;
- return PASS/PARTIAL/FAIL/NOT TESTED per control with section and evidence;
- not run dynamic attacks/tests;
- not create Bridge tasks, leases, batches or claims;
- preserve P2 at 20%;
- issue NO-GO if any P1 or material NOT TESTED remains.
