#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

#/ Usage: scripts/compare-poolers.sh [OPTIONS]
#/
#/ Benchmark Bloodpool against direct PostgreSQL and other session-mode poolers
#/ on one host, one PostgreSQL image, one dataset, and one pgbench workload set.
#/
#/ Options:
#/   --poolers LIST      Comma-separated targets: direct,bloodpool,pgbouncer,pgcat
#/                       (default: direct,bloodpool,pgbouncer,pgcat)
#/   --runs N            Measured runs per target/workload (default: 3)
#/   --duration SEC      Measured pgbench duration in seconds (default: 10)
#/   --warmup SEC        Warmup duration before each measured run (default: 2)
#/   --scale N           pgbench scale factor (default: 5)
#/   --clients N         pgbench clients for --connect churn workload (default: 20)
#/   --jobs N            pgbench threads (default: clients)
#/   --baseline FILE     Compare this TSV results file with the new results
#/   --results-out FILE  Write raw TSV rows to FILE
#/   --markdown-out FILE Write the Markdown report to FILE (also printed)
#/   -h, --help          Show this help
#/
#/ Environment overrides:
#/   POSTGRES_IMAGE, PGBOUNCER_IMAGE, PGCAT_IMAGE, POOLER_BIN,
#/   POOL_SIZE, MAX_CLIENT_CONN, MAX_SERVER_CONNS,
#/   POOLER_CPU_LOG (optional TSV path for per-run pooler CPU accounting)
#/
#/ Results are machine-specific. Use --baseline on the same host to detect
#/ regressions; do not compare absolute TPS across different hosts.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
PGBOUNCER_IMAGE="${PGBOUNCER_IMAGE:-pgbouncer/pgbouncer@sha256:89f145c1f003340e9b38a37a8734013ec43d931abb9bd7ea739640f2348d4a67}"
PGCAT_IMAGE="${PGCAT_IMAGE:-ghcr.io/postgresml/pgcat@sha256:627761f6dcbc8c0d17809445d7441518e2452c6d4fbdcc2a9986871d9e3e1176}"
POOLER_BIN="${POOLER_BIN:-${REPO_ROOT}/bloodpool}"
POOLER_CPU_LOG="${POOLER_CPU_LOG:-}"
CLK_TCK="$(getconf CLK_TCK 2>/dev/null || printf '100')"

SCALE="${SCALE:-5}"
CLIENTS="${CLIENTS:-20}"
JOBS="${JOBS:-${CLIENTS}}"
DURATION="${DURATION:-10}"
WARMUP="${WARMUP:-2}"
RUNS="${RUNS:-3}"
POOL_SIZE="${POOL_SIZE:-10}"
MAX_CLIENT_CONN="${MAX_CLIENT_CONN:-100}"
MAX_SERVER_CONNS="${MAX_SERVER_CONNS:-50}"
SAMPLE_INTERVAL="${SAMPLE_INTERVAL:-0.2}"
POOLERS_RAW="${POOLERS:-direct,bloodpool,pgbouncer,pgcat}"
BASELINE_PATH="${BASELINE:-}"
RESULTS_OUT="${RESULTS_OUT:-}"
MARKDOWN_OUT="${MARKDOWN_OUT:-}"

PG_USER="postgres"
PG_DB="postgres"
PG_PASSWORD="bloodpool_test"
PG_PORT=""
PG_CONTAINER=""
WORK_DIR=""
RESULTS_FILE=""
STEADY_CLIENTS=0
STEADY_JOBS=0
DOCKER_VERSION=""
CURRENT_POOLER_PID=""
CURRENT_POOLER_CONTAINER=""
CURRENT_POOLER_LOG=""
SAMPLER_PID=""
SAMPLE_STOP_FILE=""
CONTAINERS=()
TARGETS=()
PGBENCH_ARGS=()

info() { printf '[INFO] %s\n' "$*" >&2; }
error() { printf '[ERROR] %s\n' "$*" >&2; }
fatal() { error "$*"; exit 1; }

usage() {
  grep '^#/' "$0" | cut -c4-
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --poolers|--baseline|--results-out|--markdown-out)
        if (( $# < 2 )); then
          fatal "missing value for $1"
        fi
        case "$1" in
          --poolers) POOLERS_RAW="$2" ;;
          --baseline) BASELINE_PATH="$2" ;;
          --results-out) RESULTS_OUT="$2" ;;
          --markdown-out) MARKDOWN_OUT="$2" ;;
        esac
        shift 2
        ;;
      --runs|--duration|--warmup|--scale|--clients|--jobs)
        if (( $# < 2 )); then
          fatal "missing value for $1"
        fi
        case "$1" in
          --runs) RUNS="$2" ;;
          --duration) DURATION="$2" ;;
          --warmup) WARMUP="$2" ;;
          --scale) SCALE="$2" ;;
          --clients) CLIENTS="$2" ;;
          --jobs) JOBS="$2" ;;
        esac
        shift 2
        ;;
      *)
        error "unknown argument: $1"
        usage >&2
        exit 2
        ;;
    esac
  done
}

require_positive_int() {
  local name="$1" value="$2"
  if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
    fatal "${name} must be a positive integer, got '${value}'"
  fi
}

require_nonnegative_int() {
  local name="$1" value="$2"
  if [[ ! "$value" =~ ^[0-9]+$ ]]; then
    fatal "${name} must be a non-negative integer, got '${value}'"
  fi
}

