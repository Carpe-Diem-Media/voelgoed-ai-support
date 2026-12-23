# Chatwoot test inbox recovery

VGAS-002 / Plane VGAS-13 exercises one fixture inbox and one published
assistant revision. The TEST fixture configures the qualified installation,
account, inbox, conversation and verified staff team. Use synthetic IDs from
the fixture and current `support_operator` sessions. DEV and production keep
the Chatwoot adapter disabled. Oban is manual in TEST and queues and plugins
are disabled in the application configuration.

F07 / VGAS-8 still needs deployed Chatwoot evidence under amendment A-010.
Before staff use or activation, verify the CE tag and digest, signed Agent
Bot event coverage and retry semantics, inbox and bot association, token
privileges, verified history ordering and pagination, public message
correlation and channel reply capability. Verify the explicit open operation,
staffed routing, transport deadlines and the number of actual wire attempts.
Record what proves a no-effect failure. Obtain authorization for the staging
inbox, credentials, staff access and copy. Confirm the operational limits
and alert destination with the owner.

## Operator triage

1. Use `VoelgoedAi.Support.reconciliation_projection/2` with the current
   support-operator session and internal session UUID. Record the intent UUID,
   correlation UUID, purpose, state, attempts and safe reason. If the receipt
   exceeded its original 45-second deadline, triage it for staff. The system
   does not start an automatic handoff for that receipt.
2. If the handoff is pending or failed, keep the session inhibited. Check the
   qualified conversation, current status and staff team in Chatwoot. An
   authorized operator can take over or route the conversation in Chatwoot.
   The application never resolves or reopens the conversation.
3. If delivery is UNKNOWN, disable automatic work for the affected scope and
   preserve the intent and its first uncertainty reason. Do not redrive the
   deliver job or send its content manually as a retry. The recovery worker
   reads back operation evidence. Absence in history, an equal reply body, a
   timeout and an HTTP 403 after POST all leave the outcome uncertain.
4. A confirmed reply needs the exact destination, bot sender, public message,
   positive external message ID and the operation reference. A handoff needs
   a fresh observation of the conversation open in the intended staff team.
   A resolved conversation does not fulfill the open handoff goal.
5. If verification is exhausted, leave UNKNOWN visible or use
   `VoelgoedAi.Support.abandon_delivery/3` with the current operator session,
   the internal delivery UUID and `:acknowledge_uncertainty`. Abandonment
   preserves the uncertainty and writes an audit event in the same
   transaction. Never edit the ledger directly. Use
   `VoelgoedAi.Support.return_to_bot/2` only after staff explicitly return
   control, the adapter freshly verifies the bot assignment and there is no
   open delivery intent. Eligible new receipts start new work.

Keep customer text, signed request bodies, authorization headers and
credentials out of diagnostic notes and fixtures.

## Recovery jobs and rollback

In TEST, exercise the jobs by internal ID through Oban manual mode.
`Workers.Sweep` accepts a run or delivery UUID for an individual deadline
check. Its empty-argument job scans bounded sets of receipts, runs and
intents whose jobs may have been lost. This scan and the idle scan only run
in TEST. Staging enables scheduled-job promotion and has no periodic orphan
scan. Registering Cron against the current release would call a no-op. The write worker has one attempt per
job, and the database preserves the dispatch authorization across job
replacement. After a lease expires, a claim with no dispatch marker may
return to PENDING. A claim with a committed marker becomes UNKNOWN and can
only be read back or closed by an authorized operator.

If application safety is uncertain, disable automation, use authorized
Chatwoot administration to route to the staffed queue and preserve the
database and audit records. Prefer disabling and a forward fix. Schema
rollback removes receipt and delivery history and is limited to disposable
rehearsals. Start restored environments disabled and review open intents
before restoring any worker execution.

A fresh read and a local dispatch check still leave time for a human
assignment or resolution to change remotely. An authorized request may
reach Chatwoot after a local disable. Keep operation assisted-only unless
F07 establishes an acceptable remote contract and the release owner
approves the remaining risk.


## Proposed operator procedure for the isolated F07 test

