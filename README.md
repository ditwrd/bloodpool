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

## Requirements

- Linux x86_64 with glibc 2.27 or newer.
- [mise](https://mise.jdx.dev/) with the toolchain in `mise.toml` (Blood 0.0.22 and Clang 23.1.7).
- Docker for the local PostgreSQL 18.7 setup in Quick start.
- Host `psql` is not required. The quick start runs it inside the PostgreSQL image.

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
```

The client-to-upstream path:

```mermaid
flowchart LR
    C["psql client"] -->|"PostgreSQL wire 3.0"| S["bloodpool server"]
    S --> P["pool + wait queue"]
    P --> R["bounded relay + prepared cache"]
    R --> U["upstream session"]
    U --> PG["PostgreSQL 18.7"]
```

## Documentation

| Resource | Description |
|---|---|
| [`bloodpool.example.toml`](bloodpool.example.toml) | Annotated configuration example with every key |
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

## Testing

```bash
mise exec -- blood test
mise exec -- blood check
mise exec -- blood lint
```

## Protocol and design notes

- Backends use `(user, database)` as the key. Session mode holds a backend for the whole client session. Transaction mode returns it at `ReadyForQuery('I')`. Statement mode returns it after the statement completes.
- Authentication is separate in each direction. Clients authenticate to Bloodpool. Then Bloodpool authenticates to PostgreSQL with the configured upstream credentials.
- Cancel keys are tokens that let a client cancel its query. Bloodpool maps synthetic client `BackendKeyData` values to upstream keys. Upstream keys never leave the pooler.
- Safe reuse needs a clean relay state. The state has no pending query or `Sync`, no unsynchronized extended-protocol state, no active COPY, and a last `ReadyForQuery('I')`. Reset runs a `DISCARD ALL`-equivalent statement sequence and restores `application_name = 'bloodpool'` before reuse.
- Relay framing is incremental. Per-direction high and low watermarks (buffer limits that stop and start reads) bound it. The maximum typed frame payload is 64 MiB.
- Blood code uses Blood std and the first-party `toml` package from scratch. No external pooler source was copied.

## Contributing

Keep changes focused. Run `blood check`, `blood lint`, and `blood test` when behavior changes. Update the docs and tests with user-visible changes.

<a href="https://github.com/ditwrd/bloodpool/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=ditwrd/bloodpool" alt="Contributors" />
</a>

## License

MIT licensed. See [`LICENSE`](LICENSE).

---

<div align="center">

[![Star History Chart](https://api.star-history.com/svg?repos=ditwrd/bloodpool&type=Date)](https://star-history.com/#ditwrd/bloodpool&Date)

</div>
