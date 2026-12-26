# Market pooler, PostgreSQL, and systems research for Bloodpool

Purpose: collect clean-room optimization ideas from the PostgreSQL poolers
Bloodpool is benchmarked against, PostgreSQL 18 protocol/server behavior, and
low-level Linux/event-loop options. Use these notes to run focused Bloodpool
experiments later; do not copy competitor source code. Implement every idea
against Bloodpool's own state machines, tests, and safety invariants.

Research status: gathered during the constrained full-market baseline run.
Treat expected-impact cells as hypotheses until measured against the paired
baseline and held-out workloads. `[INFERENCE]` marks expectations that were
not directly observed in a benchmark.

## 1. Benchmark context and objective-measurement audit

Pinned comparison targets and images live in `scripts/compare-poolers.sh`
(`direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal`).
`autoresearch.sh` defaults to Bloodpool-only iteration across all three modes
and two workloads, and documents the one-time all-pooler invocation:

- Modes: session, transaction, statement.
- Workloads: steady persistent clients and connection churn (`--connect`).
- Workload: `pgbench -S -n` (select-only, no vacuum/truncate); session steady
  uses `-M prepared`; transaction/statement steady and all churn use
  `-M extended`; `--random-seed=42`.
- Canonical full-baseline arguments: `--runs 1 --duration 90 --warmup 3
  --scale 1 --clients 20 --jobs 20 --cpu-limit 2 --memory-limit 1024`.
  The all-pooler market run and the default Bloodpool-only harness use these
  same flags and limits.
- Session steady runs `clients=pool_size` (10 clients for 10 backends);
  transaction/statement steady run 20 clients over 10 backends; churn uses 20
  clients with a new connection per transaction.
- Primary metric (`autoresearch.sh`): `market_cpu_goal_ratio`, the minimum of
  `goal_cpu_us / Bloodpool median CPU-us/tx` over the six mode/workload
  scenarios. Goals are hardcoded from the canonical all-pooler baseline
  (2026-12-26, 1 run of 90 s after 3 s warmup, 2 CPU / 1024 MiB):
  PgBouncer was the best external pooler in every scenario at session
  166.167/715.881, transaction 194.743/518.312, and statement
  144.602/497.855 CPU-us/tx for steady/churn. TPS, latency percentiles, and
  memory are secondary; feature probes and unit tests gate correctness.

Measurement caveats verified in the harness and pgbench/PG18 docs:

| Caveat | Evidence | Implication |
|---|---|---|
| Only the pooler is CPU/memory-capped; PostgreSQL and pgbench run uncapped. | `scripts/compare-poolers.sh` resource-limit setup and `autoresearch.sh`; research audit. | Results measure per-pooler two-core efficiency, not balanced end-to-end capacity. |
| Pooler CPU accounting differs: Docker targets use cgroup v2 `usage_usec`; host Bloodpool sums `/proc` process ticks (typically 10 ms granularity). | `scripts/compare-poolers.sh` CPU sampling functions; research audit. | Short runs magnify host granularity; use paired runs and the canonical 90 s duration. |
| Session steady is not shared-pool steady. | `STEADY_CLIENTS=min(CLIENTS,POOL_SIZE)` in `scripts/compare-poolers.sh`; 20 clients only in transaction/statement and churn. | LIFO idle reuse, queueing, and handoff are not exercised by session steady. |
| Unnamed extended dominates five of six scenarios; transaction prepared caches are configured but not exercised by unnamed Parse every transaction. | `build_workload_args` in `scripts/compare-poolers.sh`; PostgreSQL 18 pgbench/libpq docs. | Avoid changes that only speed a synthetic unnamed/read-only path without held-out prepared/write/simple coverage. |
| Select-only, tiny, unlogged scale-1 table with fixed seed measures protocol forwarding and cached reads. | `scripts/compare-poolers.sh` workload args; `autoresearch.sh`; PG18 pgbench docs. | No WAL, locks, writes, resets, temp tables, or multi-statement transactions; write/reset changes need separate tests. |
| Churn auth methods differ per pooler (Bloodpool cleartext, PgBouncer plain, PgDog/PgCat MD5, Pgpool/pgagroal SCRAM; upstream SCRAM common). | `start_target` configs in `scripts/compare-poolers.sh`; pgbench docs. | Churn TPS/CPU conflates client-auth cost with pooler efficiency. |
| Warmup/shared PostgreSQL container and fixed run order (`churn` then `steady`) leave warm caches; target order rotates. | `scripts/compare-poolers.sh` run loop; `autoresearch.sh`; research audit. | Use ABBA/interleaved paired runs, multiple seeds/scales, and optional cold-cache checks before trusting small deltas. |
| `pg_stat_activity` sampler launches a `psql` connection per sample; per-transaction `--log` adds client overhead. | `scripts/compare-poolers.sh` sampler and pgbench args. | Symmetric but non-zero noise; replace with persistent sampler in a future harness improvement. |
| Unsupported target/mode cells are skipped, not failed. | `target_supports_mode` / `target_supports_workload` in `scripts/compare-poolers.sh`; pgagroal issue #946 and `--connect` bad-fd skip. | Market coverage differs by mode for pgpool, pgcat, pgagroal. |
| Primary CPU-us/tx can improve if throughput/latency degrades. | `autoresearch.sh` scoring section. | Gate keeps on zero failed transactions, feature probes at 100, non-inferior TPS and p95/p99, and bounded RSS. |

