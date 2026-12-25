<div align="center">

# bloodpool

A small session-mode PostgreSQL connection pooler written in Blood.

[![License](https://img.shields.io/github/license/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/blob/main/LICENSE)
[![Stars](https://img.shields.io/github/stars/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/stargazers)

</div>

## What is this?

Bloodpool accepts loopback PostgreSQL clients, authenticates them with a configured username and password, and shares a bounded pool of upstream PostgreSQL connections per `(user, database)` key. Reused backends run `DISCARD ALL` and restore `application_name = 'bloodpool'` before another client receives them.

> **Warning: pre-alpha experimental MVP for local development only.** It listens on plaintext loopback only and does not support TLS. Credentials live in plaintext in the local TOML config. The implementation is not production hardened, not audited, and not a security boundary. It is tested with pinned PostgreSQL 18.7 and Blood 0.0.22.

## Supported

- PostgreSQL wire protocol 3.0 on IPv4 loopback `127.0.0.1` only.
- Client authentication by configured username/password sent as cleartext over loopback.
- Upstream authentication using trust, cleartext password, or SCRAM-SHA-256 (RFC 5802/7677, no channel binding).
- Session pooling with per-`(user, database)` limits, a global backend limit, FIFO wait queue, wait timeout, and idle expiry.
- Query, extended query protocol, prepared statements, COPY, LISTEN/NOTIFY, and session state within one session because the backend remains attached for the whole client session.
- Synthetic client cancel keys routed to the real upstream cancel request; a backend targeted by a routed cancel is discarded after the session.
- Graceful `SIGTERM`/`SIGINT` shutdown with a bounded grace period.
- Stderr logs with level filtering and no passwords, SQL text, or auth payloads.

## Not supported

- Transaction or statement pooling, SQL parsing/rewriting, TLS/SSL, GSS encryption, SCRAM channel binding, MD5/GSS auth, client-side SCRAM, `auth_query`, replication, CopyBoth (`W`), multiple upstreams, DNS/IPv6, Unix sockets, remote hosts, admin consoles, HTTP metrics, live config reload, daemonization, and production hardening.
- Performance claims. `scripts/bench.sh` is only a smoke check on one host/container.

## Requirements

- Linux x86_64 with glibc 2.27 or newer.
- [mise](https://mise.jdx.dev/) with the toolchain in `mise.toml` (Blood 0.0.22 and Clang 23.1.7).
- Docker for PostgreSQL integration tests and the benchmark smoke script.
- Host `psql` and `pgbench` are not required; scripts run them inside the PostgreSQL image.

## Quick Start

```bash
mise trust mise.toml        # only if mise asks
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

Connect through the pooler on port 6432 using `psql` from the same pinned image:

```bash
docker run --rm --network host -e PGPASSWORD=bloodpool_test \
  postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 \
  psql "host=127.0.0.1 port=6432 user=postgres dbname=postgres sslmode=disable" \
  -c "SELECT 1"
```

Stop the pooler with `Ctrl-C` or `SIGTERM`. Credentials in the example config are throwaway local values.

## Project Structure

```text
scripts/
  bench.sh
  integration-test.sh
.gitattributes
.gitignore
AGENTS.md
LICENSE
README.md
blood-lint.json
bloodpool.example.toml
config.blood
config_tests.blood
main.blood
mise.toml
package.blood
package.lock
pool.blood
pool_tests.blood
protocol.blood
protocol_tests.blood
relay.blood
scram.blood
scram_tests.blood
server.blood
upstream.blood
```

- `main.blood` — CLI argument handling, config loading, and startup exit codes.
- `server.blood` — nonblocking listener, client authentication, client/backend state, timers, and shutdown.
- `pool.blood` — per-key session pools, FIFO waiters, reset lifecycle, idle expiry, and cancel-key routing.
- `relay.blood` — bounded bidirectional protocol relay, frame validation, backpressure, and safe-reuse checks.
- `upstream.blood` — nonblocking upstream connect, startup, and authentication.
- `protocol.blood`, `scram.blood`, `config.blood` — wire framing/startup parsing, SCRAM-SHA-256 helpers, and TOML configuration validation.

The client-to-upstream path:

```mermaid
flowchart LR
    C["psql / pgbench"] -->|"PostgreSQL wire 3.0 on loopback"| S["bloodpool server"]
    S --> P["session pool + wait queue"]
    P --> R["bounded relay"]
    R --> U["authenticated upstream backend"]
    U --> PG["PostgreSQL 18.7"]
```

## Documentation

| Resource | Description |
|---|---|
| [`bloodpool.example.toml`](bloodpool.example.toml) | Annotated configuration example with every key |
| [`scripts/integration-test.sh`](scripts/integration-test.sh) | End-to-end PostgreSQL 18.7 integration suite in Docker |
| [`scripts/bench.sh`](scripts/bench.sh) | pgbench direct/pooled smoke benchmark with backend sampling |
| [`package.blood`](package.blood) | Blood package manifest and `toml` dependency |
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
- Config or runtime startup errors exit 1; usage and config validation errors exit 2.
- Successful graceful shutdown exits 0.

## Configuration

See [`bloodpool.example.toml`](bloodpool.example.toml) for every key with comments.

| Key | Type and default | Validation and behavior |
|---|---|---|
| `listen_host` | string, `"127.0.0.1"` | Only literal `127.0.0.1` accepted. |
| `listen_port` | integer, required | `1..65535`; must differ from `upstream_port`. |
| `upstream_host` | string, `"127.0.0.1"` | Only literal `127.0.0.1` accepted. |
| `upstream_port` | integer, required | `1..65535`. |
| `pool_mode` | string, `"session"` | Only `"session"` accepted. |
| `pool_size` | integer, `10` | `>= 1` and `<= max_server_conns`; per-key backend cap across all states. |
| `max_client_conn` | integer, `100` | `>= 1`; maximum accepted client connections. |
| `max_server_conns` | integer, `50` | `>= 1`; global backend cap across all pools and states. |
| `wait_timeout_ms` | integer, `5000` | `> 0`; maximum wait in the queue after client authentication. |
| `idle_timeout_ms` | integer, `300000` | `>= 0`; `0` disables idle expiry. |
| `connect_timeout_ms` | integer, `5000` | `> 0`; upstream connect/startup/auth timeout and client startup/auth timeout. |
| `shutdown_timeout_ms` | integer, `10000` | `> 0`; grace period for active sessions on shutdown. |
| `log_level` | string, `"info"` | One of `error`, `warn`, `info`, `debug`. |
| `[[users]]` | array of tables, required | Non-empty; each entry has `name` and `password`, both non-empty strings. Names are unique, valid UTF-8, NUL-free, at most 63 bytes. Passwords are valid UTF-8, NUL-free, at most 1024 bytes. |

Unknown keys and wrong types are errors. Config errors are sanitized and never include passwords. Startup config failures print to stderr and exit 2 before binding a listener.

## Testing and Benchmark

Run the unit tests:

```bash
mise exec -- blood test
```

Run the integration suite against pinned PostgreSQL 18.7 in Docker:

```bash
./scripts/integration-test.sh
```

The integration script builds and starts the pooler, creates temporary configs and containers, and checks basic sessions, authentication failures, reuse and reset state, pool key isolation, load and prepared statements with `pgbench`, wait timeout, idle expiry, cancellation, disconnect mid-transaction, COPY, upstream failure, and graceful shutdown. It removes its containers and temporary files on exit. The script assumes Linux, Docker, mise, and free loopback ports; `POSTGRES_IMAGE` can override the pinned image.

Run the smoke benchmark:

```bash
./scripts/bench.sh
```

This starts a fresh container, initializes a small `pgbench` database, and runs bounded direct and pooled select-only workloads. It samples `pg_stat_activity` during the pooled run to check backend count stays within `pool_size`, then prints observed transactions per second and latency percentiles. It fails if `pgbench` fails or output cannot be parsed. This is a smoke benchmark on one host/container, not a rigorous performance result.

The default workload is `-c 20 -j 20 -T 10 -S -n -M prepared --connect` against `pool_size=10`. `JOBS` defaults to `CLIENTS` rather than `2`: with PostgreSQL 18.7 `pgbench -M prepared`, a thread with more than one client can block on a queued client's synchronous `Parse` while that thread's other clients still hold the backends needed to unblock it. Override `SCALE`, `CLIENTS`, `JOBS`, or `DURATION` through the environment, but keep `JOBS` equal to `CLIENTS` when `CLIENTS` exceeds `pool_size`.

## Protocol and Design Notes

- Session pooling: a backend is assigned to one client for the whole session and returned only after the client disconnects cleanly.
- Authentication: clients authenticate to the pooler; the pooler authenticates separately to upstream PostgreSQL using the same configured credentials.
- Synthetic cancel keys: clients receive generated `BackendKeyData` values mapped to the upstream key. Upstream keys are never exposed. A routed cancel marks that backend for discard when its session ends; stale keys are ignored.
- Safe reuse: a backend returns to the pool only when relay state shows no pending query or `Sync`, no un-synchronized extended protocol cycle, no active COPY, no framing anomaly, and last `ReadyForQuery` status `'I'`.
- Reset uses two separate simple `Query` messages: `DISCARD ALL`, then `SET application_name = 'bloodpool'`, each drained to `ReadyForQuery('I')`. Multi-statement reset is intentionally not used because `DISCARD ALL` cannot run inside an implicit transaction block.
- Bounded relay: frame headers are parsed incrementally; payloads are streamed through bounded per-direction buffers with high/low watermarks and backpressure. Maximum typed frame size is 64 MiB.
- Loopback-only: only `127.0.0.1` listener and upstream hosts are accepted; TLS and GSS encryption requests are refused.
- Original implementation: Blood code in this repository is written from scratch using Blood std and the first-party `toml` package. No external pooler source code was copied.

## Contributing

Issues and pull requests are welcome. Keep changes focused, run `blood check`, `blood lint`, and `blood test`, and update the integration script when behavior changes.

<a href="https://github.com/ditwrd/bloodpool/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=ditwrd/bloodpool" alt="Contributors" />
</a>

## License

MIT licensed. See [`LICENSE`](LICENSE).

---

<div align="center">

[![Star History Chart](https://api.star-history.com/svg?repos=ditwrd/bloodpool&type=Date)](https://star-history.com/#ditwrd/bloodpool&Date)

</div>
