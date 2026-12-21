# Fondation Connect relay: operations

The hosted service `services/account` (one Go binary, Azure Container Apps, infra in
`services/account/infra/main.bicep`) carries both the account API and the Fondation Connect
relay. The relay pairs each Mac (host socket, `GET /v1/relay/host`) with its phones and other
Macs (device sockets, `GET /v1/relay/connect`) and copies Noise frames it cannot read. This page
is what to watch, what to alert on, and how big the replica must be.

## Endpoints

| Path | Use | Answers |
| --- | --- | --- |
| `GET /livez` | Liveness probe | 200 while the process and the relay hub answer. Never touches the database, so a database incident never restarts the replica (which would drop every socket). |
| `GET /readyz` | Readiness probe | 200 when the database answers a ping within 2 s and shutdown has not begun. 503 `draining` once SIGTERM arrived, 503 `db_unavailable` otherwise. The body carries the relay counters and `db_ping_ms`. |
| `GET /healthz` | Same handler as `/readyz` | Kept because the Container Apps readiness probe points at it. |
| `GET /metrics` | Prometheus text format | Requires `Authorization: Bearer $METRICS_TOKEN` when `METRICS_TOKEN` is set. Set it in production (Key Vault secret, like `mail-test-key`): the ingress is public. |

Readiness and the single replica: the relay keeps sockets in memory and the bicep pins
`minReplicas = maxReplicas = 1`. A database outage longer than the probe's failure threshold
takes that one replica out of the ingress, so live sockets that need no database are cut too.
If database blips become a real cause of relay outages, point the readiness probe at `/livez`
and keep `/readyz` for dashboards and alerts.

## Metrics

Every series is an aggregate. No account, host, device, token or raw path is ever a label:
HTTP series use the matched route pattern (`GET /v1/hosts/{id}`), unknown paths fold to
`unmatched`, unknown methods to `unknown`.

| Series | Type | Meaning |
| --- | --- | --- |
| `fondation_relay_hosts_online` | gauge | Host sockets logged in |
| `fondation_relay_devices_online` | gauge | Device sessions (one per device socket, each tied to one host) |
| `fondation_relay_host_connects_total`, `fondation_relay_device_connects_total` | counter | Logins; their rate shows reconnect storms |
| `fondation_relay_host_offline_refused_total` | counter | Device logins to a host that is offline |
| `fondation_relay_auth_refused_total` | counter | Logins refused (bad token or signature) |
| `fondation_relay_rate_limited_total` | counter | Sockets closed for exceeding their byte budget (device 8 MiB/s, host 32 MiB/s) |
| `fondation_relay_slow_device_drops_total` | counter | Device sockets dropped because 1024 frames were queued for them |
| `fondation_relay_bytes_host_to_device_total`, `fondation_relay_bytes_device_to_host_total` | counter | Relayed bytes |
| `fondation_relay_draining` | gauge | 1 once shutdown began |
| `fondation_account_http_requests_total{module,method,route,status}` | counter | Requests; errors are `status=~"5.."` |
| `fondation_account_http_request_duration_seconds{module,method,route}` | histogram | API latency. Relay and guest routes (`/v1/relay/*`, `/g/*`) last as long as their socket: exclude them from latency queries |
| `fondation_account_http_requests_in_flight{module}` | gauge | Requests in progress, open sockets included |
| `fondation_account_push_sends_total{platform,kind,result}` | counter | Push sends; `platform` = `apns` or `fcm`, `kind` = `alert` or `live_activity` (APNs only), `result` = `sent`, `token_removed`, `refused`, `unreachable` |
| `fondation_account_apns_send_duration_seconds` | histogram | Time APNs took per send |
| `fondation_account_fcm_send_duration_seconds` | histogram | Time FCM took per send |
| `fondation_account_push_configured` | gauge | 1 when the APNs key is configured |
| `fondation_account_ready_failures_total` | counter | Readiness checks that failed on the database |
| `fondation_account_db_conns_total`, `_acquired`, `_max` | gauge | Database pool |
| `fondation_account_db_acquire_wait_seconds_total`, `fondation_account_db_empty_acquire_total` | counter | Time and count of waits for a free database connection |
| `fondation_account_goroutines`, `fondation_account_heap_inuse_bytes`, `fondation_account_memory_sys_bytes` | gauge | Process |
| `fondation_account_uptime_seconds`, `fondation_account_build_info{version}` | gauge | Revision in service |

Scraping on Azure: Container Apps does not scrape by itself. Either enable the managed
Prometheus add-on of Azure Monitor with a scrape job on `/metrics` (bearer token from Key
Vault), or run any Prometheus-compatible agent in the same environment.

## Logs

JSON lines (zerolog, `internal/logging`), one event per line, `message` in snake_case, never a
frame's content, a token or health data. The ones that matter for the relay:

| `message` | Level | Fields |
| --- | --- | --- |
| `relay_host_connected` / `relay_host_disconnected` | info | `host_id`, then `bytes`, `duration_ms` |
| `relay_host_refused`, `relay_device_refused` | info | `reason` |
| `relay_host_rate_limited` | warn | `host_id` |
| `relay_slow_device_dropped` | info | `device_id` |
| `relay_device_disconnected` | debug | `device_id`, `host_id`, `bytes`, `duration_ms` |
| `apns_unreachable`, `apns_send_refused` | warn | `device_id`, `status`, `reason`, `activity` |
| `apns_token_removed` | info | `device_id`, `status`, `reason` |
| `http_request` | debug (2xx/3xx), info (4xx), error (5xx) | `route`, `status`, `duration_ms`, `request_id`, `user_id`, `remote_ip` |