Objective guardrails for future experiments: pair baseline/candidate runs on the
same host; report CPU, TPS, latency, and peak RSS; keep a held-out write +
named-prepared-transaction + simple-protocol suite; reject SELECT-shape-only
shortcuts that weaken reset or SQL safety; keep prefill/reserve-pool defaults
off for fairness.

## 2. Market pooler architecture and techniques

| Pooler | Architecture and benchmark config | Techniques worth studying | Dead ends / cautions |
|---|---|---|---|
| **PgBouncer** | Single-process libevent event loop; benchmark configures `pool_mode` per mode, `max_prepared_statements=100` only in transaction mode, `server_reset_query=DISCARD ALL`, `server_check_delay` default 30 s, `min_pool_size=0`, plain auth, logs off. | LIFO idle server reuse (`server_round_robin=0` default); cached startup parameter replay; global prepared-statement query cache with internal names and per-server LRU; small fixed packet buffer (`pkt_buf`) and `sbuf_loopcnt` per-event work cap; server check delay avoids validating freshly used backends; cancel-key mapping with peering for `SO_REUSEPORT`; configurable timeouts/reserve pool. | Multi-process peering only matters on multi-CPU; prepared global cache is not exercised by the benchmark's unnamed extended workload; cannot assume a read-only SELECT is side-effect-free. |
| **PgDog** | Rust async; benchmark sets `workers=5`, `prepared_statements="extended"`, `query_parser="off"`, MD5 client auth, idle health check off. | Connection recovery on abrupt disconnect: rollback abandoned transaction, drain remaining DataRows and send Sync to preserve backend; session-parameter diffing (`SET` only when server value differs); global prepared-statement cache with LRU/TTL+jitter; two-tier health checks with ban; lazy session attach; optional query parser; load-balancing strategies. | 5 Tokio workers under a 2-CPU cap can add scheduling overhead; query parser disabled in harness; load balancing/sharding/replicas out of scope for single upstream. |
| **Odyssey** | Multi-threaded workers sharing global server pools; benchmark `workers` default 1 in docs, clear-text client auth, `pool_reserve_prepared_statement=yes`; harness treats statement mode as supported (verify pinned image). | Transaction state tracking with cancel/rollback on unexpected disconnect; last-owner memory to reduce per-assignment setup; `maintain_params` versus `pool_discard`/smart discard; prepared reservation with per-server SIEVE cache; query parsing tiers (disabled/minimal/full); readahead/writebuf coalescing; auth_query cache TTL+jitter/stale-on-error; pool timeout/lifetime/validation knobs. | io_uring docs say not implemented; multi-host balancing/catchup out of scope; prepared reservation interacts with discard modes; verify Odyssey statement-mode semantics. |
| **PgCat** | Tokio async; benchmark `worker_threads=5`, `query_parser_enabled=false`, `prepared_statements_cache_size=100` written under pool config (docs differ), MD5 auth, Prometheus disabled, single primary. | Optional SQL parser disabled when routing does not need it; comment/regex routing hints; prepared cache; healthcheck delay/ban; auth passthrough/auth_query; abandoned transaction handling; per-pool settings; statement mode unsupported in harness. | 5 runtime threads under a 2-CPU cap is diagnostic only; transaction prepared/SET/advisory-lock support is limited per README; verify config path effectiveness. |
| **Pgagroal** | Process-per-client with shared-memory/atomic pool state; io_uring/epoll/kqueue backend; benchmark uses `performance` pipeline for session, `transaction` pipeline for transaction (skipped due pinned 2.1.0 issue #946), validation off, `idle_timeout=30000`, prefill only in transaction lane; all churn skipped due bad-fd bug. | Fixed per-process network memory block (no per-message alloc/free); minimal performance pipeline scanning only Terminate/FATAL; transaction pipeline tracks ReadyForQuery and optional prepared tracking; prefill/min pool; validation/lifetime policy; bounded connection acquisition backoff. | Process-per-client plus shared-memory atomics is the opposite of a single-process 2-CPU efficiency model; performance pipeline lacks TLS/failover/disconnect-client; io_uring unsupported with TLS; prefill asymmetry must not be copied as a benchmark trick. |
| **Pgpool-II** | Preforked process-per-client (`num_init_children=pool_size`, `max_pool=1`); raw mode, load balancing/health checks off; session only in harness; `reset_query_list='ABORT; DISCARD ALL'`; connection cache on. | Per-child connection cache with bounded `max_pool` and oldest eviction; reset query list; health check/lifetime settings; shared-memory sizing docs; process-isolation rationale. | Process-per-client caps concurrency and adds scheduling/accept serialization; no transaction/statement support in matrix; SQL inspection for load balancing adds overhead; query cache disabled. |

Primary docs for this section: PgBouncer
<https://www.pgbouncer.org/config.html>, <https://www.pgbouncer.org/features.html>,
<https://www.pgbouncer.org/usage.html>, <https://www.pgbouncer.org/faq.html>;
PgDog <https://docs.pgdog.dev/> and feature pages under
`/features/connection-pooler/`, `/features/load-balancer/`,
`/configuration/pgdog.toml/`; Odyssey
<https://github.com/yandex/odyssey> and `docs/configuration/*.md`,
`docs/features/*.md`; PgCat <https://github.com/postgresml/pgcat> and
`CONFIG.md`; Pgagroal
<https://github.com/pgagroal/pgagroal> (`doc/ARCHITECTURE.md`,
`doc/PIPELINES.md`, `doc/CONFIGURATION.md`, `doc/PERFORMANCE.md`,
`doc/SECURITY.md`); Pgpool-II
<https://github.com/pgpool/pgpool2> and `doc/src/sgml/connection-*.sgml`,
`performance.sgml`, `restrictions.sgml`.

