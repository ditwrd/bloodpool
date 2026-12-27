# Features

Detailed feature behavior for Bloodpool. For configuration keys, see [configuration.md](configuration.md). For protocol invariants, see [design.md](design.md).

## Pooling and protocol

- **Pool modes.** `pool_mode = "session"` uses one backend for a full client session. `"transaction"` uses one backend for one transaction. `"statement"` uses one backend for one statement.
- **Wire protocol.** Bloodpool uses PostgreSQL wire protocol 3.0. It supports simple query, extended query, COPY, LISTEN/NOTIFY, and prepared statements. If a client requests a newer minor version or sends `_pq_.` protocol options, Bloodpool sends `NegotiateProtocolVersion` with version 3.0 and the unknown options. It then continues with protocol 3.0.
- **Pool limits.** Limits apply to each `(user, database)` key. Bloodpool also supports a global backend limit, a FIFO (first in, first out) waiter queue, a wait timeout, and idle backend expiry.
- **Upstream mappings.** `[[databases]]` maps exact or wildcard (`*`) client database names to an upstream database. Each mapping can set a fixed upstream user and password, a port, and a failover list. Unrelated client database names use the global upstream.
- **Backend reset.** Bloodpool releases transaction-mode backends on `ReadyForQuery('I')`. The pool uses protocol-safe cleanup and a `DISCARD ALL`-equivalent reset sequence. The reset sequence also restores `application_name = 'bloodpool'`. Bloodpool discards dirty sessions. If a client disconnects during an open transaction or response, Bloodpool drains the backend response and sends `ROLLBACK` when possible. It discards backends that cannot become clean.
- **Idle timeouts.** You can set a client idle timeout and an idle-in-transaction timeout. If the idle-in-transaction timeout expires, Bloodpool closes the client and recovers the backend in the same way.
- **Prepared statements.** A prepared statement is a named query template that PostgreSQL parses once. Prepared-statement tracking and rewriting work in transaction mode. The LRU (least recently used) cache has capacity `max_prepared_statements`. `DEALLOCATE` and `DISCARD ALL` do not leak stale statements.
- **Startup parameters.** Bloodpool forwards the startup parameters `application_name`, `client_encoding`, and `options`. You can set `ignore_startup_parameters`.
- **Cancel keys.** A cancel key is a token that lets a client cancel its query. Bloodpool maps each synthetic client cancel key to the real upstream cancel request in session, transaction, and statement modes. A pooled client gets a synthetic key during authentication. Bloodpool binds that key to the real upstream backend while the client owns it and ignores cancels when the client has no backend. The pool discards routed-cancel backends after the client releases them.
- **Failover and health checks.** Bloodpool supports ordered failover and health checks across multiple upstream entries. Entries accept `host:port`, `[ipv6]:port`, `/socket-dir:port`, and `unix:/socket-path` forms. Hostnames resolve through DNS at startup, and every resolved address joins the failover order.

## Authentication and TLS

- **Client auth types.** `auth_type = "cleartext" | "md5" | "scram-sha-256" | "trust"` selects the client login method.
- **`auth_query`.** This mode uses a dedicated `auth_user` and `auth_password` lookup against PostgreSQL. The blocking lookup runs on a worker thread, so other clients keep moving through the main network loop.
- **Upstream authentication.** Upstream authentication uses trust, a cleartext password, or SCRAM-SHA-256 (RFC 5802/7677, without channel binding).
- **Lifecycle state machine.** The code in `internal/lifecycle` defines explicit state changes for clients and backends. Each handler returns a transition plan and its effects.
- **Client TLS.** Client TLS modes are `disable`, `allow`, `prefer`, and `require`. You can set a certificate and key file for TLS.
- **Upstream TLS.** Upstream TLS modes are `disable`, `require`, `verify-ca`, and `verify-full`. Bloodpool can match the certificate against a certificate authority and the server name.

## Operations

- **Admin database.** The `admin_db` and `admin_users` keys set the admin database and its allowed users. The admin database provides `SHOW POOLS`, `PAUSE`, and `RESUME`.
- **Metrics.** The Prometheus HTTP endpoint on `metrics_host:metrics_port` exposes `bloodpool_clients_active`, `bloodpool_backends_active`, and `bloodpool_paused`.
- **Reload.** `SIGHUP` reloads user credentials, `auth_query` credentials, the admin user list, and the log level.
- **Cancel worker.** A dedicated worker thread forwards upstream cancel requests. The main epoll loop only routes the synthetic cancel key and discards the affected backend.
- **Graceful shutdown.** Graceful `SIGTERM` and `SIGINT` shutdown uses a bounded grace period. Workers receive stop jobs and join before Bloodpool closes client and upstream connections.
- **Logging.** Stderr logs use level filtering. Bloodpool does not log passwords, SQL text, or authentication payloads.

## Not supported

- Bloodpool does not support dynamic DNS re-resolution after startup. A hostname resolves once when Bloodpool binds listeners and builds upstream routes, so DNS or address changes require a restart.
- Bloodpool does not support GSS encryption, SCRAM channel binding, PAM or certificate client authentication, the replication protocol, or CopyBoth (`W`) streaming.
- Bloodpool does not support daemonization (running as a background service), multi-process execution, or hot reload of the listen address, TLS, or pool size. Bloodpool is one multithreaded process: one epoll loop plus worker threads for blocking authentication lookups and cancel forwarding.
- Bloodpool does not include production hardening or auditing.
