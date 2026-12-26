#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# Canonical benchmark harness for Bloodpool performance iteration.
#
# The all-pooler market comparison is a one-time baseline/goal, not part of the
# per-iteration loop. By default this harness benchmarks Bloodpool only across
# every pooling mode (session, transaction, statement) and workload (steady
# persistent clients, connection churn).
#
# Primary metric: market_cpu_goal_ratio (higher is better). Each scenario's
# goal is the best external pooler's CPU microseconds per transaction from the
# one-time full all-pooler baseline measured with this harness under the same
# resource limits and duration. The metric is the minimum goal / Bloodpool
# CPU-us across all measured scenarios: 1.0 means matching the market leader
# in every mode and workload; >1.0 beats it.
#
# One-time full market baseline (run once, not each iteration):
#   AUTORESEARCH_POOLERS=direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal \
#     bash autoresearch.sh
# Canonical market baseline: 2026-12-26, all 3 modes, 1 run of 90s + 3s warmup per
# target/workload, 2 CPU cores and 1024 MiB per pooler target.
# The per-iteration default is AUTORESEARCH_POOLERS=bloodpool.
#
# Resource limits isolate performance measurements from host CPU/memory
# contention: every pooler target is capped at AUTORESEARCH_CPU_LIMIT cores
# (default 2) and AUTORESEARCH_MEMORY_LIMIT_MIB MiB (default 1024).
#
# Benchmark coverage:
#   modes: session (pgbench -M prepared), transaction (extended), statement (extended)
#   workloads: steady (persistent clients), churn (pgbench --connect)
#   target: bloodpool (default); full pooler set available via AUTORESEARCH_POOLERS
#   defaults: 1 run, 90s measured + 3s warmup, scale 1, 20 clients, 20 jobs
#
# Secondary metrics: bloodpool per-mode and per-workload CPU us/tx and TPS,
# optional competitor ratios when AUTORESEARCH_POOLERS includes them, and
# machine metadata. Correctness is gated by unit tests and feature probes but
# feature counts are not emitted as benchmark metrics. Deterministic workload:
# fixed pgbench parameters, fresh PostgreSQL data dir, local pinned Docker
# images only, no network/time-of-day inputs.
#
# Diagnostic environment variables (canonical defaults used when unset):
#   AUTORESEARCH_MODES, AUTORESEARCH_RUNS, AUTORESEARCH_DURATION,
#   AUTORESEARCH_WARMUP, AUTORESEARCH_SCALE, AUTORESEARCH_CLIENTS,
#   AUTORESEARCH_JOBS, AUTORESEARCH_POOLERS,
#   AUTORESEARCH_CPU_LIMIT, AUTORESEARCH_MEMORY_LIMIT_MIB

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
MODES="${AUTORESEARCH_MODES:-session,transaction,statement}"
RUNS="${AUTORESEARCH_RUNS:-1}"
DURATION="${AUTORESEARCH_DURATION:-90}"
WARMUP="${AUTORESEARCH_WARMUP:-3}"
SCALE="${AUTORESEARCH_SCALE:-1}"
CLIENTS="${AUTORESEARCH_CLIENTS:-20}"
JOBS="${AUTORESEARCH_JOBS:-$CLIENTS}"
POOLERS="${AUTORESEARCH_POOLERS:-bloodpool}"
CPU_LIMIT="${AUTORESEARCH_CPU_LIMIT:-2}"
MEMORY_LIMIT_MIB="${AUTORESEARCH_MEMORY_LIMIT_MIB:-1024}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bloodpool-autoresearch.XXXXXX")"
PG_CONTAINER="autoresearch-pg-$$"
CERT_DIR="${WORK_DIR}/certs"
PG_PORT=""
POOLER_BIN="${WORK_DIR}/bloodpool"

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  set +e
  if [[ -n "$PG_CONTAINER" ]]; then
    docker rm --force "$PG_CONTAINER" >/dev/null 2>&1
  fi
  rm -rf -- "$WORK_DIR"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