## 3. PostgreSQL 18 protocol and server invariants

Sources: PostgreSQL 18 frontend/backend protocol chapter
<https://www.postgresql.org/docs/18/protocol.html> (overview, message flow,
SASL/SCRAM, formats, error fields) and `REL_18_STABLE` source
(`src/backend/tcop/postgres.c`, `src/backend/libpq/{auth,pqcomm}.c`,
`interfaces/libpq/{fe-protocol3,fe-exec}.c`).

| Topic | Invariant / cost | Safe optimization boundary |
|---|---|---|
| Framing | Every post-startup message is `type + Int32 length`; partial reads/writes must preserve exact boundaries; invalid length can desync. | Parse headers in place and forward payload slices; buffer only partial frames/rewrite needs. |
| Startup / SSL | Startup has no type byte; SSLRequest reply is exactly one byte before TLS; startup ends after AuthOk, ParameterStatus(es), BackendKeyData, ReadyForQuery. | Cache current ParameterStatus/BackendKeyData wire only if effective backend state matches; never replay stale GUC bytes after reset. |
| SCRAM-SHA-256 | Server chooses mechanism; SASLInitialResponse/SASLResponse; `AuthenticationSASLFinal` precedes AuthOk for SCRAM; channel binding ties to TLS endpoint. | Terminate auth at pooler with stored verifiers when possible; cache serialized auth only when salt/mechanism match. |
| Cancel key | BackendKeyData/CancelRequest arrive on separate connection; PG18 3.2 allows variable-length keys (4–256 bytes); libpq still commonly 3.0. | Keep keys opaque bytes; map client key to backend+epoch; revoke on release. Bloodpool currently accepts only 3.0/16-byte cancel requests; do not partially enable 3.2. |
| Simple Query | One Query may contain multiple statements in an implicit transaction; server returns exactly one RFQ per Query, stops on error; unnamed statement/portal are destroyed. | Do not split/rewrite multi-statement Query strings; track RFQ count, not CommandComplete. |
| Extended Parse/Bind/Describe/Execute | Parse allows one statement; unnamed statement lives until next unnamed Parse/simple Query; unnamed portal until next unnamed Bind/transaction end; Describe statement returns ParameterDescription+RowDescription, portal returns one RowDescription/NoData. | Rewrite only names; recompute length; preserve trailing format bytes; preserve response order/counts. |
| Execute / portals | Execute never returns RowDescription or RFQ; row limit can yield PortalSuspended; named portals die at transaction end; portal must stay on same backend. | Do not inject RFQ; keep transaction/portal affinity until clean idle. |
| Sync / Flush / errors | Sync commits/rolls back implicit transaction and sends RFQ; after extended error server skips messages until Sync; Flush forces output immediately. | Never inject/drop Sync; count RFQ per Sync; defer optional eviction until safe boundaries; forward errors verbatim. |
| ReadyForQuery status | `'I'` idle, `'T'` in transaction, `'E'` failed transaction; RFQ follows startup, simple Query, Sync, FunctionCall. | Release only when status `'I'` and no pending/extended/copy state; never release `'T'`/`'E'`. |
| Notice / ParameterStatus / Notification | Can arrive asynchronously, including idle/COPY; ParameterStatus changes on SET/SIGHUP/rollback; notifications follow LISTEN. | Forward immediately in order; cache current ParameterStatus bytes; `UNLISTEN *`/reset prevents leak. |
| COPY | CopyIn ignores Flush/Sync; CopyData boundaries arbitrary; CopyOut ends with CopyDone+CommandComplete; CopyBoth not poolable SQL. | Stream CopyData with framing-only pass-through; never treat copy boundaries as normal query boundaries. |
| Reset / prepared rewriting | Reused backend retains GUCs, prepared statements, portals, LISTEN, temp tables, advisory locks, role; prepared names are session-scoped; injected Parse/Close can desync error recovery. | Skip reset only when state is provably clean; batch eviction at Sync/RFQ boundary; suppress exactly injected responses; test DDL/Close/error paths. |

