# CLI and configuration

This page describes the Bloodpool command line and every configuration key. For a ready-to-copy configuration, see [`bloodpool.example.toml`](../bloodpool.example.toml).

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

See [`bloodpool.example.toml`](../bloodpool.example.toml) for every key with comments. Unknown keys and wrong types are errors. Configuration errors never include passwords.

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

## Reload behavior

`SIGHUP` reloads `users`, `auth_query` credentials, `admin_users`, and `log_level`. Authentication type, listen address, TLS, pool, timeout, and `[[databases]]` mapping configuration require a restart.
