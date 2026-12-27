<div align="center">

<img src="assets/bloodpool-logo.svg" alt="bloodpool logo" width="380">

<h1>bloodpool</h1>

A compact PostgreSQL connection pooler written in Blood.

[![License](https://img.shields.io/github/license/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/blob/main/LICENSE)
[![Stars](https://img.shields.io/github/stars/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/stargazers)

</div>

## What is this?

Bloodpool is a PostgreSQL connection pooler written in Blood. A connection pooler reuses connections to the upstream PostgreSQL server across clients. Bloodpool authenticates each client and shares bounded pools of authenticated backends (open connections to PostgreSQL) for each `(user, database)` key.

> Warning: Do not use Bloodpool in production. It is pre-alpha software and is not hardened, audited, or a security boundary. Bloodpool can listen on and connect to loopback, non-loopback TCP, IPv6, hostnames, and Unix sockets. The default configuration stays on loopback IPv4 (`127.0.0.1`). If you expose a listener beyond loopback, use client TLS, network access controls, and non-default credentials. User credentials (usernames and passwords) are stored in the local TOML configuration. The project tests against pinned PostgreSQL 18.7 and Blood 0.0.22.

## Quick start

Prerequisites:

- Linux x86_64 with glibc 2.27 or newer.
- [mise](https://mise.jdx.dev/) with the toolchain in `mise.toml` (Blood 0.0.22 and Clang 23.1.7).
- Docker for the local PostgreSQL 18.7 setup.
- You do not need a host `psql` binary. The quick start runs `psql` inside the PostgreSQL image.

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

Copy the example configuration. Then start Bloodpool:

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

Stop Bloodpool with `Ctrl-C` or `SIGTERM`. The example configuration contains throwaway local credentials.

## Features

### Pooling and protocol

- `pool_mode = "session" | "transaction" | "statement"` selects the pool mode. Session pooling uses one backend for a full client session. Transaction pooling uses one backend for one transaction. Statement pooling uses one backend for one statement.
- Bloodpool uses PostgreSQL wire protocol 3.0. It supports simple query, extended query, COPY, LISTEN/NOTIFY, and prepared statements. If a client requests a newer minor version or sends `_pq_.` protocol options, Bloodpool sends `NegotiateProtocolVersion` with version 3.0 and the unknown options. It then continues with protocol 3.0.
- Pool limits apply to each `(user, database)` key. Bloodpool also supports a global backend limit, a FIFO (first in, first out) waiter queue, a wait timeout, and idle backend expiry.
- Per-database upstream mappings (`[[databases]]`) map exact or wildcard (`*`) client database names to an upstream database. Each mapping can set a fixed upstream user and password, a port, and a failover list. Unrelated client database names use the global upstream.
- Bloodpool releases transaction-mode backends on `ReadyForQuery('I')`. The pool uses protocol-safe cleanup and a `DISCARD ALL`-equivalent reset sequence. The reset sequence also restores `application_name = 'bloodpool'`. Bloodpool discards dirty sessions. If a client disconnects during an open transaction or response, Bloodpool drains the backend response and sends `ROLLBACK` when possible. It discards backends that cannot become clean.
- You can set a client idle timeout and an idle-in-transaction timeout. If the idle-in-transaction timeout expires, Bloodpool closes the client and recovers the backend in the same way.
- A prepared statement is a named query template that PostgreSQL parses once. Prepared-statement tracking and rewriting work in transaction mode. The LRU (least recently used) cache has capacity `max_prepared_statements`. `DEALLOCATE` and `DISCARD ALL` do not leak stale statements.
- Bloodpool forwards the startup parameters `application_name`, `client_encoding`, and `options`. You can set `ignore_startup_parameters`.
- A cancel key is a token that lets a client cancel its query. Bloodpool maps each synthetic client cancel key to the real upstream cancel request in session, transaction, and statement modes. A pooled client gets a synthetic key during authentication. Bloodpool binds that key to the real upstream backend while the client owns it and ignores cancels when the client has no backend. The pool discards routed-cancel backends after the client releases them.
- Bloodpool supports ordered failover and health checks across multiple upstream entries. Entries accept `host:port`, `[ipv6]:port`, `/socket-dir:port`, and `unix:/socket-path` forms. Hostnames resolve through DNS at startup, and every resolved address joins the failover order.

### Authentication and TLS

- `auth_type = "cleartext" | "md5" | "scram-sha-256" | "trust"` selects the client login method.
- `auth_query` mode uses a dedicated `auth_user` and `auth_password` lookup against PostgreSQL. The blocking lookup runs on a worker thread, so other clients keep moving through the main network loop.
- Upstream authentication uses trust, a cleartext password, or SCRAM-SHA-256 (RFC 5802/7677, without channel binding).
- The code in `internal/lifecycle` defines explicit state changes for clients and backends. Each handler returns a transition plan and its effects.
- Client TLS modes are `disable`, `allow`, `prefer`, and `require`. You can set a certificate and key file for TLS.
- Upstream TLS modes are `disable`, `require`, `verify-ca`, and `verify-full`. Bloodpool can match the certificate against a certificate authority and the server name.

### Operations

- The `admin_db` and `admin_users` keys set the admin database and its allowed users. The admin database provides `SHOW POOLS`, `PAUSE`, and `RESUME`.
- The Prometheus HTTP endpoint on `metrics_host:metrics_port` exposes `bloodpool_clients_active`, `bloodpool_backends_active`, and `bloodpool_paused`.
- `SIGHUP` reloads user credentials, `auth_query` credentials, the admin user list, and the log level.
- A dedicated worker thread forwards upstream cancel requests. The main epoll loop only routes the synthetic cancel key and discards the affected backend.
- Graceful `SIGTERM` and `SIGINT` shutdown uses a bounded grace period. Workers receive stop jobs and join before Bloodpool closes client and upstream connections.
- Stderr logs use level filtering. Bloodpool does not log passwords, SQL text, or authentication payloads.

### Not supported

- Bloodpool does not support dynamic DNS re-resolution after startup. A hostname resolves once when Bloodpool binds listeners and builds upstream routes, so DNS or address changes require a restart.
- Bloodpool does not support GSS encryption, SCRAM channel binding, PAM or certificate client authentication, the replication protocol, or CopyBoth (`W`) streaming.
- Bloodpool does not support daemonization (running as a background service), multi-process execution, or hot reload of the listen address, TLS, or pool size. Bloodpool is one multithreaded process: one epoll loop plus worker threads for blocking authentication lookups and cancel forwarding.
- Bloodpool does not include production hardening or auditing.

## Project structure

```text
assets/
  bloodpool-logo-stacked.svg
  bloodpool-logo.svg
  bloodpool-mark.svg
docs/
  market-pooler-techniques.md
internal/
  authquery/            auth_query lookup and protocol exchange
  config/               TOML configuration parser and validation
  lifecycle/            pure explicit client/backend/server transition state machines
  pool/                 pool state, waiters, reset lifecycle, cancel routing
  relay/                bounded bidirectional relay and reuse tests
  scram/                SCRAM-SHA-256 server/client helpers
  server/
    server.blood             serve loop, worker pool wiring, reload, shutdown, fd dispatch
    server_auth.blood        startup/auth handshake and async auth_query completion
    server_backend.blood     backend acquisition, connection, release, and failures
    server_client.blood      active client relay and admin command handling
    server_connection.blood  flush, close, and disconnect lifecycle
    server_io.blood          nonblocking socket reads/writes and timing helpers
    server_lifecycle.blood   accept, listener, signals, timers, shutdown
    server_metrics.blood     Prometheus metrics endpoint
    server_state.blood       shared connection/server state, TLS storage, fd slot map
    server_transport.blood   TLS handshake/stream transport and TLS state methods
    server_watch.blood       poll registration, owner lookup, event logging
    server_workers.blood     auth_query and cancel-forwarding worker threads
  upstream/             nonblocking upstream connect/startup/auth/TLS
  wire/                 wire framing/startup messages and prepared-statement cache
AGENTS.md
blood-lint.json
bloodpool.example.toml
LICENSE
main.blood
mise.toml
package.blood
package.lock
README.md
workspace.blood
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
| [`docs/market-pooler-techniques.md`](docs/market-pooler-techniques.md) | Pooler, PostgreSQL, and Linux research notes |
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
| `listen_host`, `listen_port` | `"127.0.0.1"`, required | Client listen address. The host accepts an IPv4 address, IPv6 literal, hostname, `*` (`0.0.0.0`), a Unix socket directory path such as `/tmp/pg` (creates `/tmp/pg/.s.PGSQL.<listen_port>`), or an exact socket path with `unix:/path`. The port is `1..65535` and must differ from `upstream_port`. |
| `upstream_host`, `upstream_port` | `"127.0.0.1"`, required | Primary upstream PostgreSQL endpoint. The host accepts an IPv4 address, IPv6 literal, hostname, Unix socket directory path (connects to `/dir/.s.PGSQL.<upstream_port>`), or `unix:/path`. Hostnames resolve at startup. |
| `upstream_hosts` | `[]` | Optional ordered list of failover endpoints in `host:port`, `[ipv6]:port`, `/socket-dir:port`, or `unix:/path` form. When this list is not empty, it replaces the single upstream. |
| `pool_mode` | `"session"` | Selects the pool mode: `"session"`, `"transaction"`, or `"statement"`. |
| `auth_type` | `"cleartext"` | Selects the client login method: `"cleartext"`, `"md5"`, `"scram-sha-256"`, or `"trust"`. |
| `auth_query`, `auth_user`, `auth_password` | `""` | Optional authentication lookup query. It requires both lookup credentials. |
| `admin_db`, `admin_users` | `""`, `[]` | Admin database name and allow-listed usernames. `admin_db` requires at least one user. |
| `metrics_host`, `metrics_port` | `"127.0.0.1"`, `0` | Metrics HTTP endpoint. The host accepts the same endpoint forms as `listen_host`. The value `0` disables metrics. For a Unix socket, set a non-zero `metrics_port` to enable the listener; `unix:/path` uses the exact path and a directory path creates `/dir/.s.PGSQL.<metrics_port>`. |
| `client_tls_mode`, `client_tls_cert_file`, `client_tls_key_file`, `client_tls_server_name` | `"disable"`, `""`, `""`, `"localhost"` | Client TLS mode is `disable`, `allow`, `prefer`, or `require`. TLS requires a certificate and key file. |
| `upstream_tls_mode`, `upstream_tls_ca_file`, `upstream_tls_server_name` | `"disable"`, `""`, `"localhost"` | Upstream TLS mode is `disable`, `require`, `verify-ca`, or `verify-full`. TLS requires a certificate authority file. |
| `pool_size` | `10` | The backend limit for each `(user, database)` key. The value must be `>= 1` and `<= max_server_conns`. |
| `max_client_conn` | `100` | The maximum number of clients that Bloodpool accepts. The value must be `>= 1`. |
| `max_server_conns` | `50` | The global backend limit. The value must be `>= 1`. |
| `max_prepared_statements` | `0` | Transaction-mode prepared-statement cache capacity. The value must be `>= 0`. `0` disables caching and rewriting. |
| `wait_timeout_ms` | `5000` | The queue wait timeout. The value must be `> 0`. |
| `idle_timeout_ms` | `300000` | How long an idle backend can stay in the pool before expiry. The value must be `>= 0`. `0` disables expiry. |
| `client_idle_timeout_ms` | `0` | How long an idle client session can stay open. The value must be `>= 0`. `0` disables the timeout. |
| `idle_transaction_timeout_ms` | `0` | How long a transaction can stay idle. The value must be `>= 0`. `0` disables the timeout. |
| `ignore_startup_parameters` | `[]` | Startup parameter names that Bloodpool accepts and ignores. |
| `connect_timeout_ms` | `5000` | The time limit for upstream connect, startup, and authentication. It also sets the client startup and authentication timeout. The value must be `> 0`. |
| `shutdown_timeout_ms` | `10000` | The time limit for a graceful shutdown. The value must be `> 0`. |
| `log_level` | `"info"` | The log level. Valid values are `error`, `warn`, `info`, and `debug`. |
| `[[users]]` | required | Non-empty array of `{ name, password }`. Names are unique 1..63-byte UTF-8 values. Passwords are 1..1024-byte UTF-8 values. Both are NUL-free. |
| `[[databases]]` | `[]` | Optional non-empty array of `{ name, upstream_host?, upstream_port?, upstream_database?, user?, password?, upstream_hosts? }`. Names are unique. Exact matches run before `*`. `user` and `password` must be set together. The upstream database defaults to the client database name, except for `*`, which defaults to pass-through. `upstream_host` accepts the same endpoint forms as global `upstream_host`, and `upstream_hosts` uses the same failover entry forms as global `upstream_hosts`. `upstream_hosts` and the port value must differ from `listen_port`. |

`SIGHUP` reloads `users`, `auth_query` credentials, `admin_users`, and `log_level`. Authentication type, listen address, TLS, pool, timeout, and `[[databases]]` mapping configuration require a restart.

## Testing

```bash
mise exec -- blood test
mise exec -- blood check
mise exec -- blood lint
```

## Protocol and design notes

- Backends use `(user, database)` as the key. Session mode holds a backend for the whole client session. Transaction mode returns it at `ReadyForQuery('I')`. Statement mode returns it after the statement completes.
- Bloodpool authenticates clients and upstream connections separately. Clients authenticate to Bloodpool. Then Bloodpool authenticates to PostgreSQL with the configured upstream credentials.
- Bloodpool maps synthetic client `BackendKeyData` values to upstream keys. Upstream keys never leave the pooler. Pooled clients keep one synthetic key for the full client session.
- Bloodpool does not enable protocol 3.2 variable-length cancel keys. A client that asks for protocol 3.2 gets a `NegotiateProtocolVersion` message for protocol 3.0. Cancel requests must use the 16-byte protocol 3.0 form.
- Bloodpool reuses a backend only when the backend is safe. A safe backend has no pending query or `Sync`, no unsynchronized extended-protocol state, no active COPY, and a last `ReadyForQuery('I')`. Before reuse, Bloodpool runs a `DISCARD ALL`-equivalent statement sequence and restores `application_name = 'bloodpool'`. A backend that recovers from an abandoned transaction goes through this reset sequence before reuse.
- Bloodpool reads and writes messages incrementally. In each direction, high and low watermarks (buffer limits that stop and start reads) bound the buffer. The maximum typed frame payload is 64 MiB.
- Bloodpool uses Blood std and the first-party `toml` package. The implementation is from scratch, and it does not copy source code from external poolers.

## Contributing

Keep changes focused. Run `blood check`, `blood lint`, and `blood test` when behavior changes. Update the docs and tests when user-visible behavior changes.

<a href="https://github.com/ditwrd/bloodpool/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=ditwrd/bloodpool" alt="Contributors" />
</a>

## License

Bloodpool uses the MIT license. See [`LICENSE`](LICENSE).

---

<div align="center">

[![Star History Chart](https://api.star-history.com/svg?repos=ditwrd/bloodpool&type=Date)](https://star-history.com/#ditwrd/bloodpool&Date)

</div>
