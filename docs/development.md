# Development

Build, test, and source layout for Bloodpool. For prerequisites and a first run, see the [README](../README.md#quick-start).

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

## Checks

```bash
mise exec -- blood test
mise exec -- blood check
mise exec -- blood lint
```

## Contributing

Keep changes focused. Run `blood check`, `blood lint`, and `blood test` when behavior changes. Update the docs and tests when user-visible behavior changes.