Master Gate must approve this procedure before activation. It applies to one
staffed synthetic conversation in account 2 and inbox 2. Run one synthetic
receipt at a time in a supervised window of at most 15 minutes. Name the
on-call operator and confirm they can take over in Chatwoot and disable staging
automation before opening the window. Confirm the test conversation and bot
2 association are the only resources that may participate.

1. Capture the synthetic message ID and use a read-only staging database
   session to follow its receipt, session, run, delivery and Oban jobs. Match
   the installation, account, inbox and conversation on every lookup. Inspect
   only IDs, states, deadlines, lease expiry, dispatch marker presence and
   job status. Review at submission and at least every 15 seconds until
   terminal. Keep the window to one receipt and at most one outbound intent.
2. Treat a missing receipt after a successful callback, a nonterminal row with
   no live job, a missed deadline, an expired claim or UNKNOWN as a failed
   rehearsal. Disable automation for the staging binding and end the window.
   The staffed operator takes ownership of the test conversation. Keep the bot
   detached outside the approved window. Preserve the ledger and record the
   affected internal IDs and safe reason.
3. With automation inhibited and the original deadline elapsed, have the
   authorized release operator use existing per-ID recovery actions on that
   isolated target. Use `Recovery.run_deadline/1` for nonterminal runs and
   `Recovery.delivery_deadline/1` for pending or expired sending intents.
   An expired send with a committed dispatch marker becomes UNKNOWN.
   Trace an orphaned receipt through its original ID and have staff triage it
   after its original deadline. Never submit it again. Reconcile UNKNOWN by
   bounded readback or authorized audited abandonment as described above.
   If any access, scope or safe terminal outcome cannot be established, keep
   staging disabled and escalate. Preserve uncertain and terminal outcomes.

This procedure trades automatic recovery for staffed abort and closure of a
single synthetic rehearsal. Broader activation requires a separate decision
on runtime recovery.

## Staging deployment approval checklist

- Use the exact reviewed, green VGAS release digest with the separate
  `vgas-staging` Compose project and isolated staging database. Confirm the
  database target, back it up, and apply the reviewed migrations with the
  emergency override asserted and automation disabled. Verify readback and
  keep the existing production release and database outside the operation.
- Use the existing account 2, Website inbox 2, widget 2 and bot 2. Verify the
  bot is detached and record the deployed Chatwoot image platform and
  `RepoDigests` with an authorized read-only inventory. Registry inspection
  of `docker.io/chatwoot/chatwoot:v4.20.0` returned index
  `sha256:224bac350a1a627120ac6500d6b6d509cbd3ef9bb57803bb935c631b47555836`
  and linux/amd64 manifest
  `sha256:9c1ccec126b76670b05e6e772363755aeb650c651e64134ec69e4295fc596e3e`.
  Match the actual deployed platform manifest or require an attested build
  from the reviewed source. The published manifest alone cannot establish
  deployed identity.
- Verify the existing approved TLS route from Chatwoot to the dedicated
  `/webhooks/chatwoot/<installation_ref>` endpoint, including hostname and
  trust chain, source restriction and raw body preservation for signature
  verification. Keep the backing port private. Use a verified HTTPS origin
  for outbound GET and POST. If the existing routing cannot provide these
  properties, leave deployment blocked pending a routing decision.
- Confirm scoped history GET credentials, separate Agent Bot POST credentials
  and the signing key are available through the root-only staging environment
  file. Record only credential references. Confirm the authorized staff
  bootstrap, binding and control activation procedure, named fallback operator
  and private test conversation with the owner. Attach or activate the bot
  only after separate approval.
- To roll back, assert emergency disable, detach the test bot with authorized
  Chatwoot administration, and stop the staging release. Preserve the
  database, backup and audit trail. Keep ambiguous sends UNKNOWN. Use the
  previous release only after verifying schema compatibility with staging
  disabled. Do not revert the schema against enabled staging configuration.

## F07 private operator command (A-017)