require_decimal() {
  local value="$1" label="$2"
  if [[ ! "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    fatal "${label}: expected numeric value, got '${value}'"
  fi
}

current_pooler_pid() {
  if [[ -n "${CURRENT_POOLER_PID:-}" ]]; then
    printf '%s\n' "$CURRENT_POOLER_PID"
  elif [[ -n "${CURRENT_POOLER_CONTAINER:-}" ]]; then
    docker inspect --format '{{.State.Pid}}' "$CURRENT_POOLER_CONTAINER" 2>/dev/null || true
  fi
}

process_cpu_ticks() {
  local pid="$1"
  local total=0 f line rest
  local -a fields
  if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
    printf '0\n'
    return 0
  fi
  for f in /proc/"$pid"/task/*/stat; do
    [[ -r "$f" ]] || continue
    line="$(<"$f")"
    rest="${line##*) }"
    IFS=' ' read -r -a fields <<<"$rest" || true
    if (( ${#fields[@]} >= 13 )); then
      total=$(( total + fields[11] + fields[12] ))
    fi
  done
  printf '%s\n' "$total"
}

validate_options() {
  require_positive_int "--scale" "$SCALE"
  require_positive_int "--clients" "$CLIENTS"
  require_positive_int "--jobs" "$JOBS"
  require_positive_int "--duration" "$DURATION"
  require_nonnegative_int "--warmup" "$WARMUP"
  require_positive_int "--runs" "$RUNS"
  require_positive_int "POOL_SIZE" "$POOL_SIZE"
  require_positive_int "MAX_CLIENT_CONN" "$MAX_CLIENT_CONN"
  require_positive_int "MAX_SERVER_CONNS" "$MAX_SERVER_CONNS"
  if (( JOBS > CLIENTS )); then
    fatal "--jobs (${JOBS}) cannot exceed --clients (${CLIENTS})"
  fi
  if (( POOL_SIZE > MAX_CLIENT_CONN )); then
    fatal "POOL_SIZE (${POOL_SIZE}) cannot exceed MAX_CLIENT_CONN (${MAX_CLIENT_CONN})"
  fi
  if (( POOL_SIZE > MAX_SERVER_CONNS )); then
    fatal "POOL_SIZE (${POOL_SIZE}) cannot exceed MAX_SERVER_CONNS (${MAX_SERVER_CONNS})"
  fi
  if [[ ! "$SAMPLE_INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]] || [[ ! "$SAMPLE_INTERVAL" =~ [1-9] ]]; then
    fatal "SAMPLE_INTERVAL must be a positive decimal, got '${SAMPLE_INTERVAL}'"
  fi
  if [[ -n "$BASELINE_PATH" ]] && [[ ! -f "$BASELINE_PATH" ]]; then
    fatal "baseline file not found: ${BASELINE_PATH}"
  fi
  STEADY_CLIENTS=$(( CLIENTS < POOL_SIZE ? CLIENTS : POOL_SIZE ))
  STEADY_JOBS=$(( JOBS < STEADY_CLIENTS ? JOBS : STEADY_CLIENTS ))
}

parse_targets() {
  local raw="$1" entry existing pos
  local -a entries=()
  TARGETS=()
  IFS=',' read -r -a entries <<< "$raw"
  if (( ${#entries[@]} == 0 )); then
    fatal "--poolers must not be empty"
  fi
  for entry in "${entries[@]}"; do
    case "$entry" in
      direct|bloodpool|pgbouncer|pgcat) ;;
      *) fatal "unsupported pooler target: '${entry}' (allowed: direct,bloodpool,pgbouncer,pgcat)" ;;
    esac
    if (( ${#TARGETS[@]} > 0 )); then
      for ((pos = 0; pos < ${#TARGETS[@]}; pos++)); do
        existing="${TARGETS[$pos]}"
        if [[ "$existing" == "$entry" ]]; then
          fatal "duplicate pooler target: '${entry}'"
        fi
      done
    fi
    TARGETS+=("$entry")
  done
}

has_target() {
  local wanted="$1" target
  for target in "${TARGETS[@]}"; do
    if [[ "$target" == "$wanted" ]]; then
      return 0
    fi
  done
  return 1
}

is_pid_running() {
  local pid="$1" stat_line rest
  stat_line="$(cat "/proc/${pid}/stat" 2>/dev/null)" || return 1
  if [[ -z "$stat_line" ]]; then
    return 1
  fi
  rest="${stat_line##*) }"
  if [[ "${rest%% *}" == "Z" ]]; then
    return 1
  fi
  return 0
}

stop_current_pooler() {
  local pid="${CURRENT_POOLER_PID:-}"
  local container="${CURRENT_POOLER_CONTAINER:-}"
  local attempt
  CURRENT_POOLER_PID=""
  CURRENT_POOLER_CONTAINER=""
  CURRENT_POOLER_LOG=""
  
  if [[ -n "$pid" ]]; then
    if is_pid_running "$pid"; then
      kill -TERM "$pid" 2>/dev/null || true
      for ((attempt = 0; attempt < 100; attempt++)); do
        if ! is_pid_running "$pid"; then
          break
        fi
        sleep 0.05
      done
      if is_pid_running "$pid"; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
    fi
    wait "$pid" 2>/dev/null || true
  fi

  if [[ -n "$container" ]]; then
    docker rm --force "$container" >/dev/null 2>&1 || true
  fi
}

cleanup() {
  local exit_code=$?
  local container
  trap - EXIT INT TERM
  set +e

  if [[ -n "${SAMPLE_STOP_FILE:-}" ]]; then
    touch "$SAMPLE_STOP_FILE" 2>/dev/null
  fi
  if [[ -n "${SAMPLER_PID:-}" ]]; then
    kill -TERM "$SAMPLER_PID" 2>/dev/null
    wait "$SAMPLER_PID" 2>/dev/null
    SAMPLER_PID=""
  fi

  stop_current_pooler

  if (( ${#CONTAINERS[@]} > 0 )); then
    for container in "${CONTAINERS[@]}"; do
      if [[ -n "$container" ]]; then
        docker rm --force "$container" >/dev/null 2>&1
      fi
    done
  fi

  if [[ -n "${WORK_DIR:-}" ]]; then
    rm --recursive --force -- "$WORK_DIR"
  fi
  exit "$exit_code"
}

port_is_open() {
  local port="$1" rc=0
  timeout 0.2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" 2>/dev/null || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    return 0
  fi
  return 1
}

find_free_port() {
  local attempt port rc
  if command -v python3 >/dev/null 2>&1; then
    python3 - <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
    return 0
  fi
  for ((attempt = 0; attempt < 500; attempt++)); do
    port=$((20000 + RANDOM % 20000))
    rc=0
    timeout 0.2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" 2>/dev/null || rc=$?
    if [[ "$rc" -eq 0 || "$rc" -eq 124 ]]; then
      continue
    fi
    printf '%s\n' "$port"
    return 0
  done
  fatal "could not find a free loopback port"
}

require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    fatal "docker is required"
  fi
  if ! DOCKER_VERSION="$(docker info --format '{{.ServerVersion}}' 2>/dev/null)"; then
    fatal "docker daemon is not reachable"
  fi
  if [[ -z "$DOCKER_VERSION" ]]; then
    fatal "could not read Docker server version"
  fi
}

build_bloodpool() {
  local need_build=0 newer
  if [[ ! -x "$POOLER_BIN" ]]; then
    need_build=1
  else
    newer="$(find "$REPO_ROOT" -maxdepth 1 -type f \
      \( -name '*.blood' -o -name 'package.blood' -o -name 'package.lock' -o -name 'mise.toml' \) \
      -newer "$POOLER_BIN" -print -quit)"
    if [[ -n "$newer" ]]; then
      need_build=1
    fi
  fi
  if (( need_build == 0 )); then
    return 0
  fi
  info "Building bloodpool (blood build bloodpool.main)"
  if command -v blood >/dev/null 2>&1; then
    if ! (cd "$REPO_ROOT" && blood build bloodpool.main -o "$POOLER_BIN"); then
      fatal "bloodpool build failed"
    fi
  else
    if ! command -v mise >/dev/null 2>&1; then
      fatal "blood or mise is required to build ${POOLER_BIN}"
    fi
    info "Building bloodpool with mise exec -- blood build bloodpool.main"
    if ! (cd "$REPO_ROOT" && mise exec -- blood build bloodpool.main -o "$POOLER_BIN"); then
      fatal "bloodpool build failed"
    fi
  fi
}

start_postgres() {
  local attempt
  PG_PORT="$(find_free_port)"
  PG_CONTAINER="compare-pg-$$-${RANDOM}"
  if ! docker run --detach --name "$PG_CONTAINER" \
    --env "POSTGRES_PASSWORD=${PG_PASSWORD}" \
    --env POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
    --env POSTGRES_DB=postgres \
    --publish "127.0.0.1:${PG_PORT}:5432" \
    "$POSTGRES_IMAGE" >/dev/null; then
    fatal "failed to start PostgreSQL container"
  fi
  CONTAINERS+=("$PG_CONTAINER")

  for ((attempt = 0; attempt < 240; attempt++)); do
    if docker exec --env "PGPASSWORD=${PG_PASSWORD}" "$PG_CONTAINER" \
      psql --host 127.0.0.1 --port 5432 --username "$PG_USER" --dbname postgres \
      --no-psqlrc --tuples-only --no-align --command 'SELECT 1' 2>/dev/null | grep -qx '1'; then
      info "PostgreSQL ready on 127.0.0.1:${PG_PORT}"
      return 0
    fi
    sleep 0.25
  done
  docker logs "$PG_CONTAINER" >&2 2>&1 || true
  fatal "PostgreSQL readiness check failed"
}

init_pgbench() {
  local out_file="$WORK_DIR/pgbench-init.out"
  local err_file="$WORK_DIR/pgbench-init.err"
  local rc=0
  info "Initializing pgbench tables (scale=${SCALE}, unlogged)"
  timeout --kill-after=10 180 docker run --rm --network host \
    --env "PGPASSWORD=${PG_PASSWORD}" \
    --env PGSSLMODE=disable \
    "$POSTGRES_IMAGE" \
    pgbench --host 127.0.0.1 --port "$PG_PORT" --username "$PG_USER" --dbname "$PG_DB" \
      --initialize --scale "$SCALE" --unlogged-tables \
      >"$out_file" 2>"$err_file" || rc=$?
  if (( rc != 0 )); then
    cat "$out_file" >&2 || true
    cat "$err_file" >&2 || true
    fatal "pgbench initialization failed with status ${rc}"
  fi
}

write_results_header() {
  local file="$1"
  {
    printf '# compare-poolers.sh results v1\n'
    printf '# date_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# host=%s\n' "$(uname -n)"
    printf '# kernel=%s\n' "$(uname -sr)"
    printf '# cpus=%s\n' "$(nproc)"
    printf '# docker_server=%s\n' "$DOCKER_VERSION"
    printf '# postgres_image=%s\n' "$POSTGRES_IMAGE"
    printf '# pgbouncer_image=%s\n' "$PGBOUNCER_IMAGE"
    printf '# pgcat_image=%s\n' "$PGCAT_IMAGE"
    printf '# scale=%s\n' "$SCALE"
    printf '# clients=%s\n' "$CLIENTS"
    printf '# jobs=%s\n' "$JOBS"
    printf '# steady_clients=%s\n' "$STEADY_CLIENTS"
    printf '# steady_jobs=%s\n' "$STEADY_JOBS"
    printf '# duration=%s\n' "$DURATION"
    printf '# warmup=%s\n' "$WARMUP"
    printf '# runs=%s\n' "$RUNS"
    printf '# pool_size=%s\n' "$POOL_SIZE"
    printf '# max_client_conn=%s\n' "$MAX_CLIENT_CONN"
    printf '# max_server_conns=%s\n' "$MAX_SERVER_CONNS"
    printf '# targets=%s\n' "$POOLERS_RAW"
    printf 'target\tworkload\trun\ttps\tp50_ms\tp95_ms\tp99_ms\tmax_backends\tfailed\n'
  } >"$file"
}

write_bloodpool_config() {
  local file="$1" port="$2"
  cat >"$file" <<EOF
listen_host = "127.0.0.1"
listen_port = ${port}
upstream_host = "127.0.0.1"
upstream_port = ${PG_PORT}
pool_mode = "session"
pool_size = ${POOL_SIZE}
max_client_conn = ${MAX_CLIENT_CONN}
max_server_conns = ${MAX_SERVER_CONNS}
wait_timeout_ms = 30000
idle_timeout_ms = 300000
connect_timeout_ms = 5000
shutdown_timeout_ms = 10000
log_level = "warn"

[[users]]
name = "${PG_USER}"
password = "${PG_PASSWORD}"
EOF
}

write_pgbouncer_config() {
  local dir="$1" port="$2"
  cat >"${dir}/pgbouncer.ini" <<EOF
[databases]
postgres = host=127.0.0.1 port=${PG_PORT} dbname=postgres pool_size=${POOL_SIZE} pool_mode=session

[pgbouncer]
listen_addr = 127.0.0.1
listen_port = ${port}
unix_socket_dir = /tmp
auth_type = plain
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = session
max_client_conn = ${MAX_CLIENT_CONN}
default_pool_size = ${POOL_SIZE}
min_pool_size = 0
reserve_pool_size = 0
max_db_connections = ${MAX_SERVER_CONNS}
max_prepared_statements = 100
server_reset_query = DISCARD ALL
ignore_startup_parameters = extra_float_digits
log_connections = 0
log_disconnections = 0
verbose = 0
EOF
  printf '"%s" "%s"\n' "$PG_USER" "$PG_PASSWORD" >"${dir}/userlist.txt"
}

write_pgcat_config() {
  local file="$1" port="$2"
  cat >"$file" <<EOF
[general]
host = "127.0.0.1"
port = ${port}
enable_prometheus_exporter = false
connect_timeout = 5000
idle_timeout = 300000
server_lifetime = 86400000
worker_threads = 5
admin_username = "admin"
admin_password = "admin"
log_client_connections = false
log_client_disconnections = false

[pools.postgres]
pool_mode = "session"
load_balancing_mode = "random"
default_role = "primary"
query_parser_enabled = false
primary_reads_enabled = false

[pools.postgres.users.0]
username = "${PG_USER}"
password = "${PG_PASSWORD}"
pool_size = ${POOL_SIZE}
min_pool_size = 0

[pools.postgres.shards.0]
servers = [["127.0.0.1", ${PG_PORT}, "primary"]]
database = "postgres"
EOF
  chmod 0600 "$file"
}

wait_for_port() {
  local port="$1" label="$2" attempt running
  for ((attempt = 0; attempt < 400; attempt++)); do
    if port_is_open "$port"; then
      return 0
    fi
    if [[ -n "${CURRENT_POOLER_PID:-}" ]] && ! is_pid_running "$CURRENT_POOLER_PID"; then
      cat "$CURRENT_POOLER_LOG" >&2 2>/dev/null || true
      fatal "${label} exited during startup"
    fi
    if [[ -n "${CURRENT_POOLER_CONTAINER:-}" ]]; then
      running="$(docker inspect --format '{{.State.Running}}' "$CURRENT_POOLER_CONTAINER" 2>/dev/null || printf 'false')"
      if [[ "$running" != "true" ]]; then
        docker logs "$CURRENT_POOLER_CONTAINER" >&2 2>&1 || true
        fatal "${label} container exited during startup"
      fi
    fi
    sleep 0.05
  done
  if [[ -n "${CURRENT_POOLER_LOG:-}" ]]; then
    cat "$CURRENT_POOLER_LOG" >&2 2>/dev/null || true
  fi
  if [[ -n "${CURRENT_POOLER_CONTAINER:-}" ]]; then
    docker logs "$CURRENT_POOLER_CONTAINER" >&2 2>&1 || true
  fi
  fatal "${label} did not listen on 127.0.0.1:${port} within timeout"
}

start_target() {
  local target="$1" port="$2"
  local target_dir="$WORK_DIR/targets"
  local cfg log name pid_cfg

  mkdir -p "$target_dir"
  CURRENT_POOLER_PID=""
  CURRENT_POOLER_CONTAINER=""
  CURRENT_POOLER_LOG=""

  case "$target" in
    bloodpool)
      cfg="${target_dir}/bloodpool-${port}.toml"
      log="${target_dir}/bloodpool-${port}.log"
      write_bloodpool_config "$cfg" "$port"
      "$POOLER_BIN" --config "$cfg" >"$log" 2>&1 &
      pid_cfg=$!
      CURRENT_POOLER_PID="$pid_cfg"
      CURRENT_POOLER_LOG="$log"
      ;;
    pgbouncer)
      cfg="${target_dir}/pgbouncer-${port}"
      mkdir -p "$cfg"
      write_pgbouncer_config "$cfg" "$port"
      name="compare-pgb-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        --network host \
        --user "$(id -u):$(id -g)" \
        --volume "${cfg}:/etc/pgbouncer:ro" \
        --entrypoint /opt/pgbouncer/pgbouncer \
        "$PGBOUNCER_IMAGE" /etc/pgbouncer/pgbouncer.ini >/dev/null; then
        fatal "failed to start pgbouncer container"
      fi
      CONTAINERS+=("$name")
      ;;
    pgcat)
      cfg="${target_dir}/pgcat-${port}.toml"
      write_pgcat_config "$cfg" "$port"
      name="compare-pgcat-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        --network host \
        --user "$(id -u):$(id -g)" \
        --volume "${cfg}:/etc/pgcat/pgcat.toml:ro" \
        --env RUST_LOG=warn \
        --entrypoint pgcat \
        "$PGCAT_IMAGE" --log-level warn /etc/pgcat/pgcat.toml >/dev/null; then
        fatal "failed to start pgcat container"
      fi
      CONTAINERS+=("$name")
      ;;
    *)
      fatal "cannot start target: ${target}"
      ;;
  esac

  wait_for_port "$port" "$target"
}

build_workload_args() {
  local workload="$1" duration="$2"
  PGBENCH_ARGS=()
  case "$workload" in
    churn)
      PGBENCH_ARGS=(-c "$CLIENTS" -j "$JOBS" -T "$duration" -S -n -M prepared --connect --random-seed=42)
      ;;
    steady)
      PGBENCH_ARGS=(-c "$STEADY_CLIENTS" -j "$STEADY_JOBS" -T "$duration" -S -n -M prepared --random-seed=42)
      ;;
    *)
      fatal "unknown workload: ${workload}"
      ;;
  esac
}

run_pgbench_plain() {
  local port="$1" out_file="$2" err_file="$3" timeout_secs="$4"
  shift 4
  timeout --kill-after=10 "$timeout_secs" docker run --rm --network host \
    --env "PGPASSWORD=${PG_PASSWORD}" \
    --env PGSSLMODE=disable \
    "$POSTGRES_IMAGE" \
    pgbench --host 127.0.0.1 --port "$port" --username "$PG_USER" --dbname "$PG_DB" \
      "$@" >"$out_file" 2>"$err_file"
}

run_pgbench_measured() {
  local name="$1" port="$2" log_dir="$3" time_limit="$4"
  shift 4
  timeout --kill-after=10 "$time_limit" docker run --rm --name "$name" --network host \
    --user "$(id -u):$(id -g)" \
    --volume "${log_dir}:/pgbench-log:rw" \
    --env "PGPASSWORD=${PG_PASSWORD}" \
    --env PGSSLMODE=disable \
    "$POSTGRES_IMAGE" \
    pgbench --host 127.0.0.1 --port "$port" --username "$PG_USER" --dbname "$PG_DB" \
      --log --log-prefix=/pgbench-log/run "$@"
}

parse_pgbench_processed() {
  local file="$1"
  awk '
    /^number of transactions actually processed:/ {
      v = $0
      sub(/^number of transactions actually processed:[[:space:]]*/, "", v)
      if (v !~ /^[0-9]+/) {
        bad = 1
        next
      }
      num = v
      sub(/[^0-9].*$/, "", num)
      print num
      found = 1
      exit
    }
    END {
      if (bad) exit 1
      if (!found) exit 1
    }
  ' "$file"
}