die() {
  printf '[autoresearch] ERROR: %s\n' "$*" >&2
  exit 1
}

find_free_port() {
  python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

make_certs() {
  mkdir -p "$CERT_DIR"
  chmod 755 "$CERT_DIR"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
    -subj "/CN=bloodpool-test-ca" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "${CERT_DIR}/ca.key" -out "${CERT_DIR}/ca.crt" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes -days 2 \
    -subj "/CN=localhost" \
    -keyout "${CERT_DIR}/server.key" -out "${CERT_DIR}/server.csr" >/dev/null 2>&1
  cat >"${CERT_DIR}/ext.cnf" <<'EOF'
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:localhost,IP:127.0.0.1
EOF
  openssl x509 -req -in "${CERT_DIR}/server.csr" \
    -CA "${CERT_DIR}/ca.crt" -CAkey "${CERT_DIR}/ca.key" -CAcreateserial \
    -out "${CERT_DIR}/server.crt" -days 2 -sha256 \
    -extfile "${CERT_DIR}/ext.cnf" >/dev/null 2>&1
  chmod 644 "${CERT_DIR}/ca.crt" "${CERT_DIR}/server.crt"
  chmod 600 "${CERT_DIR}/server.key" "${CERT_DIR}/ca.key"
}

resolve_toolchain() {
  if ! command -v clang >/dev/null 2>&1; then
    local clang_bin clang_dir
    for clang_bin in "$HOME"/.local/share/mise/installs/clang/*/bin/clang; do
      if [[ -x "$clang_bin" ]]; then
        clang_dir="$(dirname "$clang_bin")"
        export PATH="${clang_dir}:${PATH}"
        export BLOOD_CC="$clang_bin"
        break
      fi
    done
  fi
  if ! command -v blood >/dev/null 2>&1; then
    local blood_bin blood_dir
    for blood_bin in "$HOME"/.local/share/mise/installs/github-anomalyco-blood/*/blood; do
      if [[ -x "$blood_bin" ]]; then
        blood_dir="$(dirname "$blood_bin")"
        export PATH="${blood_dir}:${PATH}"
        break
      fi
    done
  fi
}

run_blood() {
  resolve_toolchain
  if command -v blood >/dev/null 2>&1; then
    blood "$@"
  else
    MISE_AUTO_INSTALL=0 mise exec -- blood "$@"
  fi
}

build_pooler() {
  mkdir -p "$WORK_DIR/bin" "$WORK_DIR/logs"
  if ! run_blood build bloodpool.main -o "$POOLER_BIN" >"${WORK_DIR}/logs/build.log" 2>&1; then
    cat "${WORK_DIR}/logs/build.log" >&2
    die "bloodpool build failed"
  fi
}

run_unit_tests() {
  if ! run_blood test >"${WORK_DIR}/logs/test.log" 2>&1; then
    cat "${WORK_DIR}/logs/test.log" >&2
    die "unit tests failed"
  fi
  printf '[autoresearch] unit tests passed\n' >&2
}

start_postgres() {
  local attempt
  PG_PORT="$(find_free_port)"
  make_certs
  docker rm --force "$PG_CONTAINER" >/dev/null 2>&1 || true
  if ! docker run --detach --name "$PG_CONTAINER" \
    --env POSTGRES_PASSWORD=bloodpool_test \
    --env POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
    --env POSTGRES_DB=postgres \
    --publish "127.0.0.1:${PG_PORT}:5432" \
    --volume "${CERT_DIR}:/host-certs:ro" \
    --entrypoint bash \
    "$POSTGRES_IMAGE" -c \
    "install -d -o postgres -g postgres -m 700 /certs && install -o postgres -g postgres -m 600 /host-certs/server.key /certs/server.key && install -o postgres -g postgres -m 644 /host-certs/server.crt /certs/server.crt && install -o postgres -g postgres -m 644 /host-certs/ca.crt /certs/ca.crt && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/certs/server.crt -c ssl_key_file=/certs/server.key" \
    >"${WORK_DIR}/logs/postgres-run.log" 2>&1; then
    cat "${WORK_DIR}/logs/postgres-run.log" >&2
    die "failed to start PostgreSQL container"
  fi
  for ((attempt = 0; attempt < 150; attempt++)); do
    if docker exec --env PGPASSWORD=bloodpool_test "$PG_CONTAINER" \
      psql --host 127.0.0.1 --port 5432 --username postgres --dbname postgres \
      --no-psqlrc --tuples-only --no-align --command 'SELECT 1' \
      >/dev/null 2>&1; then
      printf '[autoresearch] PostgreSQL ready on 127.0.0.1:%s (container %s)\n' \
        "$PG_PORT" "$PG_CONTAINER" >&2
      return 0
    fi
    if ! docker inspect "$PG_CONTAINER" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
  docker logs "$PG_CONTAINER" >&2 2>&1 || true
  die "PostgreSQL container did not become ready"
}

run_feature_probes() {
  if ! python3 scripts/parity_probe.py \
    --binary "$POOLER_BIN" \
    --pg-container "$PG_CONTAINER" \
    --pg-port "$PG_PORT" \
    --pg-password bloodpool_test \
    --ca-cert "${CERT_DIR}/ca.crt" \
    --server-cert "${CERT_DIR}/server.crt" \
    --server-key "${CERT_DIR}/server.key" \
    --work-dir "${WORK_DIR}/probe" \
    >"${WORK_DIR}/probe.out" 2>"${WORK_DIR}/probe.err"; then
    cat "${WORK_DIR}/probe.out" >&2
    cat "${WORK_DIR}/probe.err" >&2
    die "feature probe failed"
  fi
  grep -q '^METRIC feature_score=' "${WORK_DIR}/probe.out" \
    || die "feature probe did not emit feature_score"
  awk -F= '
    $1 == "METRIC feature_score" && ($2 + 0) >= 100 { ok = 1 }
    END { exit(ok ? 0 : 1) }
  ' "${WORK_DIR}/probe.out" \
    || die "feature_score dropped below 100"
  printf '[autoresearch] feature probes passed\n' >&2
}

validate_modes() {
  local mode
  local -a modes=()
  IFS=',' read -r -a modes <<< "$MODES"
  if (( ${#modes[@]} == 0 )); then
    die "AUTORESEARCH_MODES must not be empty"
  fi
  for mode in "${modes[@]}"; do
    case "$mode" in
      session|transaction|statement) ;;
      *) die "invalid mode in AUTORESEARCH_MODES: '${mode}'" ;;
    esac
  done
}

run_performance_benchmark() {
  local mode
  local -a modes=()
  validate_modes
  IFS=',' read -r -a modes <<< "$MODES"
  for mode in "${modes[@]}"; do
    printf '[autoresearch] running mode=%s runs=%s duration=%ss warmup=%ss clients=%s jobs=%s scale=%s cpu_limit=%s memory_limit_mib=%s\n' \
      "$mode" "$RUNS" "$DURATION" "$WARMUP" "$CLIENTS" "$JOBS" "$SCALE" "$CPU_LIMIT" "$MEMORY_LIMIT_MIB" >&2
    POSTGRES_IMAGE="$POSTGRES_IMAGE" \
    POOLER_BIN="$POOLER_BIN" \
    POOLER_CPU_LOG="${WORK_DIR}/pooler-cpu-${mode}.tsv" \
    scripts/compare-poolers.sh \
      --mode "$mode" \
      --poolers "$POOLERS" \
      --runs "$RUNS" \
      --duration "$DURATION" \
      --warmup "$WARMUP" \
      --scale "$SCALE" \
      --clients "$CLIENTS" \
      --jobs "$JOBS" \
      --cpu-limit "$CPU_LIMIT" \
      --memory-limit "$MEMORY_LIMIT_MIB" \
      --results-out "${WORK_DIR}/bench-${mode}.tsv" \
      --markdown-out "${WORK_DIR}/bench-${mode}.md" \
      >"${WORK_DIR}/bench-${mode}.stdout" 2>"${WORK_DIR}/bench-${mode}.stderr" \
      || {
        cat "${WORK_DIR}/bench-${mode}.stderr" >&2
        cat "${WORK_DIR}/bench-${mode}.stdout" >&2
        die "performance benchmark failed for mode ${mode}"
      }
    printf '[autoresearch] completed mode=%s\n' "$mode" >&2
  done
}

emit_metrics() {
  python3 - "$WORK_DIR" "$MODES" "$RUNS" "$DURATION" "$WARMUP" "$CLIENTS" "$JOBS" "$SCALE" "$POOLERS" "$CPU_LIMIT" "$MEMORY_LIMIT_MIB" <<'PY'
import statistics
import sys
from pathlib import Path

work_dir = Path(sys.argv[1])
modes = [m for m in sys.argv[2].split(",") if m]
runs = int(sys.argv[3])
duration = sys.argv[4]
warmup = sys.argv[5]
clients = sys.argv[6]
jobs = sys.argv[7]
scale = sys.argv[8]
poolers_raw = sys.argv[9]
cpu_limit = sys.argv[10]
memory_limit_mib = sys.argv[11]
workloads = ["steady", "churn"]

# Uniform all-pooler market baseline (2026-12-26):
# 1 run of 90s + 3s warmup per target/workload, 2 CPU cores / 1024 MiB per pooler.
# Best external pooler CPU microseconds per transaction in each scenario.
# PgBouncer was the best external pooler in every baseline scenario.
GOAL_CPU_US = {
    ("session", "steady"): 166.167,
    ("session", "churn"): 715.881,
    ("transaction", "steady"): 194.743,
    ("transaction", "churn"): 518.312,
    ("statement", "steady"): 144.602,
    ("statement", "churn"): 497.855,
}

tps = {}
cpu_us = {}
headers = {}
skipped = []

for mode in modes:
    results_path = work_dir / f"bench-{mode}.tsv"
    cpu_path = work_dir / f"pooler-cpu-{mode}.tsv"
    if not results_path.is_file():
        sys.exit(f"missing results file for mode {mode}: {results_path}")
    if not cpu_path.is_file():
        sys.exit(f"missing CPU log for mode {mode}: {cpu_path}")
    mode_header = None
    for raw in results_path.read_text().splitlines():
        if raw.startswith("# "):
            line = raw[2:]
            if "=" in line:
                k, v = line.split("=", 1)
                if k == "skipped":
                    skipped.append(f"{mode}: {v}")
                elif mode not in headers and k not in ("date_utc",):
                    headers[k] = v
                if k == "mode":
                    mode_header = v
            continue
        if not raw or raw.startswith("target\t"):
            continue
        f = raw.split("\t")
        if len(f) != 9:
            sys.exit(f"malformed results row in {results_path}: {raw!r}")
        target, workload, run_s, tps_s, _p50, _p95, _p99, _maxb, failed_s = f
        if int(failed_s) != 0:
            sys.exit(f"failed transactions recorded for {mode}/{target}/{workload}/run {run_s}")
        run = int(run_s)
        key = (mode, target, workload, run)
        if key in tps:
            sys.exit(f"duplicate results row for {key}")
        tps[key] = float(tps_s)
    if mode_header != mode:
        sys.exit(f"results header mode {mode_header!r} does not match requested mode {mode!r}")

    for raw in cpu_path.read_text().splitlines():
        if not raw or raw.startswith("#") or raw.startswith("target\t"):
            continue
        f = raw.split("\t")
        if len(f) != 5:
            sys.exit(f"malformed CPU row in {cpu_path}: {raw!r}")
        target, workload, run_s, cpu_s, tx_s = f
        run = int(run_s)
        transactions = float(tx_s)
        if transactions <= 0:
            sys.exit(f"non-positive transactions for CPU row {mode}/{target}/{workload}/{run}")
        key = (mode, target, workload, run)
        if key in cpu_us:
            sys.exit(f"duplicate CPU row for {key}")
        cpu_us[key] = (float(cpu_s) / transactions) * 1_000_000.0

scenario_count = 0
all_perf_scenarios = []
all_cpu_scenarios = []
all_goal_scenarios = []
mode_perf_ratios = {}
mode_cpu_ratios = {}
mode_goal_ratios = {}

for mode in modes:
    scenario_perf = []
    scenario_cpu = []
    scenario_goal = []
    for workload in workloads:
        targets = sorted({
            t for (m, t, w, _r) in tps.keys() if m == mode and w == workload
        })
        if "bloodpool" not in targets:
            sys.exit(f"missing bloodpool results for {mode}/{workload}")
        competitors = [t for t in targets if t not in ("direct", "bloodpool")]
        for target in targets:
            for r in range(1, runs + 1):
                if (mode, target, workload, r) not in tps:
                    sys.exit(f"missing TPS sample for {mode}/{target}/{workload} run {r}")
        for target in ["bloodpool"] + competitors:
            for r in range(1, runs + 1):
                key = (mode, target, workload, r)
                if key not in cpu_us:
                    sys.exit(f"missing CPU sample for {mode}/{target}/{workload} run {r}")
                if cpu_us[key] <= 0:
                    sys.exit(f"non-positive CPU sample for {mode}/{target}/{workload} run {r}")

        b_tps = [tps[(mode, "bloodpool", workload, r)] for r in range(1, runs + 1)]
        b_cpu = [cpu_us[(mode, "bloodpool", workload, r)] for r in range(1, runs + 1)]
        for target in targets:
            t_vals = [tps[(mode, target, workload, r)] for r in range(1, runs + 1)]
            print(f"METRIC {target}_{mode}_{workload}_tps={statistics.median(t_vals):.3f}")
        for target in ["bloodpool"] + competitors:
            c_vals = [cpu_us[(mode, target, workload, r)] for r in range(1, runs + 1)]
            print(f"METRIC {target}_{mode}_{workload}_cpu_us={statistics.median(c_vals):.3f}")

        perf_vs = {}
        if competitors:
            for competitor in competitors:
                c_tps = [tps[(mode, competitor, workload, r)] for r in range(1, runs + 1)]
                perf_round = [b_tps[i] / c_tps[i] for i in range(runs)]
                perf_vs[competitor] = statistics.median(perf_round)
                print(f"METRIC perf_{mode}_{workload}_vs_{competitor}={perf_vs[competitor]:.4f}")
        elif "direct" in targets:
            d_tps = [tps[(mode, "direct", workload, r)] for r in range(1, runs + 1)]
            perf_vs["direct"] = statistics.median([b_tps[i] / d_tps[i] for i in range(runs)])
            print(f"METRIC perf_{mode}_{workload}_vs_direct={perf_vs['direct']:.4f}")
        if perf_vs:
            perf_ratio = min(perf_vs.values())
            print(f"METRIC perf_{mode}_{workload}_ratio={perf_ratio:.4f}")
            scenario_perf.append(perf_ratio)
            all_perf_scenarios.append(perf_ratio)

        cpu_vs = {}
        for competitor in competitors:
            c_cpu = [cpu_us[(mode, competitor, workload, r)] for r in range(1, runs + 1)]
            cpu_vs[competitor] = statistics.median(
                [c_cpu[i] / b_cpu[i] for i in range(runs)]
            )
            print(f"METRIC cpu_{mode}_{workload}_vs_{competitor}={cpu_vs[competitor]:.4f}")
        if cpu_vs:
            cpu_ratio = min(cpu_vs.values())
            print(f"METRIC cpu_{mode}_{workload}_ratio={cpu_ratio:.4f}")
            scenario_cpu.append(cpu_ratio)
            all_cpu_scenarios.append(cpu_ratio)

        goal_key = (mode, workload)
        if goal_key in GOAL_CPU_US:
            goal = GOAL_CPU_US[goal_key]
            b_med_cpu = statistics.median(b_cpu)
            goal_ratio = goal / b_med_cpu
            print(f"METRIC goal_cpu_us_{mode}_{workload}={goal:.3f}")
            print(f"METRIC market_cpu_ratio_{mode}_{workload}={goal_ratio:.4f}")
            scenario_goal.append(goal_ratio)
            all_goal_scenarios.append(goal_ratio)
        scenario_count += 1

    if scenario_perf:
        mode_perf_ratios[mode] = min(scenario_perf)
        print(f"METRIC perf_{mode}_ratio={mode_perf_ratios[mode]:.4f}")
    if scenario_cpu:
        mode_cpu_ratios[mode] = min(scenario_cpu)
        print(f"METRIC cpu_{mode}_ratio={mode_cpu_ratios[mode]:.4f}")
    if scenario_goal:
        mode_goal_ratios[mode] = min(scenario_goal)
        print(f"METRIC market_cpu_ratio_{mode}={mode_goal_ratios[mode]:.4f}")

if all_perf_scenarios:
    print(f"METRIC perf_ratio={min(all_perf_scenarios):.4f}")
if all_cpu_scenarios:
    print(f"METRIC cpu_perf_ratio={min(all_cpu_scenarios):.4f}")
if all_goal_scenarios:
    print(f"METRIC market_cpu_goal_ratio={min(all_goal_scenarios):.4f}")
print(f"METRIC scenarios_measured={scenario_count}")

# Machine metadata from the first results header, plus human-readable output.
for key in (
    "host", "os", "kernel", "arch", "cpus", "cpu_model",
    "cpu_sockets", "cpu_cores_per_socket", "cpu_threads_per_core",
    "mem_total_mib", "mem_available_mib_at_start", "swap_total_mib",
    "cgroup_cpu_max", "cgroup_mem_max", "loadavg_1_5_15_at_start",
    "docker_server", "pooler_cpu_limit_cores", "pooler_cpu_quota_percent",
    "pooler_memory_limit_mib",
):
    if key in headers:
        value = headers[key]
        print(f"ASI machine_{key}={value}")
print(
    "[autoresearch] machine "
    f"host={headers.get('host', '?')} "
    f"os={headers.get('os', '?')} "
    f"kernel={headers.get('kernel', '?')} "
    f"arch={headers.get('arch', '?')} "
    f"cpus={headers.get('cpus', '?')} "
    f"cpu_model={headers.get('cpu_model', '?')} "
    f"sockets={headers.get('cpu_sockets', '?')} "
    f"cores_per_socket={headers.get('cpu_cores_per_socket', '?')} "
    f"threads_per_core={headers.get('cpu_threads_per_core', '?')} "
    f"mem_total_mib={headers.get('mem_total_mib', '?')} "
    f"mem_available_mib_at_start={headers.get('mem_available_mib_at_start', '?')} "
    f"swap_total_mib={headers.get('swap_total_mib', '?')} "
    f"cgroup_cpu_max={headers.get('cgroup_cpu_max', '?')} "
    f"cgroup_mem_max={headers.get('cgroup_mem_max', '?')} "
    f"loadavg_start={headers.get('loadavg_1_5_15_at_start', '?')} "
    f"docker={headers.get('docker_server', '?')} "
    f"pooler_cpu_limit={headers.get('pooler_cpu_limit_cores', '?')} "
    f"pooler_memory_limit_mib={headers.get('pooler_memory_limit_mib', '?')}",
    file=sys.stderr,
)
if skipped:
    print("[autoresearch] skipped combinations:", file=sys.stderr)
    for note in skipped:
        print(f"[autoresearch]   {note}", file=sys.stderr)
print(
    "[autoresearch] run config: "
    f"modes={','.join(modes)} runs={runs} duration={duration}s warmup={warmup}s "
    f"clients={clients} jobs={jobs} scale={scale} poolers={poolers_raw} "
    f"cpu_limit={cpu_limit} memory_limit_mib={memory_limit_mib}",
    file=sys.stderr,
)
PY
}

build_pooler
run_unit_tests
start_postgres
run_feature_probes
run_performance_benchmark
emit_metrics

printf '[autoresearch] harness complete\n' >&2
