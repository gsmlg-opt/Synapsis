# Remembered Samgita Agent connections

Configure the Samgita address on `/samgita`, then select the configured Synapsis,
Codex or Sigma identity to expose. Each selection opens its own WebSocket to
Samgita `/app-server`. Confirm each new device in Samgita; project roles and
capacity remain configured there. Selecting one identity does not register other
Agents or grant them its permissions. The existing server-initiated connection
mode remains available under the optional server connection settings.

The inbound contract is available in Samgita v0.4.4. Synapsis uses the existing
`samgita_protocol` client for native initialization and project events, with
`HTTP.WebSocket` for transport and keepalive. It does not call REST `/connect`
after the inbound handshake, which would replace the socket's generation.

## Identity and connection lifetime

`Synapsis.Samgita.Devices` owns the persistent configuration through
`Synapsis.Config.Store`. By default each device generates and encrypts its token before
the first connection. With managed devices, the SecretHub Agent supplies
the token at connection time and no local token is generated. Each device binds a server address and a configured local
identity to one Samgita Agent UUID. Reconnect reuses the token and accepts a new
connection generation while retaining that Agent UUID. Public device projections,
UI state and logs exclude the plaintext token.

`SynapsisSamgita.Inbound` supervises a separate client for each selected identity.
New devices wait for confirmation before native initialization; management APIs
become available only after initialization completes. Network loss triggers
bounded backoff. Since Samgita v0.4.5, ingress restart (`1012`) and connection
expiry (`1013`) also reconnect automatically with the saved token. If a newer
generation replaces the socket (`4001`), Synapsis disables automatic reconnect
for that identity so the replacement keeps its connection. A policy rejection
(`1008`) also disables automatic reconnect. Samgita v0.4.4 uses `1008` for some
transient failures, which require manual reconnect on that version.

Disconnect preserves the device token. An explicit Reconnect uses the same token
and Agent mapping, including after a terminal close. A revoked token remains
subject to Samgita's rejection. Forget removes the token and retires the local
device record.

## Events and operator actions

The data layer scopes inbox records by device and event identity. A durable
receive acknowledgment means the event has been stored, not that its Task has
completed. Duplicate delivery and status lookup use the same device scope.
The page preserves that scope when displaying events or marking them processed.

The Task view selects one identity at a time. Project sessions are scoped to that
device and connection, and Attempt actions verify device ownership. REST calls
use the selected device bearer and current connection UUID; they do not borrow
the legacy coordinator credential. Local Codex/Sigma processes continue to be
owned by Synapsis through their existing adapters.

## Coordinating a project across hosts

In Samgita, make a Synapsis Agent the project's enabled, responsible manager.
Give each executor the worker role and an assignee route for `task.assigned`.
For a filtered responsible route, subscribe to `manual.triggered`,
`attempt.started`, `attempt.progress`, `attempt.reported`, `attempt.expired`,
`attempt.effects_resolved`, `task.decision_recorded` and `task.transitioned`.
An empty type filter receives all event types.

On `/samgita`, choose **View tasks** for that manager and **Configure
coordination** for the project. Enabled local workers registered on the same
Samgita server remain eligible. Select any additional remote workers by their
Samgita Agent UUID. A disabled or forgotten local device cannot be selected as
a remote worker. The selection is saved per manager device and project. A
change affects future dispatches and leaves existing assignments in Samgita.

For a `manual.triggered` request the manager uses
a separate session without tools and validates one to ten subtasks against
eligible workers. It saves the plan and each command ID before creating and
assigning Tasks. It checks membership again before sending each new command.
An interrupted command needs its original receipt. An uncertain outcome stays
visible for reconciliation. Reconnecting never authorizes a second plan.

### Advancing one step at a time

**Task order** defaults to **All at once**. Choose **One at a time** in
**Configure coordination** to order new manual plans for this manager and project.
GitHub Issue delivery always uses a single source-bound task.
The manager saves the full plan once, then creates and assigns only the first
subtask. The project view shows the current step and the remaining workers.
Each worker needs enough information in its assignment to find shared outputs
across hosts.

Review and accept the current step in Samgita. A successful report or a review
alone leaves the next step waiting. Before each new command the manager checks
its current role, the active project, the open parent, worker eligibility and
every earlier assignment and acceptance. A hold, rejected or reopened task,
changed assignee or unavailable worker stops advancement. Resolve the issue in
Samgita or restore the selected worker. Synapsis never reassigns work or
accepts a task. It verifies the entire tree before reporting final acceptance.