parse_pgbench_failed() {
  local file="$1"
  awk '
    /^number of failed transactions:/ {
      v = $0
      sub(/^number of failed transactions:[[:space:]]*/, "", v)
      if (v !~ /^[0-9]+/) {
        bad = 1
        next
      }
      num = v
      sub(/[^0-9].*$/, "", num)
      print num
      found = 1
      exit
    }
    END {
      if (bad) exit 1
      if (!found) exit 2
    }
  ' "$file"
}

assert_pgbench_clean() {
  local file="$1" label="$2"
  local processed failed rc
  if ! processed="$(parse_pgbench_processed "$file")"; then
    cat "$file" >&2 || true
    fatal "${label}: could not parse pgbench transaction count"
  fi
  if [[ ! "$processed" =~ ^[0-9]+$ ]] || (( processed <= 0 )); then
    fatal "${label}: invalid processed transaction count '${processed}'"
  fi

  rc=0
  failed="$(parse_pgbench_failed "$file")" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    if [[ ! "$failed" =~ ^[0-9]+$ ]]; then
      fatal "${label}: invalid failed transaction count '${failed}'"
    fi
    if (( failed != 0 )); then
      fatal "${label}: pgbench reported ${failed} failed transaction(s)"
    fi
  elif [[ "$rc" -ne 2 ]]; then
    cat "$file" >&2 || true
    fatal "${label}: malformed pgbench failure output"
  fi
}

