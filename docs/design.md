# Protocol and design notes

This page explains how Bloodpool routes clients to upstream PostgreSQL backends and which invariants protect backend reuse.

## Connection path

```mermaid
flowchart LR
    C["psql client"] -->|"PostgreSQL wire 3.0"| S["bloodpool server"]
    S --> P["pool + wait queue"]
    P --> R["bounded relay + prepared cache"]
    R --> U["upstream session"]
    U --> PG["PostgreSQL 18.7"]
```

## Process model

Bloodpool is one multithreaded process: one epoll loop plus worker threads for blocking authentication lookups and cancel forwarding.

## Pooling and backend reuse

- Backends use `(user, database)` as the key. Session mode holds a backend for the whole client session. Transaction mode returns it at `ReadyForQuery('I')`. Statement mode returns it after the statement completes.
- Bloodpool authenticates clients and upstream connections separately. Clients authenticate to Bloodpool. Then Bloodpool authenticates to PostgreSQL with the configured upstream credentials.
- Bloodpool maps synthetic client `BackendKeyData` values to upstream keys. Upstream keys never leave the pooler. Pooled clients keep one synthetic key for the full client session.
- Bloodpool does not enable protocol 3.2 variable-length cancel keys. A client that asks for protocol 3.2 gets a `NegotiateProtocolVersion` message for protocol 3.0. Cancel requests must use the 16-byte protocol 3.0 form.
- Bloodpool reuses a backend only when the backend is safe. A safe backend has no pending query or `Sync`, no unsynchronized extended-protocol state, no active COPY, and a last `ReadyForQuery('I')`. Before reuse, Bloodpool runs a `DISCARD ALL`-equivalent statement sequence and restores `application_name = 'bloodpool'`. A backend that recovers from an abandoned transaction goes through this reset sequence before reuse.
- Bloodpool reads and writes messages incrementally. In each direction, high and low watermarks (buffer limits that stop and start reads) bound the buffer. The maximum typed frame payload is 64 MiB.
- Bloodpool uses Blood std and the first-party `toml` package. The implementation is from scratch, and it does not copy source code from external poolers.

## Unsupported areas

- Dynamic DNS re-resolution after startup: hostnames resolve once when Bloodpool binds listeners and builds upstream routes.
- GSS encryption, SCRAM channel binding, PAM or certificate client authentication.
- Replication protocol and CopyBoth (`W`) streaming.
- Daemonization, multi-process execution, and hot reload of the listen address, TLS, or pool size.
- Production hardening and auditing.
