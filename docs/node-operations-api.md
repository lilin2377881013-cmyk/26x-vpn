# Node operations API and script contract

The API listens on `http://127.0.0.1:8080`. Admin reads require an admin
session cookie. Admin mutations also use the existing `X-CSRF-Token`.
Owner and operations can mutate nodes. Support can read nodes and usage.

| Method and path | Behavior |
| --- | --- |
| `POST /api/v1/admin/nodes` | Run `26x-node add` and return 201 with `{ok, node}` after the node is registered. |
| `GET /api/v1/admin/nodes` | Run `26x-node list --json` and return its JSON. |
| `GET /api/v1/admin/nodes/{code}` | Return `{node}` with endpoint metadata and the active credential user count. |
| `PUT /api/v1/admin/nodes/{code}` | Save `name`, `region_code` and `capacity_limit` and return `{ok, node}`. Code and endpoints identify the existing deployment. |
| `DELETE /api/v1/admin/nodes/{code}` | Run `26x-node remove CODE --json` in up to 60 seconds. |
| `GET /api/v1/admin/nodes/{code}/health` | Run `26x-node health --node CODE --json` in up to 60 seconds. |
| `GET /api/v1/admin/nodes/{code}/traffic` | Run `26x-node traffic --node CODE --json`. |
| `POST /api/v1/admin/nodes/{code}/pause` | Run `26x-node pause CODE --json`. |
| `POST /api/v1/admin/nodes/{code}/resume` | Run `26x-node resume CODE --json`. |
| `GET /api/v1/admin/nodes/{code}/stats` | Run `26x-node traffic --node CODE --json` and return its totals plus up to 30 days of stored usage. |
| `GET /api/v1/admin/users` | Return `{items, limit, offset, hasMore}`. Supports `q`, `limit` and `offset`. |
| `GET /api/v1/admin/users/{id}/usage` | Return `{user, days, bytes_up, bytes_down, daily}`. Defaults to 30 days and accepts `?days=1` through `90`. |

The existing metadata-only form uses `POST /api/v1/admin/nodes/register`.
The existing overview uses `GET /api/v1/admin/nodes/records` for database
records. The new node list expects `list --json` to return `{ok, nodes:[...]}`
with `code`, `name`, `region_code`, `status`, `users` and `capacity_limit`
per row. `healthCheckedAt` is optional.

## Script I/O

The executable defaults to `/opt/26x-node/bin/26x-node`, overridable via
`NODE_COMMAND`. The API runs it as its system user and passes arguments
directly. No shell interprets the arguments.

On the systemd deployment, the executable and its dependencies must be
readable by the API service user. If the script writes its vault and logs
under `/opt/26x-node`, create those directories with the appropriate service
ownership and grant write access in a service drop-in:

```ini
[Service]
ReadWritePaths=/opt/26x-node/state /opt/26x-node/logs
```

- Deployment JSON accepts `code`, `name`, `region_code`, `host`,
  `ssh_port`, `ssh_user`, `ssh_password`, `capacity_limit` and `port`.
  The command is `add --code CODE --name NAME --region REGION --host HOST --ssh-pass PASSWORD --capacity COUNT --json`.
  Nondefault ports or SSH users add `--ssh-port`, `--ssh-user` or `--port`.
  Defaults are SSH port 22, SSH user root and VPN port 8443.
  The script registers its deployment in `nodes` and `node_endpoints`.
  The API waits up to 180 seconds. Concurrent API deployments return 409.
- The password is sent through the JSON request body, then passed to the
  CLI through its specified argument. It is excluded from API logs, database
  records, audit and responses. The script owns its mode-0600 vault file.
- Successful script results must exit zero and emit a JSON object with
  `"ok": true`. Run failures or `"ok": false` return an API error without
  returning raw script logs. Commands other than add may return their
  result fields directly.
- `remove` owns node retirement. `pause` and `resume` set the runtime
  and database states used by the client.
- `traffic --node CODE --json` reads the latest snapshot and returns
  `ok`, `node`, `users`, `traffic_used_gb` and `traffic_limit_gb`
  (nullable). The cron collection writes daily totals.

Migration 007 adds `nodes.ssh_port`, `nodes.ssh_user` and
`node_usage_daily(node_id, usage_day, bytes_up, bytes_down)`. Use byte
totals per UTC day and upsert by `(node_id, usage_day)`. User and device
totals use the existing `usage_daily` with `(device_id, usage_day)`.
Entries returned in `daily` contain `day`, `bytes_up` and `bytes_down`.
An absent day means no sample was stored.

Migration 008 records the selected endpoint on each regional connection
lease. The client shows one entry per supported region. On connect it sends
`region` with the lease request, and the API returns `endpointId`. The API
selects an enabled endpoint with an active credential for that device,
prefers healthy servers, then fewer active accounts and connections, and
allocates capacity transactionally. Each
physical server's `capacity_limit` counts distinct accounts with live
leases across its endpoints. Two devices from one account on the same
server use one seat. A blank limit is unlimited. Renewal keeps the same
endpoint. If the pool is full, the user can retry after a seat frees up.