Switching to **All at once** pauses existing sequences and applies parallel
dispatch to new plans. Switching back resumes checks for saved sequences.
Already issued commands and running work stay with Samgita. Existing parallel
plans keep their original order policy.

While the manager is connected, unfinished sequences check progress about
once a minute, even with the page closed. Acceptance events, reconnects and
settings changes prompt an earlier check. A restart restores checks from the
saved plan and command receipts. An unconfirmed write stops for reconciliation.
Three consecutive failed reads raise a warning. An open or running step with
no new progress for 15 minutes also needs attention. This interval matches
the Attempt execution deadline in Samgita v0.6.5. Quiet checks and repeated
progress text do not reset it. Silence never authorizes a retry. A step
waiting for human review does not trigger the inactivity warning.

### Opting a project into GitHub Issue delivery

Enable the verified repository mapping in Samgita and include `github.issues`
on the responsible manager's route. Register a separate local Sigma worker
on the same server and give it a `task.assigned` route. In Synapsis, configure
`:synapsis_samgita`'s `:issue_workspaces` for the repository. The entry's
`source_id` identifies the local Sigma configuration. The default map is
empty. A missing eligible worker leaves the request waiting.

Only a labeled Issue with a Samgita-issued pilot source can start this path.
The inbox and pending work commit together before acknowledgment. Startup
checks older pending receipts in pages. A background worker verifies project
authority and the current source, then reads the matching internal GitHub
delivery through its project mapping. It sends the planner the bounded Issue
title, body and eligible worker ID. The planner has no tools. It must return a
single task and quote an acceptance criterion present in the original body.
An ambiguous request needs human clarification.

The manager creates and explicitly assigns one source-bound Task. The server
enforces one active pilot Task per project. A busy project waits with backoff.
After assignment the manager reports delivery processing using a saved decision
and command ID. Recovery checks matching acknowledgments before resending that
same report. An interrupted plan or unconfirmed mutation requires reconciliation.
For pilot reports the manager reads the exact Attempt from Samgita and matches
artifact references to that Attempt. Review and acceptance remain with the operator.

### Following results and human review

Progress events prompt the manager to read the current Task. Transient read
failures get up to three retries and can resume on reconnect. **Refresh progress**
reads the selected tree using the current manager connection. It never creates,
assigns or accepts Tasks. Use it after a missed event or a route change.

The project view counts running Tasks, submissions awaiting review, accepted
subtasks and items needing attention. Reopened, blocked, failed or cancelled
Tasks and execution holds need attention. Review and acceptance are separate
operator decisions in Samgita. **All subtasks accepted** leaves the parent Task
under the operator's control.

Local execution reports can include the matching runtime references. On
Samgita v0.6.5 a remote worker's latest matching report exposes only
`summary`, `status` and `reference`, each limited to 2,000 UTF-8 bytes.
The manager associates evidence with the Task, assignee and Attempt and
discards stale observations. Missing report text cannot establish what the
worker did. Inspect the available artifact references and Task details.

### Sending progress to a chat

**Progress chat** defaults to **Off**. Choose an active, interactive text chat
belonging to the manager and save. Milestones include dispatch, new results,
items needing attention and acceptance. Ordered plans include the step number,
upcoming task and any action needed to proceed. Routine progress updates only change
the project view. A newer snapshot may replace an unsent update for the same
tree. A chat update quotes short report excerpts and starts no model turn.

The manager saves the latest notice and its delivery ID with the tree. Before
delivery it checks the project, manager and selected chat again. A busy chat
queues the message durably. The chat receipt distinguishes a queued message
from a committed one and suppresses duplicates after lost acknowledgements.
Disabling the destination or archiving the chat stops new submissions. Messages
already admitted to the chat remain owned by that session.

## Assigned Task execution

`task.assigned` events commit the device's inbox receipt and Task execution
reservation in one Concord transaction. Redeliveries retain the original
command IDs and execution phase. Samgita can query the receipt after a lost
response without triggering dispatch. On upgrade, Synapsis checks older pending
device assignments and fills in missing reservations. Before dispatch, the
runtime checks the current Task assignment, then performs session creation,
claim, start, progress and report with persisted command IDs.
Local thread/turn acknowledgments are only dispatch acknowledgments; successful
reporting requires an observed terminal runtime result.

