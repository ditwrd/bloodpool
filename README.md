<div align="center">

<img src="assets/bloodpool-logo.svg" alt="bloodpool logo" width="380">

<h1>bloodpool</h1>

A compact PostgreSQL connection pooler written in Blood.

[![License](https://img.shields.io/github/license/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/blob/main/LICENSE)
[![Stars](https://img.shields.io/github/stars/ditwrd/bloodpool?style=for-the-badge)](https://github.com/ditwrd/bloodpool/stargazers)

</div>

## What is this?

Bloodpool is a PostgreSQL connection pooler written in Blood. A connection pooler reuses connections to the upstream PostgreSQL server across clients. Bloodpool authenticates each client and shares bounded pools of authenticated backends (open connections to PostgreSQL) for each `(user, database)` key.

> **Warning:** Do not use Bloodpool in production. It is pre-alpha software and is not hardened, audited, or a security boundary. User credentials are stored in the local TOML configuration. For non-loopback listeners, use client TLS, network access controls, and non-default credentials. The project tests against pinned PostgreSQL 18.7 and Blood 0.0.22.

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

See [docs/features.md](docs/features.md) for detailed behavior.

**Pooling and protocol**

- Pool modes: `session`, `transaction`, and `statement`.
- PostgreSQL wire protocol 3.0: simple query, extended query, COPY, LISTEN/NOTIFY, and prepared statements.
- Per-`(user, database)` pool limits, global backend limit, FIFO waiter queue, wait timeout, and idle expiry.
- Exact and wildcard `[[databases]]` upstream mappings with fixed credentials, ports, and failover lists.
- Safe backend reuse: `DISCARD ALL`-equivalent reset, `application_name` restore, discard of dirty sessions, and rollback recovery after disconnect.
- Client idle and idle-in-transaction timeouts.
- Prepared-statement tracking, rewriting, and LRU caching in transaction mode.
- Forwarded startup parameters and `ignore_startup_parameters`.
- Synthetic cancel keys mapped to upstream cancel requests in all pool modes.
- Ordered failover and health checks over TCP, IPv6, hostname, and Unix socket endpoints.

**Authentication and TLS**

- Client auth modes: `cleartext`, `md5`, `scram-sha-256`, and `trust`.
- `auth_query` lookups on a dedicated worker thread.
- Upstream auth: trust, cleartext password, and SCRAM-SHA-256.
- Client TLS modes: `disable`, `allow`, `prefer`, and `require`.
- Upstream TLS modes: `disable`, `require`, `verify-ca`, and `verify-full`.

**Operations**

- Admin database (`SHOW POOLS`, `PAUSE`, `RESUME`).
- Prometheus metrics endpoint.
- `SIGHUP` reload for user credentials, `auth_query` credentials, admin users, and log level.
- Dedicated cancel-forwarding worker thread.
- Graceful `SIGTERM`/`SIGINT` shutdown.
- Level-filtered stderr logs with no passwords, SQL text, or authentication payloads.

## Not supported

See [docs/design.md](docs/design.md#unsupported-areas) for details.

- Dynamic DNS re-resolution after startup; restart to pick up DNS or address changes.
- GSS encryption and SCRAM channel binding.
- PAM or certificate client authentication.
- Replication protocol and CopyBoth (`W`) streaming.
- Daemonization and multi-process execution.
- Hot reload of the listen address, TLS, or pool size.
- Production hardening and auditing.

## Documentation

| Resource | Description |
|---|---|
| [`docs/features.md`](docs/features.md) | Detailed feature behavior and limitations |
| [`docs/configuration.md`](docs/configuration.md) | CLI, every configuration key, and reload behavior |
| [`docs/design.md`](docs/design.md) | Connection path, protocol invariants, and backend reuse |
| [`docs/development.md`](docs/development.md) | Project structure, checks, and contributing |
| [`docs/market-pooler-techniques.md`](docs/market-pooler-techniques.md) | Pooler, PostgreSQL, and Linux research notes |
| [`bloodpool.example.toml`](bloodpool.example.toml) | Annotated configuration example with every key |
| [`package.blood`](package.blood) | Blood package manifest and dependencies |
| [`AGENTS.md`](AGENTS.md) | Repository notes for agent-assisted development |
| [`LICENSE`](LICENSE) | MIT license text |

## Contributing

See [docs/development.md](docs/development.md).

<a href="https://github.com/ditwrd/bloodpool/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=ditwrd/bloodpool" alt="Contributors" />
</a>

## License

Bloodpool uses the MIT license. See [`LICENSE`](LICENSE).

---

<div align="center">

[![Star History Chart](https://api.star-history.com/svg?repos=ditwrd/bloodpool&type=Date)](https://star-history.com/#ditwrd/bloodpool&Date)

</div>