Unsafe ideas to reject: forwarding upstream cancel secrets; dropping/coalescing
across Flush/Sync; releasing backends in `'T'`/`'E'`/COPY/portal suspension;
assuming `SELECT`/`WITH` prefix means no side effects; sharing prepared names
or plans without session-context isolation; treating skipped messages between
error and Sync as having responses; rewriting/splitting multi-statement simple
queries; enabling PG18 3.2 keys partially.

## 4. Low-level Linux and Bloodpool transport findings

Verified by read-only inspection of pinned Blood 0.0.22 stdlib docs and
Bloodpool source; magnitudes are `[INFERENCE]` without profiling.

- Bloodpool already uses one epoll-backed `std.sys.Poll` loop (level-triggered),
  one shared 16 KiB `read_scratch`, direct `std.os.send` with
  `MSG_NOSIGNAL`/`EINTR`, `HIGH_WATER=262144`, per-client lazy buffers, and
  watcher-interest suppression. `std.sys.Net` accept/connect already sets
  `TCP_NODELAY`; backend `set_tcp_nodelay` in
  `internal/server/server_transport.blood` is redundant.
- `LOW_WATER=131072` is defined in `internal/server/server_state.blood` but not
  used; backpressure is threshold-triggered without hysteresis.
- Worker/auth/cancel wakeups use `std.sys.Waker` (eventfd on Linux). The loop
  drains worker channels at the top of every iteration plus on the waker token;
  a pending-work counter could remove the unconditional drain if profiling
  shows channel probes cost CPU.