The journal stores execution phases, the local runtime identity and encrypted
lease proof in Concord through the data layer. Only a record still in `queued`
may begin automatically after restoration. A lost response or interrupted started
execution becomes `recovery_required`; reconnect does not replay it. The selected
identity's Task view displays these records, including uncertain outcomes.
An independent execution guard monitors the manager and worker, retains the exact
local runtime handle and revokes the journal owner token on owner loss. Stale
workers cannot checkpoint with that token, and runtime cleanup does not depend
only on the failed worker's termination callback. A successful internal Agent
result also requires its child roster to have settled.

### Checking an interrupted operation

Use **Check operation status** on the selected device's execution row to read
the current Task and look up the interrupted command in Samgita's project
events. A matching command ID, actor, project and resource identifies the
committed operation. For example, a lost claim reply can be matched to its
original Attempt UUID. If the event is missing or the read fails, the operation
remains unconfirmed. The lookup sends only reads to Samgita.

**Rebind Attempt to this connection** is an explicit action for a known
Attempt on a newer connection of the same device. It requires a released local
worker, the previously recorded Attempt version and a saved owner proof.
Synapsis records the command ID and target connection before sending the
versioned request. Samgita checks ownership, the lease and the execution
deadline. After success, Synapsis records the new fence and refreshes the proof.
The local execution stays in `recovery_required`.

Lease renewal also rotates the proof. Synapsis marks the previous proof stale
before sending the renewal, then saves the new version and refreshed proof
together. An uncertain renewal or failed proof refresh leaves rebind unavailable.

If the rebind reply is lost, use **Check operation status**. Synapsis can
confirm the rebind from its exact `attempt.rebound` event and proof of current
ownership on the target connection. Finding an Attempt UUID after a lost claim
does not recover a proof that was never saved. A replacement connection cannot
fetch that former owner's proof.

## Verification limits

Loopback tests exercise real WebSocket framing, native negotiation and durable
event responses against a controlled protocol host. They do not establish live
operator confirmation, deployed server compatibility or real Codex/Sigma model
execution. These require a running supported Samgita deployment and the configured
local runtimes. Connection restoration must never be used as evidence that an
uncertain Task or mutation may safely be replayed.

## Pilot workspace and service credentials

Set `SYNAPSIS_ISSUE_WORKSPACES` to a JSON map keyed by the exact GitHub
owner and repository. The worker requires a dedicated, clean clone with a
real .git directory, a single HTTPS origin for fetch and push, and HEAD at
the pinned commit. The first execution creates `agent/<task UUID>`. Keep
this checkout on that branch for a correction. Provision a fresh checkout
for the next task after closing the previous one.

```json
{
  "pilot-example/pagination": {
    "source_id":"sigma-config-id",
    "path":"/srv/pilot/pagination",
    "regression":["/opt/pilot/sandbox-run","regression"],
    "test":["/opt/pilot/sandbox-run","suite"],
    "paths":["lib/","src/","test/"]
  }
}
```

The local Sigma configuration must point at a loopback protocol URL and
the same absolute repository path as the registered Sigma checkout. Provision
the two trusted launcher commands outside the checkout. The regression
launcher returns 1 only for the reproduced defect and 0 for success. Tool
and infrastructure errors need another exit code. Both launchers must
leave the checkout unchanged. Provide process, filesystem and network
isolation on the host. Only the worker should be able to change .git or
access the SecretHub socket or publisher identity. Workspace checks alone
do not create a sandbox.

Set `SYNAPSIS_SECRETHUB_REFS` with the exact `base_url`, `devices` entries
keyed by `agent:<local ID>` and `local_agent:<local ID>`, a `sigma` map
keyed by the local Sigma ID with `url` and `ref`, and a separate `github`
publisher reference. References contain `path`, `field` and optional integer
`version`. Set `SECRET_HUB_AGENT_SOCKET_PATH` for a nondefault Agent socket.
See Samgita's `docs/redesign/secrethub.md` for the matching configuration.
Use the existing pairing flow. Rotate managed values in SecretHub, then
reconnect the devices. Keep direct Sigma consumption of these events off.

To pause, disable the Samgita mapping policy first. Preserve the execution
journal and checkout. Inspect the task branch and existing PR against the
recorded SHA. Reconcile unknown effects before attempting another assignment.
A second attempt after rejection reuses the original task branch and PR.
