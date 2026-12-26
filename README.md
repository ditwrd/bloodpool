<div align="center">

<img src="assets/bloodpool-logo.svg" alt="bloodpool logo" width="380">

A compact PostgreSQL connection pooler written in Blood.

[![License](https://img.shields.io/github/license/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/blob/main/LICENSE)
[![Stars](https://img.shields.io/github/stars/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/stargazers)

</div>

## What is this?

Bloodpool accepts PostgreSQL clients on loopback. It authenticates each client with the client username and password. It shares bounded pools of authenticated PostgreSQL backends for each `(user, database)` key.

Pooling reuses a small set of database connections across many clients. Bloodpool supports three pool modes. Session pooling uses one backend for a full client session. Transaction pooling uses one backend for one transaction. Statement pooling uses one backend for one statement.

Bloodpool also supports prepared-statement tracking in transaction mode. A prepared statement is a named query template that PostgreSQL parses once. Other features are TLS in both directions, common client authentication methods, per-database upstream mappings, an admin database, and Prometheus metrics. Bloodpool also reloads authentication and configuration live and fails over across multiple upstreams. Failover moves new connections to the next upstream when one upstream fails.

> Warning: Do not use this project in production. It is pre-alpha, experimental, and for local development only. It is not hardened for production, not audited, and not a security boundary. Client and upstream listeners are restricted to loopback IPv4 (`127.0.0.1`). The metrics endpoint can use `0.0.0.0` when `metrics_host = "0.0.0.0"` is set. User credentials (username and password values) live in the local TOML configuration. The project is tested with pinned PostgreSQL 18.7 and Blood 0.0.22.

## Features

### Pooling and protocol

- Bloodpool uses PostgreSQL wire protocol 3.0. It supports simple query, extended query, COPY, LISTEN/NOTIFY, and prepared statements.
- `pool_mode = "session" | "transaction" | "statement"`.
- Pool limits apply for each `(user, database)` key. Bloodpool also supports a global backend limit, a FIFO (first in, first out) waiter queue, a wait timeout, and idle backend expiry.
- Per-database upstream mappings (`[[databases]]`) map exact or wildcard (`*`) client database names to an upstream database. Each mapping can set a fixed upstream user and password, a port, and a failover list. Unrelated client database names use the global upstream.
- Transaction-mode backends are released on `ReadyForQuery('I')`. The pool uses protocol-safe cleanup and a `DISCARD ALL`-equivalent reset sequence. The reset sequence also restores `application_name = 'bloodpool'`. Dirty sessions are discarded.
- You can set a client idle timeout and an idle-in-transaction timeout.
- Prepared-statement tracking and rewriting work in transaction mode. The LRU (least recently used) cache has capacity `max_prepared_statements`. `DEALLOCATE` and `DISCARD ALL` do not leak stale statements.
- Bloodpool forwards the startup parameters `application_name`, `client_encoding`, and `options`. You can set `ignore_startup_parameters`.
- Synthetic cancel keys map to the real upstream cancel request. Cancel keys are tokens that let a client cancel its query. The pool discards routed-cancel backends after the session.
- Ordered multi-upstream failover and health probing cover loopback `host:port` entries.

### Authentication and TLS

- Client login methods are `auth_type = "cleartext" | "md5" | "scram-sha-256" | "trust"`.
- `auth_query` mode uses a dedicated `auth_user` and `auth_password` lookup against PostgreSQL. The blocking lookup runs on a worker thread so other clients keep moving through the event loop.
- Upstream authentication uses trust, a cleartext password, or SCRAM-SHA-256 (RFC 5802/7677, without channel binding).
- Client and backend state transitions are explicit in `internal/lifecycle`, with effectful handlers emitting transition plans and effects.
- Client TLS modes are `disable`, `allow`, `prefer`, and `require`. A certificate and key file can be set for TLS.
- Upstream TLS modes are `disable`, `require`, `verify-ca`, and `verify-full`. Bloodpool can match the certificate against a certificate authority and the server name.

### Operations

- The admin database is set by `admin_db` and `admin_users`. It provides `SHOW POOLS`, `PAUSE`, and `RESUME`.
- The Prometheus HTTP endpoint on `metrics_host:metrics_port` exposes `bloodpool_clients_active`, `bloodpool_backends_active`, and `bloodpool_paused`.
- `SIGHUP` reloads user credentials, `auth_query` credentials, the admin allow-list, and the log level.
- Upstream cancel requests are forwarded by a dedicated worker thread; the main epoll loop only routes the synthetic cancel key and discards the affected backend.
- Graceful `SIGTERM` and `SIGINT` shutdown uses a bounded grace period. Workers receive stop jobs and join before listener cleanup.
- Stderr logs use level filtering. Bloodpool does not log passwords, SQL text, or authentication payloads.

### Not supported

- Hostnames, DNS, IPv6, non-loopback listener or upstream addresses, and Unix sockets.
- GSS encryption, SCRAM channel binding, PAM or certificate client authentication, the replication protocol, and CopyBoth (`W`) streaming.
- Daemonization, multi-process execution, and hot reload of listener, TLS, or pool size. Bloodpool itself is one multithreaded process: one epoll loop plus worker threads for blocking auth lookups and cancel forwarding.
- Production hardening and auditing.

## Feature parity matrix

`scripts/parity_probe.py` measures feature parity. It tests each capability against the real binary and a pinned PostgreSQL container. The weights emphasize transaction pooling, prepared statements, authentication, TLS, and operational features that modern poolers are expected to provide. The formula is `feature_score = 100 * passed_weight / total_weight`.

| Area | Probe cases | Weight | Status |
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
| Total | 31 probes | 424 | 100% |

The comparison with competitors is quantitative. The same weighted feature suite defines the parity target. `scripts/compare-poolers.sh` measures performance for Bloodpool, PgBouncer, PgDog, Pgpool-II, Odyssey, PgCat, and Pgagroal on the same host. This method avoids unverified feature claims about other projects.

## Performance comparison

These numbers use pinned images on one Linux host (Ubuntu 24.04.5, Linux 6.8.0-147-generic, x86_64, 6 CPUs: AMD EPYC, 11960 MiB RAM, Docker 29.9.3) over loopback. Every target uses `pool_size=10`, `max_client_conn=100`, `max_server_conns=50`, upstream SCRAM-SHA-256, and `pgbench -S -n` scale 1 with 20 clients and 20 jobs. Each pooler target is capped at 2 CPUs and 1024 MiB. Each value is one 90 s measured run after a 3 s warmup. Session steady uses `-M prepared` with 10 clients (the pool size); transaction/statement steady and all churn use `-M extended` with 20 clients. Pooler CPU is in microseconds per transaction from cgroup v2 `usage_usec` (Docker targets) or `/proc` process CPU ticks (host Bloodpool). Unsupported combinations are marked `—`.

```bash
AUTORESEARCH_POOLERS=direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal \
  bash autoresearch.sh
```

### Steady persistent clients

| Pooler | Session TPS | Session CPU µs/tx | Transaction TPS | Transaction CPU µs/tx | Statement TPS | Statement CPU µs/tx |
|---|---:|---:|---:|---:|---:|---:|
| direct | 3,290.0 | — | 5,446.9 | — | 5,572.8 | — |
| bloodpool | 2,740.9 | 177.7 | 2,756.9 | 174.3 | 3,475.2 | 149.6 |
| pgbouncer | 2,815.3 | 166.2 | 2,291.2 | 194.7 | 3,631.9 | 144.6 |
| pgdog | 3,212.1 | 230.2 | 2,585.7 | 258.3 | 3,015.5 | 246.9 |
| pgpool | 1,223.3 | 694.5 | — | — | — | — |
| odyssey | 2,668.1 | 269.4 | 2,406.4 | 346.1 | 2,977.9 | 304.2 |
| pgcat | 2,638.4 | 262.1 | 2,617.1 | 334.0 | — | — |
| pgagroal | 3,337.2 | 242.8 | — | — | — | — |

### Connection churn (`pgbench --connect`)

| Pooler | Session TPS | Session CPU µs/tx | Transaction TPS | Transaction CPU µs/tx | Statement TPS | Statement CPU µs/tx |
|---|---:|---:|---:|---:|---:|---:|
| direct | 128.1 | — | 111.8 | — | 119.3 | — |
| bloodpool | 1,351.6 | 492.4 | 1,360.2 | 505.3 | 1,395.6 | 500.6 |
| pgbouncer | 873.5 | 715.9 | 1,283.8 | 518.3 | 1,362.9 | 497.9 |
| pgdog | 705.6 | 1,426.9 | 1,333.0 | 849.9 | 1,224.3 | 953.8 |
| pgpool | 65.8 | 27,347.9 | — | — | — | — |
| odyssey | 1,115.7 | 993.2 | 1,049.6 | 1,074.4 | 1,300.7 | 958.1 |
| pgcat | 967.7 | 1,259.1 | 1,144.5 | 1,146.6 | — | — |
| pgagroal | — | — | — | — | — | — |

PgBouncer is the best external pooler on CPU per transaction in all six scenarios, so `autoresearch.sh` uses its CPU as the goal in each scenario: 166.2/715.9 (session), 194.7/518.3 (transaction), and 144.6/497.9 (statement) CPU µs/tx for steady/churn. On this baseline run, Bloodpool's minimum goal ratio is `market_cpu_goal_ratio = 0.9349` (session steady, 7.0% more CPU per transaction than PgBouncer). Bloodpool is below PgBouncer's CPU per transaction in session churn, transaction steady, and transaction churn, and within 3.5% in statement steady and 0.5% in statement churn. The feature score is `feature_score = 100.0000` (31/31 probes, 424/424 weight) for the same suite.

The shared host showed substantial run-to-run variance (start load average ~14), which is why the harness caps each pooler at 2 CPUs / 1024 MiB and scores CPU per transaction rather than raw TPS. The results use a single host, loopback, and one pinned PostgreSQL server; absolute throughput depends on hardware. Use `--baseline` for regression comparisons. Ratios are objective regression signals, not portable constants.

## Requirements

- Linux x86_64 with glibc 2.27 or newer.
- [mise](https://mise.jdx.dev/) with the toolchain in `mise.toml` (Blood 0.0.22 and Clang 23.1.7).
- Docker for PostgreSQL integration tests, parity probes, and benchmarks.
- Host `psql` and `pgbench` are not required. The scripts run them inside the PostgreSQL image.

## Quick start

Build Bloodpool with mise:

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

Copy the example configuration and run the pooler:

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

Stop the pooler with `Ctrl-C` or `SIGTERM`. The example configuration contains throwaway local credentials.

## Project structure

```text
workspace.blood         workspace members: root package plus internal/* packages
main.blood              CLI and startup
internal/
  authquery/            auth_query lookup and protocol exchange
  config/               TOML configuration parser and validation
  lifecycle/            pure explicit client/backend/server transition state machines
  pool/                 pool state, waiters, reset lifecycle, cancel routing
  relay/                bounded bidirectional relay and reuse tests
  scram/                SCRAM-SHA-256 server/client helpers
  upstream/             nonblocking upstream connect/startup/auth/TLS
  wire/                 wire framing/startup messages and prepared-statement cache
  server/
    server.blood        serve loop, worker pool wiring, reload, shutdown, fd dispatch
    server_state.blood  shared connection/server state, TLS storage, fd slot map
    server_io.blood     nonblocking socket reads/writes and timing helpers
    server_transport.blood TLS handshake/stream transport and TLS state methods
    server_watch.blood  poll registration, owner lookup, event logging
    server_connection.blood flush, close, and disconnect lifecycle
    server_auth.blood   startup/auth handshake and async auth_query completion
    server_backend.blood backend acquisition, connection, release, and failures
    server_client.blood active client relay and admin command handling
    server_lifecycle.blood accept, listener, signals, timers, shutdown
    server_metrics.blood Prometheus metrics endpoint
    server_workers.blood auth_query and cancel-forwarding worker threads
scripts/
  parity_probe.py       weighted feature-parity probe against real PostgreSQL
  compare-poolers.sh    objective benchmark against direct, PgBouncer, PgDog, Pgpool-II, Odyssey
  integration-test.sh   end-to-end PostgreSQL integration suite
  bench.sh              direct/pooled pgbench smoke benchmark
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
| [`scripts/parity_probe.py`](scripts/parity_probe.py) | Weighted feature-parity tests |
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

- `--config PATH` selects the TOML configuration. The default is `bloodpool.toml` in the current directory.
- `--help` prints usage and exits 0 without reading the configuration.
- `--version` prints `bloodpool 0.1.0` and exits 0 without reading the configuration.
- Unknown flags or extra positional arguments print usage to stderr and exit 2.
- Configuration errors exit 2. Runtime startup errors exit 1. Graceful shutdown exits 0.

## Configuration

See [`bloodpool.example.toml`](bloodpool.example.toml) for every key with comments. Unknown keys and wrong types are errors. Configuration errors never include passwords.

| Key | Default | Behavior |
|---|---|---|
| `listen_host`, `listen_port` | `"127.0.0.1"`, required | Client listener. Only literal `127.0.0.1` is allowed. The port is `1..65535` and must differ from `upstream_port`. |
| `upstream_host`, `upstream_port` | `"127.0.0.1"`, required | Single upstream endpoint. Only loopback is allowed. |
| `upstream_hosts` | `[]` | Optional ordered list of `127.0.0.1:port` failover endpoints. When non-empty, it replaces the single upstream. |
| `pool_mode` | `"session"` | Pooling mode: `"session"`, `"transaction"`, or `"statement"`. |
| `auth_type` | `"cleartext"` | Client login method: `"cleartext"`, `"md5"`, `"scram-sha-256"`, or `"trust"`. |
| `auth_query`, `auth_user`, `auth_password` | `""` | Optional auth lookup query. It requires both lookup credentials. |
| `admin_db`, `admin_users` | `""`, `[]` | Admin database name and allow-listed usernames. `admin_db` requires at least one user. |
| `metrics_host`, `metrics_port` | `"127.0.0.1"`, `0` | Metrics HTTP endpoint. The host is `127.0.0.1` or `0.0.0.0`. The value `0` disables metrics. |
| `client_tls_mode`, `client_tls_cert_file`, `client_tls_key_file`, `client_tls_server_name` | `"disable"`, `""`, `""`, `"localhost"` | Client TLS mode is `disable`, `allow`, `prefer`, or `require`. TLS requires a certificate and key file. |
| `upstream_tls_mode`, `upstream_tls_ca_file`, `upstream_tls_server_name` | `"disable"`, `""`, `"localhost"` | Upstream TLS mode is `disable`, `require`, `verify-ca`, or `verify-full`. TLS requires a certificate authority file. |
| `pool_size` | `10` | Per-key backend limit. The value is `>= 1` and `<= max_server_conns`. |
| `max_client_conn` | `100` | Maximum accepted clients. The value is `>= 1`. |
| `max_server_conns` | `50` | Global backend limit. The value is `>= 1`. |
| `max_prepared_statements` | `0` | Transaction-mode prepared statement cache capacity. The value is `>= 0`. `0` disables caching and rewriting. |
| `wait_timeout_ms` | `5000` | Queue wait timeout. The value is `> 0`. |
| `idle_timeout_ms` | `300000` | Idle backend expiry. The value is `>= 0`. `0` disables expiry. |
| `client_idle_timeout_ms` | `0` | Idle client session timeout. The value is `>= 0`. `0` disables the timeout. |
| `idle_transaction_timeout_ms` | `0` | Idle-in-transaction timeout. The value is `>= 0`. `0` disables the timeout. |
| `ignore_startup_parameters` | `[]` | Startup parameter names that Bloodpool accepts and ignores. |
| `connect_timeout_ms` | `5000` | Upstream connect, startup, and authentication timeout. It also sets the client startup and authentication timeout. The value is `> 0`. |
| `shutdown_timeout_ms` | `10000` | Graceful shutdown grace period. The value is `> 0`. |
| `log_level` | `"info"` | Log level: `error`, `warn`, `info`, or `debug`. |
| `[[users]]` | required | Non-empty array of `{ name, password }`. Names are unique 1..63-byte UTF-8 values. Passwords are 1..1024-byte UTF-8 values. Both are NUL-free. |
| `[[databases]]` | `[]` | Optional non-empty array of `{ name, upstream_host?, upstream_port?, upstream_database?, user?, password?, upstream_hosts? }`. Names are unique. Exact matches run before `*`. `user` and `password` must be set together. The upstream database defaults to the client database name, except for `*`, which defaults to pass-through. `upstream_hosts` and the port value must differ from `listen_port`. |

`SIGHUP` reloads `users`, `auth_query` credentials, `admin_users`, and `log_level`. Authentication type, listener, TLS, pool, timeout, and `[[databases]]` mapping configuration require a restart.

## Testing and benchmarks

```bash
mise exec -- blood test
mise exec -- blood check
mise exec -- blood lint
./scripts/integration-test.sh
python3 scripts/parity_probe.py --help
POOLER_BIN="$PWD/bloodpool" scripts/compare-poolers.sh --poolers bloodpool,pgbouncer,pgdog,pgpool,odyssey
```

- `scripts/parity_probe.py` starts isolated pooler instances and tests all 31 weighted features. It prints PASS or FAIL for each case and the `METRIC feature_score` line.
- `scripts/compare-poolers.sh` starts pinned PostgreSQL, PgBouncer, PgDog, Pgpool-II, and Odyssey containers. It runs pgbench `steady` and `churn` workloads in rotating target order. It makes sure that each run has zero failures and valid backend counts. It emits a Markdown report and a TSV results file. Keep `JOBS == CLIENTS` for `pgbench -M prepared` when `CLIENTS` exceeds `pool_size`.
- `scripts/integration-test.sh` covers sessions, authentication failures, reuse and reset state, pool-key isolation, load, prepared statements, wait timeout, idle expiry, and cancellation. It also covers mid-transaction disconnect, COPY, upstream failure, and graceful shutdown.

## Protocol and design notes

- Backends use `(user, database)` as the key. Session mode holds a backend for the whole client session. Transaction mode returns it at `ReadyForQuery('I')`. Statement mode returns it after the statement completes.
- Authentication is separate in each direction. Clients authenticate to Bloodpool. Then Bloodpool authenticates to PostgreSQL with the configured upstream credentials.
- Cancel keys are tokens that let a client cancel its query. Bloodpool maps synthetic client `BackendKeyData` values to upstream keys. Upstream keys never leave the pooler.
- Safe reuse needs a clean relay state. The state has no pending query or `Sync`, no unsynchronized extended-protocol state, no active COPY, and a last `ReadyForQuery('I')`. Reset runs a `DISCARD ALL`-equivalent statement sequence and restores `application_name = 'bloodpool'` before reuse.
- Relay framing is incremental. Per-direction high and low watermarks (buffer limits that stop and start reads) bound it. The maximum typed frame payload is 64 MiB.
- Blood code uses Blood std and the first-party `toml` package from scratch. No external pooler source was copied.

## Contributing

Keep changes focused. Run `blood check`, `blood lint`, `blood test`, and the parity probe when behavior changes. Update the docs and tests with user-visible changes.

<a href="https://github.com/ditwrd/bloodpool/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=ditwrd/bloodpool" alt="Contributors" />
</a>

## License

MIT licensed. See [`LICENSE`](LICENSE).

---

<div align="center">

[![Star History Chart](https://api.star-history.com/svg?repos=ditwrd/bloodpool&type=Date)](https://star-history.com/#ditwrd/bloodpool&Date)

</div>