- `POLL_TIMEOUT_NS=20ms` plus 10ms timer checks wake an idle loop ~50 times/s
  and can delay deadlines by up to ~20ms. `std.sys.TimerHeap` /
  `Poll.wait_timers` are available for deadline-driven waits.

Avoid for now: `io_uring` (ordering/TLS/container-seccomp complexity, SQPOLL
costs a core), `MSG_ZEROCOPY` (kernel docs say loopback has deferred copies and
no benefit), `sendmmsg`/`recvmmsg` (TCP byte stream; adds buffering/latency),
`TCP_CORK`/`MSG_MORE` on interactive traffic (latency risk), `TCP_QUICKACK`
everywhere (not sticky, repeated syscalls), explicit socket buffers on loopback
(disables autotuning, inflates RSS), edge-triggered epoll (current LT +
high-water pause is safe), `SO_REUSEPORT`/multi-worker under a 2-CPU cap,
unbounded buffer pooling under 1024 MiB, or replacing the 20ms timeout with
timeout 0 (busy loop). Further primary references:
Linux `tcp(7)`, `socket(7)`, `send(2)`, `epoll(7)`, `io_uring(7)`,
<https://docs.kernel.org/networking/ip-sysctl.html>,
<https://docs.kernel.org/networking/msg_zerocopy.html>.

## 5. Bloodpool hot-path audit (read-only)

Benchmark shapes verified in `scripts/compare-poolers.sh`: session steady is
10 clients with `-M prepared`; transaction/statement steady are 20 clients over
10 backends with `-M extended`; all churn uses `-M extended --connect`.

Per event-loop iteration: `now_ms`, two channel probes in
`drain_worker_results`, timer work every 10ms, then `advance_waiters` while
waiters exist, then `Poll.wait`. Dispatch is O(1) via `FdSlots` for clients and
backends; backend-id lookups still scan in `backend_index`.

- **Session steady:** each client owns a backend; steady relay is already
  read/send plus frame/state walking. No handoff or waiter scan after warmup.
  Residual costs: frame header/payload walks, two `now_ms` calls per batch,
  worker channel probes, 10ms timer scans, and `pool_mode` string comparison
  on backend completion.
- **Transaction/statement steady:** pooled waiters commonly trigger
  `head_has_pending_backend` (backend scan) + `try_prepare_head` (idle scan) +
  `count_key` (another scan); `try_remove(0)` shifts waiter Vec. Clean release
  calls `handoff_clean_head` (backend/waiter scans) and `activate_backend`
  re-feeds buffered query and recomputes/flushes watchers.
- **Churn:** session activation generates random cancel key per assignment
  (`generate_unique_key` only when `!pooled`), pushes cached ParameterStatus
  and synthetic key; client creation allocates three `Bytes` buffers; startup
  parsing copies/clones strings and performs duplicate lookups. Pooled modes
  avoid session key generation and reuse the 10 warm backends.

Existing strengths to preserve: in-place plaintext relay fast path, direct
send with copy only on partial/blocked write, reusable scratch, watcher
suppression, O(1) fd-slot dispatch, clean direct handoff, 30s server check
delay, cached ParameterStatus wire, and reset-free clean read-only reuse.

Audit risks/open questions to verify before changing behavior:

- Cancel-key generation and synthetic BackendKeyData are only in the
  `!pooled` branch of `activate_backend`; verify cancel routing in
  transaction/statement modes as a production correctness gap.
- TLS flush in `flush_client` clears `outbox` on `.Moved { n: _ }` without
  using `n`; verify whether TLS stream write always accepts the full slice or
  partial writes can drop bytes.
- `LOW_WATER` unused; backpressure has no hysteresis.
- Statement mode has no distinct release branch from transaction mode today;
  check README contract versus `RelayState.is_clean` before targeting it.
