<div align="center">

# bloodpool

A compact PostgreSQL connection pooler written in Blood.

[![License](https://img.shields.io/github/license/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/blob/main/LICENSE)
[![Stars](https://img.shields.io/github/stars/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/stargazers)

</div>

## What is this?

Bloodpool accepts PostgreSQL clients on loopback, authenticates them, and shares bounded pools of authenticated PostgreSQL backends per `(user, database)` key. It supports session, transaction, and statement pooling, prepared-statement tracking in transaction mode, TLS in both directions, common client authentication methods, per-database upstream mappings, an admin database, Prometheus metrics, live auth/config reload, and multi-upstream failover.

> **Warning: pre-alpha experimental project for local development only.** It is not production hardened, not audited, and not a security boundary. Client and upstream listeners are restricted to loopback IPv4 (`127.0.0.1`) unless `metrics_host = "0.0.0.0"` is explicitly configured for the metrics endpoint. Credentials live in the local TOML config. Tested with pinned PostgreSQL 18.7 and Blood 0.0.22.

## Features

### Pooling and protocol

- PostgreSQL wire protocol 3.0; simple query, extended query, COPY, LISTEN/NOTIFY, and prepared statements.
- `pool_mode = "session" | "transaction" | "statement"`.
- Per-`(user, database)` pool limits, global backend limit, FIFO waiter queue, wait timeout, and idle backend expiry.
- Per-database upstream mappings (`[[databases]]`): exact or wildcard (`*`) client database names map to an upstream database, optional fixed upstream user/password, optional port, and optional per-database failover list; unrelated client database names use the global upstream.
- Safe backend reuse: transaction-mode backends are released on `ReadyForQuery('I')`, with protocol-safe cleanup and a `DISCARD ALL`-equivalent reset sequence that also restores `application_name = 'bloodpool'`; dirty sessions are discarded.
- Client idle timeout and idle-in-transaction timeout.
- Prepared-statement tracking/rewrite for transaction mode with LRU capacity `max_prepared_statements`; `DEALLOCATE`/`DISCARD ALL` handled without leaking stale statements.
- Startup parameters `application_name`, `client_encoding`, and `options` forwarding, plus configurable `ignore_startup_parameters`.
- Synthetic client cancel keys routed to the real upstream cancel request; routed-cancel backends are discarded after the session.
- Ordered multi-upstream connection failover and health probing across loopback `host:port` entries.

### Authentication and TLS

- Client `auth_type = "cleartext" | "md5" | "scram-sha-256" | "trust"`.
- `auth_query` mode with dedicated `auth_user` / `auth_password` lookup against PostgreSQL.
- Upstream authentication by trust, cleartext password, or SCRAM-SHA-256 (RFC 5802/7677, no channel binding).
- Client TLS modes `disable`, `allow`, `prefer`, `require` with certificate/key configuration.
- Upstream TLS modes `disable`, `require`, `verify-ca`, `verify-full` with CA and server-name verification.

### Operations

- Admin database (`admin_db` + `admin_users`) with `SHOW POOLS`, `PAUSE`, and `RESUME`.
- Prometheus HTTP endpoint on `metrics_host:metrics_port` exposing `bloodpool_clients_active`, `bloodpool_backends_active`, and `bloodpool_paused`.
- `SIGHUP` live reload of user credentials, `auth_query` credentials, admin allow-list, and log level.
- Graceful `SIGTERM`/`SIGINT` shutdown with a bounded grace period.
- Stderr logs with level filtering; passwords, SQL text, and auth payloads are not logged.

### Not supported

- Hostnames, DNS, IPv6, non-loopback listener/upstream addresses, or Unix sockets.
- GSS encryption, SCRAM channel binding, PAM/certificate client authentication, replication protocol, or CopyBoth (`W`) streaming.
- Daemonization, multi-process/multi-threaded execution, hot reload of listener/TLS/pool-size settings, or production hardening/auditing.

## Feature parity matrix

Feature parity is measured by `scripts/parity_probe.py`, which exercises each capability against the real binary and a pinned PostgreSQL container. Weights emphasize transaction pooling, prepared statements, authentication, TLS, and operational features expected of modern poolers. `feature_score = 100 * passed_weight / total_weight`.

| Area | Probe checks | Weight | Status |
|---|---|---:|---|
| Session pooling | `session_basic`, `session_reset`, `upstream_scram`, `cancel_route`, `graceful_shutdown`, `copy_protocol`, `extended_protocol`, `wait_timeout`, `server_health_recovery` | 46 | Supported |
| Transaction pooling | `txn_config`, `txn_release`, `txn_error_cleanup`, `txn_disconnect_cleanup`, `txn_extended` | 76 | Supported |
| Statement pooling | `statement_config` | 4 | Supported |
| Prepared statements | `prepared_txn` | 30 | Supported |
| Client authentication | `auth_scram_client`, `auth_md5_client`, `auth_trust_client` | 54 | Supported |
| Auth delegation | `auth_query` | 24 | Supported |
| Client TLS | `client_tls_require` | 26 | Supported |
| Upstream TLS | `upstream_tls_verify` | 22 | Supported |
| Timeouts | `client_idle_timeout`, `idle_transaction_timeout` | 24 | Supported |
| Admin console | `admin_show`, `admin_pause_resume` | 26 | Supported |
| Live reload | `sighup_reload` | 22 | Supported |
| Metrics | `metrics_http` | 16 | Supported |
| Multi-upstream failover | `multi_upstream_failover` | 20 | Supported |
| Startup parameters | `startup_params` | 16 | Supported |
| Database mappings | `database_mapping` | 18 | Supported |
| **Total** | **31 probes** | **424** | **100%** |

Competitor comparison is intentionally quantitative: the same weighted feature suite defines the parity target, and `scripts/compare-poolers.sh` measures performance for Bloodpool, PgBouncer, PgDog, Pgpool-II, and Odyssey on the same host. This avoids unverified checkbox claims about other projects.

## Performance comparison

Measured with pinned images on one Linux host (6 CPUs), loopback, same `pool_size=10`, `max_client_conn=100`, `max_server_conns=50`, upstream SCRAM-SHA-256, client `pgbench -M prepared` (scale 1, 10 clients, 10 jobs), session mode. Values are medians over 7 runs of 3 s after 1 s warmup; pooler CPU is microseconds per transaction from process CPU time:

```bash
POOLER_BIN="$PWD/bloodpool" POOLER_CPU_LOG=/tmp/bp-cpu.tsv \
  scripts/compare-poolers.sh --poolers bloodpool,pgbouncer,pgdog \
  --runs 7 --duration 3 --warmup 1 --scale 1 --clients 10 --jobs 10 \
  --results-out /tmp/bp-bench.tsv --markdown-out /tmp/bp-bench.md
```

| Pooler | Steady TPS | Churn TPS | Steady CPU µs/tx | Churn CPU µs/tx |
|---|---:|---:|---:|---:|
| **bloodpool** | 3307.6 | 744.9 | 133.3 | **626.1** |
| pgbouncer | 2998.5 | 594.7 | **125.7** | 795.6 |
| pgdog | 2743.6 | 540.8 | 202.3 | 1275.9 |

On the same host and workload, `perf_ratio = 1.1519` (paired-median Bloodpool throughput ratio against the strongest competitor), `perf_steady_ratio = 1.1519`, `perf_churn_ratio = 1.2314`, `cpu_steady_ratio = 0.9909`, and `cpu_churn_ratio = 1.2753`; `feature_score = 100.0000` (31/31 probes, 424/424 weight) against the same suite. Bloodpool beats both poolers in steady and churn throughput, uses less pooler CPU per transaction than PgBouncer and PgDog during churn, and is within about 1% of PgBouncer on steady-state CPU (0.99x) while using about 1.70x less than PgDog.

Interpretation limits: single-host loopback and one pinned PostgreSQL server; absolute throughput is hardware-dependent. Use `--baseline` for regression comparisons. Ratios are objective regression signals, not portable constants.

## Requirements

- Linux x86_64 with glibc 2.27 or newer.
- [mise](https://mise.jdx.dev/) with the toolchain in `mise.toml` (Blood 0.0.22 and Clang 23.1.7).
- Docker for PostgreSQL integration tests, parity probes, and benchmarks.
- Host `psql` and `pgbench` are not required; scripts run them inside the PostgreSQL image.

## Quick start

```bash
mise trust mise.toml
mise install
mise exec -- blood check
mise exec -- blood lint
mise exec -- blood test
mise exec -- blood build bloodpool.main -o ./bloodpool
```

Start PostgreSQL 18.7 with the pinned image:

```bash
docker run --rm --name bloodpool-pg \
  -e POSTGRES_PASSWORD=bloodpool_test \
  -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
  -e POSTGRES_DB=postgres \
  -p 127.0.0.1:5432:5432 \
  postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579
```

Copy the example config and run the pooler:

```bash
cp bloodpool.example.toml bloodpool.toml
./bloodpool --config bloodpool.toml
```

Connect through the pooler on port 6432:

```bash
docker run --rm --network host -e PGPASSWORD=bloodpool_test \
  postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 \
  psql "host=127.0.0.1 port=6432 user=postgres dbname=postgres sslmode=disable" \
  -c "SELECT 1"
```

Stop the pooler with `Ctrl-C` or `SIGTERM`. Credentials in the example config are throwaway local values.

## Project structure

```text
scripts/
  parity_probe.py       weighted feature-parity probe against real PostgreSQL
  compare-poolers.sh    objective benchmark against direct, PgBouncer, PgDog, Pgpool-II, Odyssey
  integration-test.sh   end-to-end PostgreSQL integration suite
  bench.sh              direct/pooled pgbench smoke benchmark
authquery.blood         auth_query lookup
config.blood            TOML configuration validation
config_tests.blood
main.blood              CLI and startup
pool.blood              pool state, waiters, reset lifecycle, cancel routing
pool_tests.blood
prepared.blood          prepared-statement tracking/rewrite
protocol.blood          wire framing/startup messages
protocol_tests.blood
relay.blood             bounded bidirectional relay and reuse checks
scram.blood             SCRAM-SHA-256 server/client helpers
scram_tests.blood
server.blood            serve loop, reload, shutdown, fd dispatch
server_state.blood      shared connection/server state, TLS storage, fd slot map
server_io.blood         nonblocking socket reads/writes and timing helpers
server_transport.blood  TLS handshake/stream transport and TLS state methods
server_watch.blood      poll registration, owner lookup, event logging
server_connection.blood flush, close, and disconnect lifecycle
server_auth.blood       startup/auth handshake and client waiting state
server_backend.blood    backend acquisition, connection, release, and failures
server_client.blood     active client relay and admin command handling
server_lifecycle.blood  accept, listener, signals, and timers
server_metrics.blood    Prometheus metrics endpoint
upstream.blood          nonblocking upstream connect/startup/auth/TLS
```

The client-to-upstream path:

```mermaid
flowchart LR
    C["psql / pgbench"] -->|"PostgreSQL wire 3.0"| S["bloodpool server"]
    S --> P["pool + wait queue"]
    P --> R["bounded relay + prepared cache"]
    R --> U["upstream session"]
    U --> PG["PostgreSQL 18.7"]
```

## Documentation

| Resource | Description |
|---|---|
| [`bloodpool.example.toml`](bloodpool.example.toml) | Annotated configuration example with every key |
| [`scripts/parity_probe.py`](scripts/parity_probe.py) | Weighted feature-parity checks |
| [`scripts/compare-poolers.sh`](scripts/compare-poolers.sh) | Objective multi-pooler benchmark |
| [`scripts/integration-test.sh`](scripts/integration-test.sh) | End-to-end PostgreSQL integration suite |
| [`package.blood`](package.blood) | Blood package manifest and dependencies |
| [`AGENTS.md`](AGENTS.md) | Repository notes for agent-assisted development |
| [`LICENSE`](LICENSE) | MIT license text |

## CLI

```text
./bloodpool [--config PATH]
./bloodpool --help
./bloodpool --version
```

- `--config PATH` selects the TOML config; default is `bloodpool.toml` in the current directory.
- `--help` prints usage and exits 0 without reading config.
- `--version` prints `bloodpool 0.1.0` and exits 0 without reading config.
- Unknown options or extra positional arguments print usage to stderr and exit 2.
- Config validation errors exit 2; runtime startup errors exit 1; graceful shutdown exits 0.

## Configuration

See [`bloodpool.example.toml`](bloodpool.example.toml) for every key with comments. Unknown keys and wrong types are errors. Config errors never include passwords.

| Key | Default | Behavior |
|---|---|---|
| `listen_host`, `listen_port` | `"127.0.0.1"`, required | Client listener; only literal `127.0.0.1`; port `1..65535` and different from `upstream_port`. |
| `upstream_host`, `upstream_port` | `"127.0.0.1"`, required | Single upstream endpoint; only loopback. |
| `upstream_hosts` | `[]` | Optional ordered list of `127.0.0.1:port` failover endpoints; overrides single upstream when non-empty. |
| `pool_mode` | `"session"` | `"session"`, `"transaction"`, or `"statement"`. |
| `auth_type` | `"cleartext"` | Client auth: `"cleartext"`, `"md5"`, `"scram-sha-256"`, or `"trust"`. |
| `auth_query`, `auth_user`, `auth_password` | `""` | Optional auth lookup query; requires both lookup credentials. |
| `admin_db`, `admin_users` | `""`, `[]` | Admin database name and allow-listed usernames; `admin_db` requires non-empty users. |
| `metrics_host`, `metrics_port` | `"127.0.0.1"`, `0` | Metrics HTTP endpoint; host `127.0.0.1` or `0.0.0.0`; `0` disables. |
| `client_tls_mode`, `client_tls_cert_file`, `client_tls_key_file`, `client_tls_server_name` | `"disable"`, `""`, `""`, `"localhost"` | Client TLS `disable|allow|prefer|require`; cert/key required when enabled. |
| `upstream_tls_mode`, `upstream_tls_ca_file`, `upstream_tls_server_name` | `"disable"`, `""`, `"localhost"` | Upstream TLS `disable|require|verify-ca|verify-full`; CA required when enabled. |
| `pool_size` | `10` | `>= 1` and `<= max_server_conns`; per-key backend cap. |
| `max_client_conn` | `100` | `>= 1`; maximum accepted clients. |
| `max_server_conns` | `50` | `>= 1`; global backend cap. |
| `max_prepared_statements` | `0` | `>= 0`; transaction-mode prepared statement cache capacity (`0` disables caching/rewriting). |
| `wait_timeout_ms` | `5000` | `> 0`; queue wait timeout. |
| `idle_timeout_ms` | `300000` | `>= 0`; idle backend expiry; `0` disables. |
| `client_idle_timeout_ms` | `0` | `>= 0`; idle client session timeout; `0` disables. |
| `idle_transaction_timeout_ms` | `0` | `>= 0`; idle-in-transaction timeout; `0` disables. |
| `ignore_startup_parameters` | `[]` | Startup parameter names accepted and ignored. |
| `connect_timeout_ms` | `5000` | `> 0`; upstream connect/startup/auth timeout and client startup/auth timeout. |
| `shutdown_timeout_ms` | `10000` | `> 0`; graceful shutdown grace period. |
| `log_level` | `"info"` | `error`, `warn`, `info`, `debug`. |
| `[[users]]` | required | Non-empty array of `{ name, password }`; unique 1..63-byte UTF-8 names and 1..1024-byte UTF-8 passwords, NUL-free. |
| `[[databases]]` | `[]` | Optional non-empty array of `{ name, upstream_host?, upstream_port?, upstream_database?, user?, password?, upstream_hosts? }`; unique names, exact match before `*`; `user` and `password` must be set together; upstream database defaults to the client database name except `*` (which defaults to passthrough); upstream_hosts/port must differ from `listen_port`. |

`SIGHUP` reloads `users`, `auth_query` credentials, `admin_users`, and `log_level`; authentication type, listener, TLS, pool, timeout, and `[[databases]]` mapping settings require a restart.

## Testing and benchmarks

```bash
mise exec -- blood test
mise exec -- blood check
mise exec -- blood lint
./scripts/integration-test.sh
python3 scripts/parity_probe.py --help
POOLER_BIN="$PWD/bloodpool" scripts/compare-poolers.sh --poolers bloodpool,pgbouncer,pgdog,pgpool,odyssey
```

- `scripts/parity_probe.py` starts isolated pooler instances, checks all 31 weighted features, and prints per-check PASS/FAIL plus `METRIC feature_score`.
- `scripts/compare-poolers.sh` starts pinned PostgreSQL, PgBouncer, PgDog, Pgpool-II, and Odyssey containers, runs pgbench `steady` and `churn` workloads in rotating target order, validates zero failures and backend counts, and emits a Markdown report and TSV results. Keep `JOBS == CLIENTS` for `pgbench -M prepared` when `CLIENTS` exceeds `pool_size`.
- `scripts/integration-test.sh` covers sessions, auth failures, reuse/reset state, pool-key isolation, load, prepared statements, wait timeout, idle expiry, cancellation, mid-transaction disconnect, COPY, upstream failure, and graceful shutdown.

## Protocol and design notes

- Backends are keyed by `(user, database)`. Session mode holds a backend for the whole client session; transaction mode returns it at `ReadyForQuery('I')`; statement mode returns it after the statement completes.
- Authentication is separate in each direction: clients authenticate to Bloodpool, then Bloodpool authenticates to PostgreSQL with configured upstream credentials.
- Synthetic cancel keys map client `BackendKeyData` to upstream keys; upstream keys never leave the pooler.
- Safe reuse requires clean relay state: no pending query or `Sync`, no unsynchronized extended-protocol state, no active COPY, and last `ReadyForQuery('I')`. Reset runs a `DISCARD ALL`-equivalent statement sequence and restores `application_name = 'bloodpool'` before reuse.
- Relay framing is incremental and bounded by per-direction high/low watermarks; maximum typed frame payload is 64 MiB.
- Blood code is written from scratch using Blood std and the first-party `toml` package. No external pooler source was copied.

## Contributing

Keep changes focused, run `blood check`, `blood lint`, `blood test`, and the parity probe when behavior changes, and update docs/tests with user-visible changes.

<a href="https://github.com/ditwrd/bloodpool/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=ditwrd/bloodpool" alt="Contributors" />
</a>

## License

MIT licensed. See [`LICENSE`](LICENSE).

---

<div align="center">

[![Star History Chart](https://api.star-history.com/svg?repos=ditwrd/bloodpool&type=Date)](https://star-history.com/#ditwrd/bloodpool&Date)

</div>