extract_tps() {
  local file="$1"
  awk '
    /^tps = / {
      v = $0
      sub(/^tps =[[:space:]]*/, "", v)
      if (v !~ /^[0-9]+([.][0-9]+)?/) {
        bad = 1
        next
      }
      num = v
      sub(/[[:space:]].*$/, "", num)
      if (v ~ /without initial connection time|excluding connections establishing|including reconnection times/) {
        preferred = num
      } else if (first == "") {
        first = num
      }
    }
    END {
      if (bad) exit 1
      if (preferred != "") {
        print preferred
        exit 0
      }
      if (first != "") {
        print first
        exit 0
      }
      exit 1
    }
  ' "$file"
}

percentiles_from_logs() {
  local log_dir="$1" prefix="$2" label="$3"
  local -a files=()
  local latencies
  shopt -s nullglob
  files=("${log_dir}/${prefix}"*)
  shopt -u nullglob
  if (( ${#files[@]} == 0 )); then
    fatal "${label}: no pgbench transaction log files found in ${log_dir}"
  fi

  if ! latencies="$(awk '
    NF == 0 { next }
    {
      if (NF < 3 || $3 !~ /^[0-9]+$/) {
        bad = 1
        next
      }
      print $3
    }
    END { if (bad) exit 1 }
  ' "${files[@]}")"; then
    fatal "${label}: malformed pgbench transaction log"
  fi
  if [[ -z "$latencies" ]]; then
    fatal "${label}: pgbench transaction log contained no transactions"
  fi

  local count r50 r95 r99 pcts
  count="$(awk 'END { print NR }' <<<"$latencies")"
  if [[ ! "$count" =~ ^[1-9][0-9]*$ ]]; then
    fatal "${label}: invalid transaction log line count"
  fi
  r50=$(((50 * count + 99) / 100))
  r95=$(((95 * count + 99) / 100))
  r99=$(((99 * count + 99) / 100))
  if ! pcts="$(printf '%s\n' "$latencies" | sort -n | awk \
    -v n="$count" -v r50="$r50" -v r95="$r95" -v r99="$r99" '
      NR == r50 { p50 = $1 }
      NR == r95 { p95 = $1 }
      NR == r99 { p99 = $1 }
      END {
        if (NR != n) exit 1
        if (p50 == "" || p95 == "" || p99 == "") exit 1
        printf "%.3f %.3f %.3f\n", p50 / 1000.0, p95 / 1000.0, p99 / 1000.0
      }
    ')"; then
    fatal "${label}: could not compute latency percentiles from pgbench logs"
  fi
  printf '%s\n' "$pcts"
}

start_sampler() {
  local out_file="$1" stop_file="$2"
  local sample_sql
  sample_sql="SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') <> 'psql'"
  SAMPLE_STOP_FILE="$stop_file"
  (
    local max=0 count
    while [[ ! -e "$stop_file" ]]; do
      count="$(docker exec --env "PGPASSWORD=${PG_PASSWORD}" "$PG_CONTAINER" \
        psql --host 127.0.0.1 --port 5432 --username "$PG_USER" --dbname "$PG_DB" \
          --no-psqlrc --tuples-only --no-align --command "$sample_sql" 2>/dev/null || true)"
      if [[ "$count" =~ ^[0-9]+$ ]] && (( count > max )); then
        max="$count"
      fi
      printf '%s\n' "$max" >"$out_file"
      sleep "$SAMPLE_INTERVAL"
    done
  ) &
  SAMPLER_PID=$!
}

stop_sampler() {
  local out_file="$1" max=""
  if [[ -n "${SAMPLE_STOP_FILE:-}" ]]; then
    touch "$SAMPLE_STOP_FILE"
  fi
  if [[ -n "${SAMPLER_PID:-}" ]]; then
    wait "$SAMPLER_PID" || true
    SAMPLER_PID=""
  fi
  if [[ -s "$out_file" ]]; then
    max="$(tr -d '\r\n' <"$out_file")"
  fi
  printf '%s\n' "${max:-0}"
}

run_one_target() {
  local target="$1" workload="$2" round="$3"
  local port run_dir warm_out warm_err warm_timeout
  local out_file err_file pg_name stop_file max_backends sampler_out
  local rc tps pcts p50 p95 p99 label
  local cpu_pid="" cpu_ticks_start=0 cpu_ticks_end=0 cpu_seconds="" tx_count=""

  if [[ "$target" == "direct" ]]; then
    port="$PG_PORT"
  else
    port="$(find_free_port)"
    while [[ "$port" == "$PG_PORT" ]]; do
      port="$(find_free_port)"
    done
    start_target "$target" "$port"
  fi

  run_dir="${WORK_DIR}/pgbench/${workload}/${target}/run-${round}"
  mkdir -p "$run_dir"
  out_file="${run_dir}/measured.out"
  err_file="${run_dir}/measured.err"
  warm_out="${run_dir}/warmup.out"
  warm_err="${run_dir}/warmup.err"
  label="${target}/${workload}/run-${round}"

  if (( WARMUP > 0 )); then
    build_workload_args "$workload" "$WARMUP"
    warm_timeout=$((WARMUP + 60))
    info "${label}: warmup ${WARMUP}s"
    rc=0
    run_pgbench_plain "$port" "$warm_out" "$warm_err" "$warm_timeout" \
      "${PGBENCH_ARGS[@]}" || rc=$?
    if (( rc != 0 )); then
      cat "$warm_out" >&2 || true
      cat "$warm_err" >&2 || true
      if [[ -n "${CURRENT_POOLER_LOG:-}" ]]; then
        cat "$CURRENT_POOLER_LOG" >&2 || true
      fi
      if [[ -n "${CURRENT_POOLER_CONTAINER:-}" ]]; then
        docker logs "$CURRENT_POOLER_CONTAINER" >&2 2>&1 || true
      fi
      fatal "${label}: warmup failed with status ${rc}"
    fi
    assert_pgbench_clean "$warm_out" "${label} warmup"
    if ! grep -q '^query mode: prepared$' "$warm_out"; then
      fatal "${label}: warmup did not report prepared query mode"
    fi
  fi

  build_workload_args "$workload" "$DURATION"
  sampler_out="${run_dir}/sampler.max"
  stop_file="${run_dir}/sampler.stop"
  rm -f -- "$sampler_out" "$stop_file"
  start_sampler "$sampler_out" "$stop_file"

  if [[ -n "$POOLER_CPU_LOG" && "$target" != "direct" ]]; then
    cpu_pid="$(current_pooler_pid)"
    if [[ -z "$cpu_pid" ]]; then
      fatal "${label}: could not determine ${target} process id for CPU accounting"
    fi
    cpu_ticks_start="$(process_cpu_ticks "$cpu_pid")"
  fi

  pg_name="compare-pgbench-$$-${RANDOM}"
  CONTAINERS+=("$pg_name")
  info "${label}: measuring ${DURATION}s with ${PGBENCH_ARGS[*]}"
  rc=0
  run_pgbench_measured "$pg_name" "$port" "$run_dir" "$((DURATION + 60))" \
    "${PGBENCH_ARGS[@]}" >"$out_file" 2>"$err_file" || rc=$?
  if [[ -n "$cpu_pid" ]]; then
    cpu_ticks_end="$(process_cpu_ticks "$cpu_pid")"
  fi
  max_backends="$(stop_sampler "$sampler_out")"

  if (( rc != 0 )); then
    cat "$out_file" >&2 || true
    cat "$err_file" >&2 || true
    if [[ -n "${CURRENT_POOLER_LOG:-}" ]]; then
      cat "$CURRENT_POOLER_LOG" >&2 || true
    fi
    if [[ -n "${CURRENT_POOLER_CONTAINER:-}" ]]; then
      docker logs "$CURRENT_POOLER_CONTAINER" >&2 2>&1 || true
    fi
    fatal "${label}: measured run failed with status ${rc}"
  fi

  assert_pgbench_clean "$out_file" "$label"
  if ! grep -q '^query mode: prepared$' "$out_file"; then
    fatal "${label}: measured run did not report prepared query mode"
  fi
  if [[ ! "$max_backends" =~ ^[1-9][0-9]*$ ]]; then
    fatal "${label}: sampler did not observe any upstream client backend (got '${max_backends}')"
  fi
  if [[ "$target" != "direct" ]] && (( max_backends > POOL_SIZE )); then
    fatal "${label}: observed ${max_backends} upstream backends, exceeding pool_size ${POOL_SIZE}"
  fi
  if [[ "$target" != "direct" ]] && (( max_backends > MAX_SERVER_CONNS )); then
    fatal "${label}: observed ${max_backends} upstream backends, exceeding max_server_conns ${MAX_SERVER_CONNS}"
  fi

  if ! tps="$(extract_tps "$out_file")"; then
    cat "$out_file" >&2 || true
    fatal "${label}: could not parse tps from pgbench output"
  fi
  require_decimal "$tps" "${label} tps"

  if [[ -n "$cpu_pid" ]]; then
    if (( cpu_ticks_end < cpu_ticks_start )); then
      fatal "${label}: pooler CPU ticks went backwards"
    fi
    tx_count="$(awk '/number of transactions actually processed:/ { print $6; exit }' "$out_file")"
    if [[ ! "$tx_count" =~ ^[1-9][0-9]*$ ]]; then
      fatal "${label}: could not parse pgbench transaction count for CPU accounting"
    fi
    cpu_seconds="$(awk -v ticks="$((cpu_ticks_end - cpu_ticks_start))" -v hz="$CLK_TCK" 'BEGIN { printf "%.6f", ticks / hz }')"
    if [[ ! -e "$POOLER_CPU_LOG" || ! -s "$POOLER_CPU_LOG" ]]; then
      printf 'target\tworkload\trun\tcpu_seconds\ttransactions\n' >"$POOLER_CPU_LOG"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$target" "$workload" "$round" "$cpu_seconds" "$tx_count" \
      >>"$POOLER_CPU_LOG"
  fi

  if ! pcts="$(percentiles_from_logs "$run_dir" "run" "$label")"; then
    fatal "${label}: could not compute latencies"
  fi
  IFS=' ' read -r p50 p95 p99 <<<"$pcts"
  require_decimal "$p50" "${label} p50"
  require_decimal "$p95" "${label} p95"
  require_decimal "$p99" "${label} p99"

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$target" "$workload" "$round" "$tps" "$p50" "$p95" "$p99" "$max_backends" 0 \
    >>"$RESULTS_FILE"

  info "${label}: tps=${tps} p50=${p50}ms p95=${p95}ms p99=${p99}ms max_backends=${max_backends}"
  stop_current_pooler
}

summarize_results() {
  local input="$1" output="$2"
  {
    printf 'target\tworkload\truns\tmedian_tps\tmin_tps\tmax_tps\tmedian_p50\tmedian_p95\tmedian_p99\tmax_backends\tfailed\n'
    awk -F '\t' '
      function median(metric, key, count,    i, j, t) {
        for (i = 1; i <= count; i++) {
          vals[i] = data[metric, key, i] + 0
        }
        for (i = 2; i <= count; i++) {
          t = vals[i]
          j = i - 1
          while (j >= 1 && vals[j] > t) {
            vals[j + 1] = vals[j]
            j--
          }
          vals[j + 1] = t
        }
        if (count % 2 == 1) {
          return vals[(count + 1) / 2]
        }
        return (vals[count / 2] + vals[count / 2 + 1]) / 2
      }
      /^#/ || $1 == "target" || NF == 0 { next }
      {
        key = $1 SUBSEP $2
        if (!(key in seen)) {
          seen[key] = 1
          keys[++key_count] = key
          target[key] = $1
          workload[key] = $2
          maxb[key] = 0
          failed[key] = 0
        }
        idx = ++count[key]
        data["tps", key, idx] = $4 + 0
        data["p50", key, idx] = $5 + 0
        data["p95", key, idx] = $6 + 0
        data["p99", key, idx] = $7 + 0
        if ($8 + 0 > maxb[key]) {
          maxb[key] = $8 + 0
        }
        failed[key] += $9 + 0
      }
      END {
        for (k = 1; k <= key_count; k++) {
          key = keys[k]
          n = count[key]
          min_tps = data["tps", key, 1] + 0
          max_tps = min_tps
          for (i = 2; i <= n; i++) {
            v = data["tps", key, i] + 0
            if (v < min_tps) min_tps = v
            if (v > max_tps) max_tps = v
          }
          printf "%s\t%s\t%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%d\t%d\n", \
            target[key], workload[key], n, \
            median("tps", key, n), min_tps, max_tps, \
            median("p50", key, n), median("p95", key, n), median("p99", key, n), \
            maxb[key], failed[key]
        }
      }
    ' "$input"
  } >"$output"
}

emit_report() {
  local summary="$1" baseline_summary="$2" report_file="$3"
  local workload workflow_text
  {
    printf '# PostgreSQL session-pooler benchmark\n\n'
    printf 'Generated: %s UTC\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'Host: %s; kernel: %s; CPUs: %s; Docker: %s\n\n' \
      "$(uname -n)" "$(uname -sr)" "$(nproc)" "$DOCKER_VERSION"
    printf '## Setup\n\n'
    printf -- "- PostgreSQL: \`%s\`\n" "$POSTGRES_IMAGE"
    printf -- "- PgBouncer: \`%s\`\n" "$PGBOUNCER_IMAGE"
    printf -- "- PgCat: \`%s\`\n" "$PGCAT_IMAGE"
    printf -- "- Bloodpool: host binary \`%s\`\n" "$POOLER_BIN"
    printf -- '- Scale: %s; pool_size: %s; max_client_conn: %s; max_server_conns: %s\n' \
      "$SCALE" "$POOL_SIZE" "$MAX_CLIENT_CONN" "$MAX_SERVER_CONNS"
    printf -- '- Runs: %s measured runs per target/workload; warmup: %ss; duration: %ss\n' \
      "$RUNS" "$WARMUP" "$DURATION"
    printf -- '- Target order rotates each round to reduce ordering bias.\n'
    printf -- '- Upstream PostgreSQL auth: SCRAM-SHA-256 for every target.\n'
    printf -- "- Client auth: Bloodpool cleartext password, PgBouncer \`auth_type=plain\`, PgCat MD5 (its only password auth).\n"
    printf -- "- PgBouncer runs with \`max_prepared_statements=100\`; PgCat uses its \`pgcat 1.2.0\` image and default cleanup behavior.\n"
    printf -- '- PgBouncer and PgCat run in Docker containers with the same host network and UID as Bloodpool; measurement is single-host loopback only.\n\n'

    for workload in churn steady; do
      if [[ "$workload" == "churn" ]]; then
        workflow_text="-c ${CLIENTS} -j ${JOBS} -T ${DURATION} -S -n -M prepared --connect"
        printf '## Workload: churn (connection per transaction)\n\n'
        printf "\`pgbench %s\`\n\n" "$workflow_text"
        printf "Each client transaction opens a new client connection; \`pool_size=%s\` limits concurrent upstream sessions.\n\n" "$POOL_SIZE"
      else
        workflow_text="-c ${STEADY_CLIENTS} -j ${STEADY_JOBS} -T ${DURATION} -S -n -M prepared"
        printf '## Workload: steady (persistent client connections)\n\n'
        printf "\`pgbench %s\`\n\n" "$workflow_text"
        printf "Persistent clients fit within \`pool_size=%s\` so every client holds one upstream session.\n\n" "$POOL_SIZE"
      fi
      printf '| Pooler | Runs | TPS median | TPS range | vs direct | p50 ms | p95 ms | p99 ms | Max upstream conns | Failed |\n'
      printf '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n'
      awk -F '\t' -v wl="$workload" '
        $1 == "target" || /^#/ || NF == 0 { next }
        {
          row[++rows] = $0
          if ($2 == wl && $1 == "direct") {
            direct = $4 + 0
          }
        }
        END {
          for (i = 1; i <= rows; i++) {
            split(row[i], f, "\t")
            if (f[2] != wl) continue
            ratio = "n/a"
            if (direct > 0) {
              ratio = sprintf("%.2fx", (f[4] + 0) / direct)
            }
            printf "| %s | %s | %.2f | %.2f-%.2f | %s | %.3f | %.3f | %.3f | %s | %s |\n", \
              f[1], f[3], f[4] + 0, f[5] + 0, f[6] + 0, ratio, f[7] + 0, f[8] + 0, f[9] + 0, f[10], f[11]
          }
        }
      ' "$summary"
      printf '\n'
    done

    if [[ -n "$BASELINE_PATH" ]]; then
      printf '## Baseline comparison\n\n'
      printf "Baseline: \`%s\`\n\n" "$BASELINE_PATH"
      printf 'Positive TPS delta is better; positive p95 delta is worse.\n\n'
      printf '| Pooler | Workload | Baseline TPS | Current TPS | TPS delta | Baseline p95 ms | Current p95 ms | p95 delta |\n'
      printf '|---|---|---:|---:|---:|---:|---:|---:|\n'
      awk -F '\t' '
        function pct(cur, prev) {
          if (prev == 0) return "n/a"
          return sprintf("%+.1f%%", (cur - prev) / prev * 100)
        }
        function p95pct(cur, prev) {
          if (prev == 0) return "n/a"
          return sprintf("%+.1f%%", (cur - prev) / prev * 100)
        }
        FNR == NR {
          if ($1 == "target" || /^#/ || NF == 0) next
          key = $1 SUBSEP $2
          b_tps[key] = $4 + 0
          b_p95[key] = $8 + 0
          b_seen[key] = 1
          next
        }
        $1 == "target" || /^#/ || NF == 0 { next }
        {
          key = $1 SUBSEP $2
          if (!(key in b_seen)) {
            printf "| %s | %s | n/a | %.2f | n/a | n/a | %.3f | n/a |\n", $1, $2, $4 + 0, $8 + 0
            next
          }
          printf "| %s | %s | %.2f | %.2f | %s | %.3f | %.3f | %s |\n", \
            $1, $2, b_tps[key], $4 + 0, pct($4 + 0, b_tps[key]), \
            b_p95[key], $8 + 0, p95pct($8 + 0, b_p95[key])
        }
      ' "$baseline_summary" "$summary"
      printf '\n'
    fi

    printf '## Interpretation limits\n\n'
    printf -- "- Absolute results are host-specific; compare runs on the same host with \`--baseline\`.\n"
    printf -- '- Session mode only. Transaction pooling, TLS, admin consoles, and other features are documented separately.\n'
    printf -- '- Latency percentiles are computed from pgbench client transaction logs for each run, then median across runs.\n'
    printf -- "- \`Max upstream conns\` is sampled every %ss from \`pg_stat_activity\`.\n" "$SAMPLE_INTERVAL"
  } >"$report_file"
}

main() {
  local round workload target offset pos
  local baseline_summary report_file

  parse_args "$@"
  validate_options
  parse_targets "$POOLERS_RAW"

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  require_docker
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bloodpool-compare.XXXXXX")"
  info "Work directory: ${WORK_DIR}"
  if has_target bloodpool; then
    build_bloodpool
  fi

  RESULTS_FILE="${WORK_DIR}/results.tsv"
  write_results_header "$RESULTS_FILE"
  start_postgres
  init_pgbench

  for ((round = 1; round <= RUNS; round++)); do
    for workload in churn steady; do
      for ((offset = 0; offset < ${#TARGETS[@]}; offset++)); do
        pos=$(( (offset + round - 1) % ${#TARGETS[@]} ))
        target="${TARGETS[$pos]}"
        run_one_target "$target" "$workload" "$round"
      done
    done
  done

  info "Summarizing results"
  summarize_results "$RESULTS_FILE" "$WORK_DIR/summary.tsv"
  baseline_summary="$WORK_DIR/baseline-summary.tsv"
  if [[ -n "$BASELINE_PATH" ]]; then
    summarize_results "$BASELINE_PATH" "$baseline_summary"
  else
    printf 'target\tworkload\truns\tmedian_tps\tmin_tps\tmax_tps\tmedian_p50\tmedian_p95\tmedian_p99\tmax_backends\tfailed\n' >"$baseline_summary"
  fi

  report_file="$WORK_DIR/report.md"
  emit_report "$WORK_DIR/summary.tsv" "$baseline_summary" "$report_file"

  if [[ -n "$RESULTS_OUT" ]]; then
    mkdir -p -- "$(dirname -- "$RESULTS_OUT")"
    cp -- "$RESULTS_FILE" "$RESULTS_OUT"
    info "Wrote raw results to ${RESULTS_OUT}"
  fi
  if [[ -n "$MARKDOWN_OUT" ]]; then
    mkdir -p -- "$(dirname -- "$MARKDOWN_OUT")"
    cp -- "$report_file" "$MARKDOWN_OUT"
    info "Wrote Markdown report to ${MARKDOWN_OUT}"
  fi
  cat "$report_file"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