- Tests/profiling are needed for actual CPU distribution; audit did not run
  builds/benchmarks.

## 6. Ranked experiment backlog

Order is a working hypothesis, not a commitment. Profile first, change one
thing at a time, and keep only measured improvements that pass both benchmark
and held-out gates.

| Priority | Experiment | Evidence | Expected scope / impact | Gates |
|---|---|---|---|---|
| 1 | Collapse pool/waiter scans and pass known indices through handoff, release, and assignment | `internal/pool/pool.blood`: `try_prepare_head`, `head_has_pending_backend`, `handoff_clean_head`; `server_backend.blood`; `server.blood` waiter loop | Medium transaction/statement steady, low-medium pooled churn; avoids O(pool_size) scans per transaction | Pool unit tests, fairness/timeout, clean/dirty release, session/transaction/statement integration |
| 2 | Same-turn idle assignment without `input_buf` copy/waiter round-trip | `server_client.blood` queuing; `server_backend.blood` activate path | Medium transaction/statement churn when idle backend is available | Only when queue empty and backend fresh `AssignIdle`; startup/auth phases, buffered partial frames, shutdown/pause, partial overlap cases |
| 3 | Remove redundant watcher/flush recomputation around clean handoff and activation | `server_backend.blood` activation/release; `server_watch.blood` interest recomputation | Medium pooled steady; low session/churn | Exact writable/readable interest under TLS, backpressure, auth/waiting phases, pending outbox |
| 4 | Bounded buffer reuse/free-list plus head-offset partial flush instead of repeated `consume` memmove | `server_state.blood` `Client.new`; `server_connection.blood` outbox flush; `Bytes.consume` docs | All-mode churn allocator/copy reduction; steady mostly neutral | Partial writes/flush backpressure, alias/lifetime safety, TLS, RSS under 1024 MiB |
| 5 | Reduce per-connection auth/startup allocations, copies, and duplicate lookups | `server_lifecycle.blood` client creation; `server_auth.blood` startup/password parsing | Low-medium all-mode churn if allocator/auth CPU visible | Partial frames, coalesced startup/password, SCRAM/TLS, hostile lengths, auth_query |
| 6 | Gate unconditional `drain_worker_results` with pending-work count; keep waker/shutdown drain | `server.blood` loop; `server_workers.blood` drain | Small all-mode CPU savings; measure channel cost first | Auth_query success/failure, cancel jobs, shutdown/wakeup ordering |
| 7 | Direct clean-backend handoff on session disconnect | `server_connection.blood` close/detach; `pool.blood` handoff | Low-medium session churn | Terminate/force-discard/open-transaction safety, wait timeout, session probes |
| 8 | Cache `pool_mode` as boolean/enum in runtime config | `server_backend.blood`, `server_auth.blood`, reload path | Small all-mode micro cleanup; unlikely alone to beat noise | Config reload, mode tests |
| 9 | TimerHeap/`Poll.wait_timers` deadline-driven timers and timer-scan reduction | `server.blood` poll loop; `server_lifecycle.blood` `run_timers` | Long-run/idle wakeup savings; negligible on 90 s saturated runs | Timeout/expiry semantics, ordering, clock changes, shutdown |
| 10 | Batch CSPRNG cancel-key bytes and index cancel entries | `server_backend.blood` `generate_unique_key`; `pool.blood` `CancelRouter` | Low session churn; no pooled steady impact | CSPRNG unpredictability/uniqueness, release race, cancel routing in all modes |
| 11 | Reuse proven-safe SQL classification / skip repeated Parse SQL scans only after profiling | `relay.blood` `frontend_sql_is_safe`; `prepared.blood` `sql_is_readonly_select` | Small-medium transaction/statement steady; high overfit risk on select-only | Writes/DDL/SET/multi-statement/temp/advisory-lock held-out suite; never weaken safety for benchmark |
| 12 | Session parameter tracking/restoration versus long reset statement | `upstream.blood` `ParamCache`; `pool.blood` `reset_statement`; PgBouncer/Odyssey/PgDog docs | Production write/session workloads; not visible in select-only baseline | GUC/role/temp/prepared/advisory/listen isolation, reset failures/notices, compatibility |
| 13 | Global prepared-statement cache/plan reuse and unnamed protocol fast path | `wire/prepared.blood`; PgBouncer/PgDog/Odyssey/PgCat docs | Matters on held-out named-prepared transaction workload | Close/error ordering, DDL invalidation, cache bounds, unnamed replacement, session context |
| 14 | Production correctness features: abandoned-transaction recovery (`ROLLBACK`/drain+Sync), cancel routing in pooled modes, PG18 3.2 key support decision | Relay/pool state machine; PgDog/Odyssey/Odyssey cancel docs; PG18 protocol 3.2 | Correctness/availability, not primary benchmark CPU | Abrupt disconnect mid-transaction/mid-response, COPY, cancel race, protocol version negotiation |
| 15 | Remove redundant backend `set_tcp_nodelay` after connect if stdlib guarantee holds | `server_transport.blood`; Blood 0.0.22 stdlib docs | Tiny cleanup; no expected metric change | Verify `getsockopt`/stdlib behavior across platforms |
| Later | Multi-worker/SO_REUSEPORT scaling, io_uring event backend, sharding/load balancing/failover, process-per-client model | Odyssey/PgDog/PgCat/PgBouncer/pgagroal docs and low-level research | Multi-core/feature scaling; negative or neutral under the 2-CPU cap | Separate multi-CPU benchmark and peering/shared-state design; do not mix into the 2-CPU efficiency loop |

