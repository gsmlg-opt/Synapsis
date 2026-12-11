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
`Synapsis.Config.Store`. A device token is generated and encrypted before the
first connection. Each device binds a server address and a configured local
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