Use only on the isolated staging VM. The owner approved Chatwoot user 1
for account 2 and inbox 2. A verified session in the Chatwoot UI alone
does not authorize a command. The operator enters their personal Chatwoot
access token at a hidden prompt on a trusted, non-recorded terminal.
Never send it to an agent, put it in arguments or store it in a file.
It can access other accounts. The verifier uses only the fixed HTTPS
profile and account 2 inbox membership GETs. It checks confirmed user ID,
active account, administrator role and membership on each command.
A demotion or revocation after verification can race that one command.
Revoking the operator does not turn off an already enabled binding.

### Install while inhibited

1. Build the reviewed source with `docker build --build-arg VGAS_BUILD_F07=true`
   and an isolated staging tag and context. Record its separate digest.
   The default release omits the command even with runtime flags set.
   Use a dedicated empty staging staff namespace. Never reuse the database
   for Entra bootstrap. Keep the bot detached and emergency disable asserted.
2. On the VM create a root-owned 0700 directory
   `/var/lib/vgas-staging/f07`. Create its `run` subdirectory mode 0700
   owned by the release UID 65534. Mount only this subdirectory read-write at
   `/run/vgas-f07`. Generate a dedicated 32-byte binary key with the OS
   random source inside the protected parent as `operator.key`, readable
   by UID 65534 (0400). Mount this file read-only at
   `/run/secrets/f07-operator`. Never reuse Chatwoot credentials as the key.
   Only the trusted verifier, release and infrastructure operator may
   access it. Anyone with the key and socket can authorize a command.
3. Install the reviewed [verifier](../../scripts/f07/f07_operator.py)
   root-owned inside the protected parent. Use the existing private
   staging listener. Set `VGAS_F07_OPERATOR=true`, staff auth false,
   and the staging adapter true only in this isolated build. Supply the
   three separate protected transport credentials. Use installation and
   credential refs `vgas-f07`, account/inbox/bot 2, fallback team 1,
   batch and both per-minute limits 1, template `vgas-f07-v1`, and the
   exact fixed text `VGAS staging test received. No action is required.`
   Keep the emergency override asserted until the staffed procedure.
4. Run `python3 -I /var/lib/vgas-staging/f07/f07_operator.py prepare`
   once. The verifier signs the selected operation and a fresh local socket
   challenge. The application rejects expired commands and never issues a
   browser session. Preparation requires an empty staff table and disabled
   control. It provisions the pinned identity, publishes the fixed revision
   and prepares the binding atomically. Activation and sign-in audits use
   the allowlisted reason and the Chatwoot identity, never verified OIDC.
   The global control stays disabled. Use `status` after preparation.

### Staffed window and rollback

With the operator present, verify `disable` and confirm the persistent
control, emergency latch and epoch by qualified readback. Use the same
command path with the final argument changed. Check the infrastructure
stop procedure before clearing the runtime emergency override. A restart
with that override asserted latches the control again. Only an audited
disable clears the latch. Run `enable` only within the approved window
above. The time limit is supervised, not an automatic shutoff. A command
timeout has unknown outcome. Check the persisted control before proceeding.

At closure, disable, detach and assert the override. If the verifier or
identity service fails, stop only the staging app immediately, detach the
bot and restart inhibited. Preserve the database and audit events. To
withdraw access, remove the operator flag and mounts and restore the
standard verified release with both authentication and adapter disabled.
No schema rollback is required. F08 still requires Entra qualification.

### Permanently revoke the F07 grant

The authorized infrastructure operator can revoke the local grant even
if Chatwoot is unavailable. Disable automation first. If that fails, stop
the staging app, detach the bot and restart with emergency disable asserted.
Verify that the control is disabled or persistently latched. With Entra
off, run this command from the protected VM release console.

```sh
docker exec vgas-staging-app-1 /app/bin/voelgoed_ai eval 'VoelgoedAi.Release.revoke_f07!()'
```

The command accepts no identity or role input. It locks the pinned grant
and the global control, increments the session generation and commits a
disabled audit event under the existing infrastructure identity
`staff-bootstrap`. Repeating it on the disabled grant has no further effect.
Verify the disabled row and audit event. Fresh proofs, including prepare,
must now fail. Removing the flag alone leaves the grant intact. No F07
command can re-enable a revoked grant. Preserve its history.