Log Analytics is capped at 0.1 GiB a day (`infra/README.md`). At launch the per-connect info
lines are the largest source: at about 400 bytes each, 0.1 GiB is roughly 250,000 connects a
day. Raise the cap or move `relay_host_connected` to debug before it is reached.

## Sizing

Measured on 2026-12-18 with the load test below (Apple Silicon Mac, relay in one process,
clients in another, every device exchanged 40 frames of 4 KiB through its host, then held
idle):

| Sockets (hosts + devices) | Go heap in use | Memory from the OS | Per socket | Goroutines per socket | Connect all |
| --- | --- | --- | --- | --- | --- |
| 3,000 (1,000 + 2,000) | 335 MiB | 581 MiB | 114 KiB heap, 194 KiB OS | 2.67 | 0.7 s |
| 6,000 (2,000 + 4,000) | 667 MiB | 1,039 MiB | 114 KiB heap, 175 KiB OS | 2.67 | 1.6 s |

Before the write buffers went to a pool (`WriteBufferPool`, this change) the same 6,000 sockets
held 154 KiB of heap and 245 KiB from the OS each. An idle replica uses about 20 MiB RSS. A
4 KiB frame crossed host to device and back in 6 to 9 ms on average (worst 27 to 50 ms) with
thousands of sockets exchanging at once.

Guidance, with about 200 KiB of memory per socket and a host that brings on average 2 devices
(so about 3 sockets, 600 KiB, per connected Mac):

| Container memory | Sockets at 70 % memory | Connected Macs (2 devices each) |
| --- | --- | --- |
| 0.5 GiB (today's bicep) | about 1,700 | about 550 |
| 1 GiB | about 3,500 | about 1,150 |
| 2 GiB | about 7,000 | about 2,300 |
| 4 GiB | about 14,500 | about 4,800 |

Memory is the limit before CPU for idle sockets (each costs one ping every 30 s). Traffic is
bounded per socket by the byte budgets above; watch CPU through the Container Apps metrics and
`rate(fondation_relay_bytes_*_total[5m])` during the first weeks and size CPU from that.

Horizontal scaling is not possible yet: a device must reach the replica that holds its host's
socket, so the bicep keeps exactly one replica. Scale up (memory) first. Past one replica,
hosts need a sticky route (for example hash of the host id at the ingress, or a lookup of the
host's replica) before `maxReplicas` can rise.

### Running the load test

```sh
cd services/account
RELAY_LOADTEST_HOSTS=2000 RELAY_LOADTEST_DEVICES=2 \
  go test -count=1 -run '^TestRelayLoad$' -v ./internal/relay/
```

It needs no database (test authenticator) and prints one `RELAY_LOAD` line. The client side
runs in a child process, so the numbers are the relay's only. Raise the open-file limit
(`ulimit -n`) above twice the socket count if the dials fail.

## Alerts to configure

Thresholds assume one replica; adjust after the first weeks of real traffic.

| Alert | Condition | Severity | First look |
| --- | --- | --- | --- |
| Replica down | `/livez` fails for 2 min, or `up == 0` on the scrape | page | Container Apps revision and restarts |
| Not ready | `/readyz` non-200 for 3 min | page | `db_unavailable`: database server and network; `draining` outside a deployment: a stuck shutdown |
| Relay emptied | `fondation_relay_hosts_online` drops by more than 50 % in 5 min outside a deployment | page | Restarts, ingress, TLS certificate |
| Reconnect storm | `rate(fondation_relay_host_connects_total[5m])` above 3 times its 1-day average | warn | Revision churn, ingress timeouts, a client release |
| Memory | `fondation_account_memory_sys_bytes` above 70 % of the container memory for 10 min | warn (page at 85 %) | Scale memory up (see Sizing) |
| API errors | `sum(rate(fondation_account_http_requests_total{status=~"5.."}[5m])) / sum(rate(fondation_account_http_requests_total[5m]))` above 2 % for 10 min | page | `http_request` lines at error level, by `route` |
| API latency | p95 of `fondation_account_http_request_duration_seconds{route!~".*(/v1/relay/|/g/).*"}` above 1 s for 10 min | warn | Database pool waits, Apple or GitHub sign-in latency |
| Database pool saturated | `increase(fondation_account_db_empty_acquire_total[5m]) > 0` and `db_conns_acquired == db_conns_max` for 5 min | warn | Slow queries, pool size |
| Auth refusals | `rate(fondation_relay_auth_refused_total[5m])` above 1/s for 10 min | warn | Token revocations, a broken client release, or someone trying tokens |
| Rate limiting | `increase(fondation_relay_rate_limited_total[15m]) > 10` | warn | Which `host_id` in `relay_host_rate_limited` |
| Slow devices | `increase(fondation_relay_slow_device_drops_total[15m]) > 50` | info | Mobile networks; the mux session resumes, so act only on a trend |
| Push failing | `sum(rate(fondation_account_push_sends_total{result=~"refused|unreachable"}[15m])) / sum(rate(fondation_account_push_sends_total[15m]))` above 10 % | warn | APNs key expiry, `apns_send_refused` reasons; split by `platform` for FCM |
| Push off | `fondation_account_push_configured == 0` in production | warn | Key Vault secret `apns-key-p8` |

## Deployments

A new revision gets SIGTERM: the hub marks itself draining (readiness 503), sends close code
1001 "relay restarting" to every socket, and the clients reconnect at once to the new revision.
Expect `fondation_relay_hosts_online` to dip and recover within a minute, and the reconnect
alert to stay quiet if it compares against a daily average. Deploy outside the busiest hours.