## 7. Primary sources checked

- PgBouncer: <https://www.pgbouncer.org/config.html>,
  <https://www.pgbouncer.org/features.html>,
  <https://www.pgbouncer.org/usage.html>,
  <https://www.pgbouncer.org/faq.html>.
- PgDog: <https://docs.pgdog.dev/>, feature pages for connection pooler,
  transaction/session mode, connection recovery, prepared statements, load
  balancer/healthchecks, and configuration reference pages; README
  <https://github.com/pgdogdev/pgdog>.
- Odyssey: <https://github.com/yandex/odyssey>, `docs/configuration/global.md`,
  `rules.md`, `query-parsing.md`, `listen.md`, `overview.md`,
  `docs/features/pooling.md`, `balancing.md`, `catchup-timeout.md`.
- PgCat: <https://github.com/postgresml/pgcat>, `CONFIG.md`.
- Pgagroal: <https://github.com/pgagroal/pgagroal> (`README.md`,
  `doc/ARCHITECTURE.md`, `doc/PIPELINES.md`, `doc/CONFIGURATION.md`,
  `doc/PERFORMANCE.md`, `doc/SECURITY.md`, `doc/GETTING_STARTED.md`).
- Pgpool-II: <https://github.com/pgpool/pgpool2> (`doc/src/sgml/` connection
  pooling/settings, runtime, performance, healthcheck, restrictions).
- PostgreSQL 18:
  <https://www.postgresql.org/docs/18/protocol.html> and related protocol
  sections; <https://www.postgresql.org/docs/18/pgbench.html>;
  `REL_18_STABLE` source (`tcop/postgres.c`, `libpq/auth.c`, `pqcomm.c`,
  `interfaces/libpq/fe-protocol3.c`, `fe-exec.c`, `src/bin/pgbench/`).
- Linux: `tcp(7)`, `socket(7)`, `send(2)`, `recvmsg`/`sendmsg`, `epoll(7)`,
  `io_uring(7)`, `eventfd(2)`, `timerfd_create(2)`, `mallopt(3)`,
  <https://docs.kernel.org/networking/ip-sysctl.html>,
  <https://docs.kernel.org/networking/msg_zerocopy.html>.
- Local: `autoresearch.sh`, `scripts/compare-poolers.sh`, `scripts/bench.sh`,
  `docs/market-pooler-techniques.md`, `internal/server/*.blood`,
  `internal/pool/pool.blood`, `internal/relay/relay.blood`,
  `internal/wire/prepared.blood`, `internal/upstream/upstream.blood`,
  `internal/authquery/authquery.blood`.