Add a physical server using a unique code and the same region code to grow
the pool. Provision device credentials for that server before routing
devices to it. Older clients without regional leases do not use this
allocator. Deployments using the legacy managed endpoint that provisions
credentials after a lease continue to use the old path. Lease capacity is an API limit; enforcement for direct
connections with cached credentials depends on server-side provisioning
and revocation.

## Client endpoints and credentials

`GET /api/v1/nodes?deviceId=UUID` returns the active subscription's node
list in `items` for an owned, unrevoked device. The older bootstrap
endpoint continues to return the same payload.

`GET /api/v1/devices/UUID/credentials` returns
`{items: [{endpointId, connectionProfile}], credentialsProvisioned, connectionLeases}`.
Only profiles usable by that device are included. Both endpoints require
the signed-in user's session.

For `grant`, create a distinct VLESS UUID per device credential and
activate it on the node before marking the database record active. An
authenticated admin can store it through
`POST /api/v1/admin/devices/{id}/node-credentials` with
`endpointId`, `credential`, `flow` and `fingerprint`. If the script writes
directly, use the existing AES-256-GCM format. The `v1` ciphertext is the
12-byte nonce followed by ciphertext and tag. Associated data is
`26x/node-credential/v1/DEVICE_UUID/ENDPOINT_UUID`. Plaintext is JSON with
`credential`, `flow` and `fingerprint`. Store encrypted bytes in
`credential_ciphertext` and set `key_version='v1'`. The raw UUID is never
a database column value. For revoke, remove the credential from Xray and
mark the record revoked. Preserve managed rows owned by the API reconciler.

The four initial endpoints have a profile for the registered macOS test
device. Independent credentials on the regional nodes are issued by the
operator's grant script.

## Trial and checkout

Public registration creates the account and its 15-minute subscription in one
transaction. The window starts at registration. Signing in or registering a
device uses the existing deadline. The retired anonymous trial endpoint
returns `403 registration_required`. Registered accounts read their current
`planCode` and `subscriptionEndsAt` through authenticated `GET /api/v1/me`.

Trial connections use an assigned Hong Kong regional endpoint and a lease
bounded by the trial deadline. A verified purchase activates the paid plan.

`POST /api/v1/me/checkout` requires a user session and CSRF token. Its
JSON request is `{"planCode":"standard-30d"}`. The API validates the plan
against the active priced catalog and currently returns
`503 payment_unavailable`. Integrate the payment provider in this handler
using server-side prices and grant a subscription after verified payment.

## Support inbox

Apply migration 010 and deploy the API and web app. Authenticated app users
can submit messages to `POST /api/v1/me/support`. The admin inbox at
`/admin/support` shows the latest 100 submissions and notification status.

To enable Telegram alerts, create a bot via BotFather, start a private chat
with it, and set `TELEGRAM_BOT_TOKEN` and `TELEGRAM_SUPPORT_CHAT_ID` in
the server-side API environment. Restart the API. Alerts contain the ticket ID, message body and admin inbox link. The API saves messages before notification, and
retries unsuccessful alerts from the database queue.

## Traffic limits

Migration 012 adds per-user and per-node monthly traffic quotas and bandwidth
settings. Owners and operators can change them on the detail pages. Clearing a
quota means unlimited. Quotas count upload plus download for the UTC calendar
month using the daily usage tables. The API denies lease admission and renewal
when the account reaches its quota. The regional allocator skips nodes that
reached their quota and does not renew leases assigned to those nodes.

Migration 013 sets all existing accounts and the default to 20 Mbps (2.5 MB/s). User bandwidth can be set from 1 to 20 Mbps. The node
setting is an aggregate rate in Mbps, with an empty value meaning unlimited.
These two bandwidth values are stored as desired settings. The node operator
must apply them to the actual VPN traffic before they affect throughput.
During an active 15-minute registration trial, both account-level limits are
waived. Usage is still metered. The regional provisioner publishes the unlimited
bandwidth rule before activating a trial credential. An active paid subscription
takes precedence and uses the account's configured limits.

New trial connections prefer Hong Kong and use Japan when Hong Kong has no
eligible endpoint. The regional meter probes the VPN TCP port. Two consecutive
failures exclude an endpoint from trial routing until a probe succeeds. Disabled
endpoints and nodes at their configured monthly quota are also excluded.
Discovery returns the assigned endpoint's actual region. When Hong Kong recovers,
existing Japan sessions can finish there and new trial connections prefer Hong Kong.
Paid members requesting Hong Kong also use Japan while all Hong Kong endpoints
are unavailable or over quota. The allocator takes Japan's capacity lock and
applies the member's usual limits. A request for Japan remains in Japan.
Existing nodes without a collector writing daily totals cannot enforce quotas
based on measured usage. Older leases without an assigned endpoint do not
check a node quota.
