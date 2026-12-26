#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

#/ Usage: scripts/compare-poolers.sh [OPTIONS]
#/
#/ Benchmark Bloodpool against direct PostgreSQL and external PostgreSQL poolers
#/ on one host, one PostgreSQL image, one dataset, and one pooling mode.
#/ Supports session, transaction, and statement pooling modes with the same
#/ pgbench workload. Unsupported pooler/mode combinations are reported, not run.
#/
#/ Options:
#/   --poolers LIST      Comma-separated targets:
#/                       direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal
#/                       (default: direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal)
#/   --mode MODE         Pooling mode: session, transaction, statement (default: session)
#/                       Query protocol: prepared for session steady, extended otherwise
#/   --runs N            Measured runs per target/workload (default: 3)
#/   --duration SEC      Measured pgbench duration in seconds (default: 10)
#/   --warmup SEC        Warmup duration before each measured run (default: 2)
#/   --scale N           pgbench scale factor (default: 5)
#/   --clients N         pgbench clients for --connect churn workload (default: 20)
#/   --jobs N            pgbench threads (default: clients)
#/   --cpu-limit CORES   CPU quota per pooler target (default: 1)
#/                       Docker targets use --cpus; host bloodpool uses a
#/                       systemd user scope CPUQuota.
#/   --memory-limit MIB  Memory limit per pooler target in MiB (default: 512)
#/                       Docker targets use --memory/--memory-swap; host
#/                       bloodpool uses a systemd user scope MemoryMax.
#/   --baseline FILE     Compare this TSV results file with the new results
#/   --results-out FILE  Write raw TSV rows to FILE
#/   --markdown-out FILE Write the Markdown report to FILE (also printed)
#/   -h, --help          Show this help
#/
#/ Environment overrides:
#/   POSTGRES_IMAGE, PGBOUNCER_IMAGE, PGDOG_IMAGE, PGPOOL_IMAGE, ODYSSEY_IMAGE,
#/   PGCAT_IMAGE, PGAGROAL_IMAGE, POOLER_BIN, POOL_SIZE, MAX_CLIENT_CONN,
#/   MAX_SERVER_CONNS, POOLER_CPU_LOG (optional TSV path for per-run pooler CPU accounting),
#/   POOLER_CPU_LIMIT (cores), POOLER_MEMORY_LIMIT_MIB
#/
#/ Results are machine-specific. Use --baseline on the same host to detect
#/ regressions; do not compare absolute TPS across different hosts.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
PGBOUNCER_IMAGE="${PGBOUNCER_IMAGE:-pgbouncer/pgbouncer@sha256:89f145c1f003340e9b38a37a8734013ec43d931abb9bd7ea739640f2348d4a67}"
PGDOG_IMAGE="${PGDOG_IMAGE:-ghcr.io/pgdogdev/pgdog@sha256:09ca303e578b8cf281f6d45fc3acadd37f501ea6bd7112d7a292fa6b6d64a995}"
PGPOOL_IMAGE="${PGPOOL_IMAGE:-pgpool/pgpool@sha256:d39fab4f35051a0ecac8f892bff67719e22555cf66151359d21778aafba09f86}"
ODYSSEY_IMAGE="${ODYSSEY_IMAGE:-ghcr.io/yandex/odyssey@sha256:ca2fef5c81a806b14bf05a096fb6a3da0284ca4223987476b0b6768f49ea5644}"
PGCAT_IMAGE="${PGCAT_IMAGE:-ghcr.io/postgresml/pgcat@sha256:627761f6dcbc8c0d17809445d7441518e2452c6d4fbdcc2a9986871d9e3e1176}"
PGAGROAL_IMAGE="${PGAGROAL_IMAGE:-elevarq/pgagroal@sha256:36017745ebd98816c9adac5868965f32b06f72a4049b5fb107cd5bef629fbfcb}"
POOLER_BIN="${POOLER_BIN:-${REPO_ROOT}/bloodpool}"
POOLER_CPU_LOG="${POOLER_CPU_LOG:-}"
CPU_LIMIT="${POOLER_CPU_LIMIT:-1}"
MEMORY_LIMIT_MIB="${POOLER_MEMORY_LIMIT_MIB:-512}"
CPU_QUOTA_PERCENT=""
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
POOLERS_RAW="${POOLERS:-direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal}"
MODE="${MODE:-session}"
QUERY_MODE=""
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
MACHINE_HOST=""
MACHINE_OS=""
MACHINE_KERNEL=""
MACHINE_ARCH=""
MACHINE_CPUS=""
MACHINE_CPU_MODEL=""
MACHINE_SOCKETS=""
MACHINE_CORES=""
MACHINE_THREADS=""
MACHINE_MEM_TOTAL_MIB=""
MACHINE_MEM_AVAILABLE_MIB=""
MACHINE_SWAP_TOTAL_MIB=""
MACHINE_CGROUP_CPU_MAX=""
MACHINE_CGROUP_MEM_MAX=""
MACHINE_LOADAVG=""
SKIPPED_NOTES=()
CURRENT_POOLER_PID=""
CURRENT_POOLER_CONTAINER=""
CURRENT_POOLER_LOG=""
SAMPLER_PID=""
SAMPLE_STOP_FILE=""
CONTAINERS=()
TARGETS=()
PGBENCH_ARGS=()
POOLER_SCOPE_CMD=()
DOCKER_CONSTRAINT_ARGS=()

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
      --poolers|--mode|--baseline|--results-out|--markdown-out)
        if (( $# < 2 )); then
          fatal "missing value for $1"
        fi
        case "$1" in
          --poolers) POOLERS_RAW="$2" ;;
          --mode) MODE="$2" ;;
          --baseline) BASELINE_PATH="$2" ;;
          --results-out) RESULTS_OUT="$2" ;;
          --markdown-out) MARKDOWN_OUT="$2" ;;
        esac
        shift 2
        ;;
      --runs|--duration|--warmup|--scale|--clients|--jobs|--cpu-limit|--memory-limit)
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
          --cpu-limit) CPU_LIMIT="$2" ;;
          --memory-limit) MEMORY_LIMIT_MIB="$2" ;;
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
  local root="$1"
  local d stat_file line rest pid ppid cur depth
  local total=0
  local -a fields
  local -A parent=() own_ticks=()
  if [[ ! "$root" =~ ^[1-9][0-9]*$ ]]; then
    printf '0\n'
    return 0
  fi
  for d in /proc/[0-9]*; do
    [[ -d "$d" && -r "${d}/stat" ]] || continue
    pid="${d##*/}"
    stat_file="${d}/stat"
    line="$(<"$stat_file")" || continue
    rest="${line##*) }"
    IFS=' ' read -r -a fields <<<"$rest" || true
    if (( ${#fields[@]} < 15 )); then
      continue
    fi
    parent["$pid"]="${fields[1]}"
    # Process-level utime/stime (fields 14-15) aggregate all threads.
    # cutime/cstime (fields 16-17) account reaped children, capturing short-lived
    # forked workers that are already gone by the end sample.
    own_ticks["$pid"]=$(( fields[11] + fields[12] + fields[13] + fields[14] ))
  done
  for pid in "${!own_ticks[@]}"; do
    cur="$pid"
    depth=0
    while [[ -n "$cur" && "$cur" != "0" && "$depth" -lt 64 ]]; do
      if [[ "$cur" == "$root" ]]; then
        total=$(( total + own_ticks["$pid"] ))
        break
      fi
      ppid="${parent[$cur]:-}"
      if [[ -z "$ppid" ]]; then
        break
      fi
      cur="$ppid"
      depth=$(( depth + 1 ))
    done
  done
  printf '%s\n' "$total"
}

container_cgroup_cpu_usec() {
  local container="$1" cid pid rel cg value
  local cgroup_root="${CGROUP_ROOT:-/sys/fs/cgroup}"
  cid="$(docker inspect --format '{{.Id}}' "$container" 2>/dev/null || true)"
  [[ -n "$cid" ]] || return 1
  pid="$(docker inspect --format '{{.State.Pid}}' "$container" 2>/dev/null || true)"
  rel=""
  if [[ "$pid" =~ ^[1-9][0-9]*$ && -r "/proc/${pid}/cgroup" ]]; then
    rel="$(awk -F: '$1 == "0" { print $3; exit }' "/proc/${pid}/cgroup" 2>/dev/null || true)"
  fi
  if [[ -n "$rel" && -r "${cgroup_root}${rel}/cpu.stat" ]]; then
    cg="${cgroup_root}${rel}"
  else
    cg="${cgroup_root}/system.slice/docker-${cid}.scope"
  fi
  [[ -r "${cg}/cpu.stat" ]] || return 1
  value="$(awk '$1 == "usage_usec" { print $2; found = 1; exit } END { exit found ? 0 : 1 }' "${cg}/cpu.stat" 2>/dev/null || true)"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$value"
}

current_pooler_cpu_usec() {
  local container="${CURRENT_POOLER_CONTAINER:-}"
  local root ticks
  if [[ -n "$container" ]] && container_cgroup_cpu_usec "$container"; then
    return 0
  fi
  root="$(current_pooler_pid)"
  [[ "$root" =~ ^[1-9][0-9]*$ ]] || return 1
  ticks="$(process_cpu_ticks "$root")" || return 1
  awk -v ticks="$ticks" -v hz="$CLK_TCK" 'BEGIN { printf "%.0f\n", ticks * 1000000 / hz }'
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
  if [[ ! "$CPU_LIMIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || [[ ! "$CPU_LIMIT" =~ [1-9] ]]; then
    fatal "--cpu-limit must be a positive decimal, got '${CPU_LIMIT}'"
  fi
  require_positive_int "--memory-limit" "$MEMORY_LIMIT_MIB"
  CPU_QUOTA_PERCENT="$(awk -v cores="$CPU_LIMIT" 'BEGIN { printf "%.0f", cores * 100 }')"
  if [[ ! "$CPU_QUOTA_PERCENT" =~ ^[1-9][0-9]*$ ]]; then
    fatal "--cpu-limit '${CPU_LIMIT}' produced invalid CPUQuota percent '${CPU_QUOTA_PERCENT}'"
  fi
  DOCKER_CONSTRAINT_ARGS=(--cpus "$CPU_LIMIT" --memory "${MEMORY_LIMIT_MIB}m" --memory-swap "${MEMORY_LIMIT_MIB}m")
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
  case "$MODE" in
    session)
      QUERY_MODE="prepared"
      STEADY_CLIENTS=$(( CLIENTS < POOL_SIZE ? CLIENTS : POOL_SIZE ))
      ;;
    transaction|statement)
      QUERY_MODE="extended"
      # Deliberately keep all clients connected so steady-state workload
      # multiplexes more clients than pool_size, exercising the pool mode.
      STEADY_CLIENTS="$CLIENTS"
      if (( CLIENTS <= POOL_SIZE )); then
        info "NOTE: ${MODE} mode with --clients ${CLIENTS} <= POOL_SIZE ${POOL_SIZE} does not force multiplexing"
      fi
      ;;
    *)
      fatal "--mode must be session, transaction, or statement, got '${MODE}'"
      ;;
  esac
  STEADY_JOBS=$(( JOBS < STEADY_CLIENTS ? JOBS : STEADY_CLIENTS ))
  if [[ "$QUERY_MODE" == "prepared" ]] && (( JOBS != CLIENTS )); then
    fatal "prepared query mode requires --jobs equal to --clients (got jobs=${JOBS}, clients=${CLIENTS}); pgbench -M prepared can hang when a thread blocks on a queued client"
  fi
}

configure_pooler_limits() {
  if ! has_target bloodpool; then
    return 0
  fi
  if ! command -v systemd-run >/dev/null 2>&1; then
    fatal "systemd-run is required to enforce CPU/memory limits on host bloodpool"
  fi
  if systemd-run --user --scope --quiet \
    -p "CPUQuota=${CPU_QUOTA_PERCENT}%" \
    -p "MemoryMax=${MEMORY_LIMIT_MIB}M" \
    -- true >/dev/null 2>&1; then
    POOLER_SCOPE_CMD=(systemd-run --user --scope --quiet)
    return 0
  fi
  if command -v sudo >/dev/null 2>&1 && sudo -n systemd-run --scope --quiet \
    --uid "$(id -u)" --gid "$(id -g)" \
    -p "CPUQuota=${CPU_QUOTA_PERCENT}%" \
    -p "MemoryMax=${MEMORY_LIMIT_MIB}M" \
    -- true >/dev/null 2>&1; then
    POOLER_SCOPE_CMD=(sudo -n systemd-run --scope --quiet --uid "$(id -u)" --gid "$(id -g)")
    return 0
  fi
  fatal "could not create a constrained systemd scope for pooler CPU/memory limits"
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
      direct|bloodpool|pgbouncer|pgdog|pgpool|odyssey|pgcat|pgagroal) ;;
      *) fatal "unsupported pooler target: '${entry}' (allowed: direct,bloodpool,pgbouncer,pgdog,pgpool,odyssey,pgcat,pgagroal)" ;;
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

# Explicit, documented support matrix. Every skipped combination is logged and
# included in the report so the comparison cannot silently drop a hard target.
target_supports_mode() {
  local target="$1" mode="$2"
  case "${target}:${mode}" in
    pgpool:transaction|pgpool:statement) return 1 ;;
    pgcat:statement) return 1 ;;
    # pgagroal 2.1.0 transaction workers all bind the shared MAIN_UDS path
    # (/tmp/.s.pgagroal.<port>); concurrent clients hit EADDRINUSE/FATAL.
    # Upstream fixed this after 2.1.0 in issue #946; the pinned release cannot
    # run concurrent transaction-pipeline clients reliably.
    pgagroal:transaction|pgagroal:statement) return 1 ;;
    *) return 0 ;;
  esac
}

target_supports_workload() {
  local target="$1" mode="$2" workload="$3"
  case "${target}:${mode}:${workload}" in
    # pgagroal 2.1.0 terminates with Bad file descriptor under pgbench --connect
    # connection churn (session and transaction pipelines); steady state works.
    pgagroal:*:churn) return 1 ;;
    *) return 0 ;;
  esac
}

collect_active_targets() {
  local workload="$1" target
  ACTIVE_TARGETS=()
  for target in "${TARGETS[@]}"; do
    if target_supports_mode "$target" "$MODE" \
      && target_supports_workload "$target" "$MODE" "$workload"; then
      ACTIVE_TARGETS+=("$target")
    fi
  done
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

  if [[ -n "${SAMPLE_STOP_FILE:-}" && -n "${PG_CONTAINER:-}" ]]; then
    docker exec "$PG_CONTAINER" touch -- "$SAMPLE_STOP_FILE" >/dev/null 2>&1 || true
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
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$port" <<'PY' || rc=$?
import socket
import sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(0.2)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
    return "$rc"
  fi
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

collect_machine_info() {
  local lscpu_out="" quota period mem_limit
  MACHINE_HOST="$(uname -n)"
  MACHINE_KERNEL="$(uname -sr)"
  MACHINE_ARCH="$(uname -m)"
  MACHINE_CPUS="$(nproc 2>/dev/null || printf '?')"
  # shellcheck disable=SC1091
  MACHINE_OS="$( (. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}") || printf 'unknown' )"
  MACHINE_CPU_MODEL="$(awk -F: '/^Model name:|^Hardware:|^Processor:/ {gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
  lscpu_out="$(lscpu 2>/dev/null || true)"
  if [[ -n "$lscpu_out" ]]; then
    MACHINE_CPU_MODEL="${MACHINE_CPU_MODEL:-$(awk -F: '/^Model name:/ {gsub(/^[ \t]+/,"",$2); print $2; exit}' <<<"$lscpu_out")}"
    MACHINE_SOCKETS="$(awk -F: '/^Socket\(s\):/ {gsub(/^[ \t]+/,"",$2); print $2; exit}' <<<"$lscpu_out")"
    MACHINE_CORES="$(awk -F: '/^Core\(s\) per socket:/ {gsub(/^[ \t]+/,"",$2); print $2; exit}' <<<"$lscpu_out")"
    MACHINE_THREADS="$(awk -F: '/^Thread\(s\) per core:/ {gsub(/^[ \t]+/,"",$2); print $2; exit}' <<<"$lscpu_out")"
  fi
  MACHINE_MEM_TOTAL_MIB="$(awk '/^MemTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || printf '?')"
  MACHINE_MEM_AVAILABLE_MIB="$(awk '/^MemAvailable:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || printf '?')"
  MACHINE_SWAP_TOTAL_MIB="$(awk '/^SwapTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || printf '?')"
  MACHINE_CGROUP_CPU_MAX="unknown"
  if [[ -r /sys/fs/cgroup/cpu.max ]]; then
    read -r quota period < /sys/fs/cgroup/cpu.max || true
    if [[ "$quota" == "max" ]]; then
      MACHINE_CGROUP_CPU_MAX="unlimited"
    elif [[ -n "$quota" && -n "$period" ]]; then
      MACHINE_CGROUP_CPU_MAX="${quota}/${period}"
    fi
  fi
  MACHINE_CGROUP_MEM_MAX="unknown"
  if [[ -r /sys/fs/cgroup/memory.max ]]; then
    read -r mem_limit < /sys/fs/cgroup/memory.max || true
    if [[ "$mem_limit" == "max" ]]; then
      MACHINE_CGROUP_MEM_MAX="unlimited"
    elif [[ "$mem_limit" =~ ^[0-9]+$ ]]; then
      MACHINE_CGROUP_MEM_MAX="$(( mem_limit / 1024 / 1024 ))MiB"
    fi
  fi
  MACHINE_LOADAVG="$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || printf '?')"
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
  local file="$1" note
  {
    printf '# compare-poolers.sh results v2\n'
    printf '# date_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# mode=%s\n' "$MODE"
    printf '# query_mode=session-steady:prepared;other:extended\n'
    printf '# host=%s\n' "$MACHINE_HOST"
    printf '# os=%s\n' "$MACHINE_OS"
    printf '# kernel=%s\n' "$MACHINE_KERNEL"
    printf '# arch=%s\n' "$MACHINE_ARCH"
    printf '# cpus=%s\n' "$MACHINE_CPUS"
    printf '# cpu_model=%s\n' "$MACHINE_CPU_MODEL"
    printf '# cpu_sockets=%s\n' "$MACHINE_SOCKETS"
    printf '# cpu_cores_per_socket=%s\n' "$MACHINE_CORES"
    printf '# cpu_threads_per_core=%s\n' "$MACHINE_THREADS"
    printf '# mem_total_mib=%s\n' "$MACHINE_MEM_TOTAL_MIB"
    printf '# mem_available_mib_at_start=%s\n' "$MACHINE_MEM_AVAILABLE_MIB"
    printf '# swap_total_mib=%s\n' "$MACHINE_SWAP_TOTAL_MIB"
    printf '# cgroup_cpu_max=%s\n' "$MACHINE_CGROUP_CPU_MAX"
    printf '# cgroup_mem_max=%s\n' "$MACHINE_CGROUP_MEM_MAX"
    printf '# loadavg_1_5_15_at_start=%s\n' "$MACHINE_LOADAVG"
    printf '# docker_server=%s\n' "$DOCKER_VERSION"
    printf '# pooler_cpu_limit_cores=%s\n' "$CPU_LIMIT"
    printf '# pooler_cpu_quota_percent=%s\n' "$CPU_QUOTA_PERCENT"
    printf '# pooler_memory_limit_mib=%s\n' "$MEMORY_LIMIT_MIB"
    printf '# postgres_image=%s\n' "$POSTGRES_IMAGE"
    printf '# pgbouncer_image=%s\n' "$PGBOUNCER_IMAGE"
    printf '# pgdog_image=%s\n' "$PGDOG_IMAGE"
    printf '# pgpool_image=%s\n' "$PGPOOL_IMAGE"
    printf '# odyssey_image=%s\n' "$ODYSSEY_IMAGE"
    printf '# pgcat_image=%s\n' "$PGCAT_IMAGE"
    printf '# pgagroal_image=%s\n' "$PGAGROAL_IMAGE"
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
    for note in "${SKIPPED_NOTES[@]}"; do
      printf '# skipped=%s\n' "$note"
    done
    printf 'target\tworkload\trun\ttps\tp50_ms\tp95_ms\tp99_ms\tmax_backends\tfailed\n'
  } >"$file"
}

write_bloodpool_config() {
  local file="$1" port="$2" max_prepared=0
  if [[ "$MODE" == "transaction" ]]; then
    max_prepared=100
  fi
  cat >"$file" <<EOF
listen_host = "127.0.0.1"
listen_port = ${port}
upstream_host = "127.0.0.1"
upstream_port = ${PG_PORT}
pool_mode = "${MODE}"
pool_size = ${POOL_SIZE}
max_client_conn = ${MAX_CLIENT_CONN}
max_server_conns = ${MAX_SERVER_CONNS}
max_prepared_statements = ${max_prepared}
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
  local dir="$1" port="$2" max_prepared=0
  if [[ "$MODE" == "transaction" ]]; then
    max_prepared=100
  fi
  cat >"${dir}/pgbouncer.ini" <<EOF
[databases]
postgres = host=127.0.0.1 port=${PG_PORT} dbname=postgres pool_size=${POOL_SIZE} pool_mode=${MODE}

[pgbouncer]
listen_addr = 127.0.0.1
listen_port = ${port}
unix_socket_dir = /tmp
auth_type = plain
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = ${MODE}
max_client_conn = ${MAX_CLIENT_CONN}
default_pool_size = ${POOL_SIZE}
min_pool_size = 0
reserve_pool_size = 0
max_db_connections = ${MAX_SERVER_CONNS}
max_prepared_statements = ${max_prepared}
server_reset_query = DISCARD ALL
ignore_startup_parameters = extra_float_digits
log_connections = 0
log_disconnections = 0
verbose = 0
EOF
  printf '"%s" "%s"\n' "$PG_USER" "$PG_PASSWORD" >"${dir}/userlist.txt"
}

write_pgdog_config() {
  local dir="$1" port="$2"
  mkdir -p "$dir"
  cat >"${dir}/pgdog.toml" <<EOF
[general]
host = "127.0.0.1"
port = ${port}
workers = 5
default_pool_size = ${POOL_SIZE}
min_pool_size = 0
pooler_mode = "${MODE}"
prepared_statements = "extended"
auth_type = "md5"
tls_verify = "disabled"
query_parser = "off"
idle_healthcheck_interval = 0
log_level = "warn"
log_connections = false
log_disconnections = false

[[databases]]
name = "postgres"
host = "127.0.0.1"
port = ${PG_PORT}
EOF
  cat >"${dir}/users.toml" <<EOF
[[users]]
name = "${PG_USER}"
database = "postgres"
password = "${PG_PASSWORD}"
pool_size = ${POOL_SIZE}
pooler_mode = "${MODE}"
EOF
  chmod 0600 "${dir}/pgdog.toml" "${dir}/users.toml"
}

write_pgpool_config() {
  local dir="$1" port="$2" pcp_port="$3"
  # Pgpool-II is process-per-client: num_init_children caps concurrent client
  # sessions, so set it to pool_size to keep upstream connections <= pool_size.
  # max_pool=1 avoids extra cached backend connections per child and
  # pool_passwd stores the throwaway benchmark login for SCRAM upstream auth.
  cat >"${dir}/pgpool.conf" <<EOF
backend_clustering_mode = 'raw'
listen_addresses = '127.0.0.1'
port = ${port}
unix_socket_directories = '/tmp'
pcp_listen_addresses = '127.0.0.1'
pcp_port = ${pcp_port}
pcp_socket_dir = '/tmp'
enable_pool_hba = on
pool_passwd = '/opt/pgpool-II/etc/pool_passwd'
backend_hostname0 = '127.0.0.1'
backend_port0 = ${PG_PORT}
backend_weight0 = 1
backend_data_directory0 = '/tmp'
backend_flag0 = 'ALLOW_TO_FAILOVER'
num_init_children = ${POOL_SIZE}
max_pool = 1
child_life_time = 0
connection_life_time = 0
connection_cache = on
client_idle_limit = 0
reset_query_list = 'ABORT; DISCARD ALL'
failover_on_backend_error = off
load_balance_mode = off
sr_check_period = 0
health_check_period = 0
log_destination = 'stderr'
logging_collector = off
log_connections = off
log_disconnections = off
log_statement = 'none'
pid_file_name = '/tmp/pgpool-${port}.pid'
logdir = '/tmp'
EOF
  chmod 0644 "${dir}/pgpool.conf"
}

write_pgcat_config() {
  local dir="$1" port="$2"
  cat >"${dir}/pgcat.toml" <<EOF
[general]
host = "127.0.0.1"
port = ${port}
enable_prometheus_exporter = false
worker_threads = 5
connect_timeout = 5000
idle_timeout = 30000
healthcheck_delay = 30000
shutdown_timeout = 1000
log_client_connections = false
log_client_disconnections = false
autoreload = 15000
server_tls = false
verify_server_certificate = false
admin_username = "admin"
admin_password = "admin"

[plugins]

[pools.postgres]
pool_mode = "${MODE}"
default_role = "primary"
query_parser_enabled = false
primary_reads_enabled = true
sharding_function = "pg_bigint_hash"
prepared_statements_cache_size = 100

[pools.postgres.users.0]
username = "${PG_USER}"
password = "${PG_PASSWORD}"
pool_size = ${POOL_SIZE}
statement_timeout = 0

[pools.postgres.shards.0]
servers = [["127.0.0.1", ${PG_PORT}, "primary"]]
database = "${PG_DB}"
EOF
  chmod 0644 "${dir}/pgcat.toml"
}

write_pgagroal_config() {
  local dir="$1" port="$2" pipeline="$3" blocking="$4" initial="$5"
  cat >"${dir}/pgagroal.conf" <<EOF
[pgagroal]
host = 127.0.0.1
port = ${port}
metrics = 0
log_type = console
log_level = warn
max_connections = ${MAX_CLIENT_CONN}
allow_unknown_users = false
pipeline = ${pipeline}
blocking_timeout = ${blocking}
idle_timeout = 30000
validation = off
unix_socket_dir = /config

[primary]
host = 127.0.0.1
port = ${PG_PORT}
EOF
  printf 'host all all 127.0.0.1/32 scram-sha-256\n' >"${dir}/pgagroal_hba.conf"
  printf '%s %s %s %s 1\n' "$PG_USER" "$PG_DB" "$POOL_SIZE" "$initial" >"${dir}/pgagroal_databases.conf"
  chmod 0644 "${dir}/pgagroal.conf" "${dir}/pgagroal_hba.conf" "${dir}/pgagroal_databases.conf"
}

prepare_pgagroal_auth() {
  local dir="$1"
  if ! docker run --rm --user "$(id -u):$(id -g)" \
    --env HOME=/config \
    --volume "${dir}:/config" \
    --entrypoint sh "$PGAGROAL_IMAGE" -c '
      printf "masterpass\nmasterpass\n" | pgagroal-admin master-key >/dev/null 2>&1
      pgagroal-admin -f /config/pgagroal_users.conf -U postgres -P "$1" user add >/dev/null 2>&1
    ' sh "$PG_PASSWORD"; then
    fatal "failed to prepare pgagroal authentication files"
  fi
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
  local cfg log name pid_cfg pipeline blocking initial

  mkdir -p "$target_dir"
  CURRENT_POOLER_PID=""
  CURRENT_POOLER_CONTAINER=""
  CURRENT_POOLER_LOG=""

  case "$target" in
    bloodpool)
      cfg="${target_dir}/bloodpool-${port}.toml"
      log="${target_dir}/bloodpool-${port}.log"
      write_bloodpool_config "$cfg" "$port"
      "${POOLER_SCOPE_CMD[@]}" \
        -p "CPUQuota=${CPU_QUOTA_PERCENT}%" \
        -p "MemoryMax=${MEMORY_LIMIT_MIB}M" \
        -- "$POOLER_BIN" --config "$cfg" >"$log" 2>&1 &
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
        "${DOCKER_CONSTRAINT_ARGS[@]}" \
        --network host \
        --user "$(id -u):$(id -g)" \
        --volume "${cfg}:/etc/pgbouncer:ro" \
        --entrypoint /opt/pgbouncer/pgbouncer \
        "$PGBOUNCER_IMAGE" /etc/pgbouncer/pgbouncer.ini >/dev/null; then
        fatal "failed to start pgbouncer container"
      fi
      CONTAINERS+=("$name")
      ;;
    pgdog)
      cfg="${target_dir}/pgdog-${port}"
      write_pgdog_config "$cfg" "$port"
      name="compare-pgdog-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        "${DOCKER_CONSTRAINT_ARGS[@]}" \
        --network host \
        --volume "${cfg}:/pgdog:ro" \
        --env RUST_LOG=warn \
        "$PGDOG_IMAGE" >/dev/null; then
        fatal "failed to start pgdog container"
      fi
      CONTAINERS+=("$name")
      ;;
    pgpool)
      local pcp_port=""
      cfg="${target_dir}/pgpool-${port}"
      mkdir -p "$cfg"
      pcp_port="$(find_free_port)"
      while [[ "$pcp_port" == "$port" || "$pcp_port" == "$PG_PORT" ]]; do
        pcp_port="$(find_free_port)"
      done
      write_pgpool_config "$cfg" "$port" "$pcp_port"
      name="compare-pgpool-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        "${DOCKER_CONSTRAINT_ARGS[@]}" \
        --network host \
        --volume "${cfg}:/config:ro" \
        --env "POSTGRES_USERNAME=${PG_USER}" \
        --env "POSTGRES_PASSWORD=${PG_PASSWORD}" \
        --env PGPOOL_SKIP_PASSWORD_ENCRYPTION=true \
        "$PGPOOL_IMAGE" >/dev/null; then
        fatal "failed to start pgpool container"
      fi
      CONTAINERS+=("$name")
      ;;
    odyssey)
      name="compare-odyssey-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        "${DOCKER_CONSTRAINT_ARGS[@]}" \
        --network host \
        --env LISTEN_HOST=127.0.0.1 \
        --env "LISTEN_PORT=${port}" \
        --env PG_HOST=127.0.0.1 \
        --env "PG_PORT=${PG_PORT}" \
        --env "DB_NAME=${PG_DB}" \
        --env "USER_NAME=${PG_USER}" \
        --env "USER_PASSWORD=${PG_PASSWORD}" \
        --env USER_AUTH_TYPE=clear_text \
        --env "POOL_TYPE=${MODE}" \
        --env POOL_RESERVE_PREPARED_STATEMENT=yes \
        --env "POOL_SIZE=${POOL_SIZE}" \
        --env "CLIENT_MAX=${MAX_CLIENT_CONN}" \
        --env LOG_SESSION=no \
        --env LOG_QUERY=no \
        --env LOG_DEBUG=no \
        --env LOG_CONFIG=no \
        --env LOG_STATS=no \
        "$ODYSSEY_IMAGE" >/dev/null; then
        fatal "failed to start odyssey container"
      fi
      CONTAINERS+=("$name")
      ;;
    pgcat)
      cfg="${target_dir}/pgcat-${port}"
      mkdir -p "$cfg"
      write_pgcat_config "$cfg" "$port"
      name="compare-pgcat-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        "${DOCKER_CONSTRAINT_ARGS[@]}" \
        --network host \
        --volume "${cfg}:/etc/pgcat:ro" \
        "$PGCAT_IMAGE" pgcat /etc/pgcat/pgcat.toml -l WARN >/dev/null; then
        fatal "failed to start pgcat container"
      fi
      CONTAINERS+=("$name")
      ;;
    pgagroal)
      cfg="${target_dir}/pgagroal-${port}"
      mkdir -p "$cfg"
      chmod 755 "$cfg"
      if [[ "$MODE" == "transaction" ]]; then
        pipeline="transaction"
        initial="$POOL_SIZE"
      else
        pipeline="performance"
        initial=1
      fi
      blocking=30
      write_pgagroal_config "$cfg" "$port" "$pipeline" "$blocking" "$initial"
      prepare_pgagroal_auth "$cfg"
      name="compare-pgagroal-$$-${RANDOM}"
      CURRENT_POOLER_CONTAINER="$name"
      if ! docker run --detach --name "$name" \
        "${DOCKER_CONSTRAINT_ARGS[@]}" \
        --network host \
        --user "$(id -u):$(id -g)" \
        --env HOME=/config \
        --volume "${cfg}:/config" \
        --entrypoint pgagroal \
        "$PGAGROAL_IMAGE" \
        -c /config/pgagroal.conf \
        -a /config/pgagroal_hba.conf \
        -u /config/pgagroal_users.conf \
        -l /config/pgagroal_databases.conf >/dev/null; then
        fatal "failed to start pgagroal container"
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
  if [[ "$MODE" == "session" && "$workload" == "steady" ]]; then
    QUERY_MODE="prepared"
  else
    QUERY_MODE="extended"
  fi
  case "$workload" in
    churn)
      PGBENCH_ARGS=(-c "$CLIENTS" -j "$JOBS" -T "$duration" -S -n -M "$QUERY_MODE" --connect --random-seed=42)
      ;;
    steady)
      PGBENCH_ARGS=(-c "$STEADY_CLIENTS" -j "$STEADY_JOBS" -T "$duration" -S -n -M "$QUERY_MODE" --random-seed=42)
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
  local out_file="$1"
  local sample_sql container_stop attempt
  sample_sql="SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') <> 'psql'"
  container_stop="/tmp/bloodpool-sampler-$$-${RANDOM}.stop"
  SAMPLE_STOP_FILE="$container_stop"
  docker exec "$PG_CONTAINER" rm -f -- "$container_stop" >/dev/null 2>&1 || true
  # Run the sampling loop inside the PostgreSQL container. One docker exec for
  # the whole measured window avoids per-sample daemon latency and starvation
  # under pgbench load, which could otherwise miss every sample on short runs.
  docker exec --env "PGPASSWORD=${PG_PASSWORD}" "$PG_CONTAINER" \
    sh -c '
      sql="$1"
      stop="$2"
      user="$3"
      db="$4"
      interval="$5"
      while [ ! -e "$stop" ]; do
        psql --host 127.0.0.1 --port 5432 --username "$user" --dbname "$db" \
          --no-psqlrc --tuples-only --no-align --command "$sql" 2>/dev/null || true
        sleep "$interval"
      done
    ' sh "$sample_sql" "$container_stop" "$PG_USER" "$PG_DB" "$SAMPLE_INTERVAL" \
    >"$out_file" 2>/dev/null &
  SAMPLER_PID=$!
  for ((attempt = 0; attempt < 100; attempt++)); do
    if [[ -s "$out_file" ]] || ! kill -0 "$SAMPLER_PID" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done
}

stop_sampler() {
  local out_file="$1" max="0"
  if [[ -n "${SAMPLE_STOP_FILE:-}" ]]; then
    docker exec "$PG_CONTAINER" touch -- "$SAMPLE_STOP_FILE" >/dev/null 2>&1 || true
  fi
  if [[ -n "${SAMPLER_PID:-}" ]]; then
    wait "$SAMPLER_PID" || true
    SAMPLER_PID=""
  fi
  if [[ -n "${SAMPLE_STOP_FILE:-}" ]]; then
    docker exec "$PG_CONTAINER" rm -f -- "$SAMPLE_STOP_FILE" >/dev/null 2>&1 || true
    SAMPLE_STOP_FILE=""
  fi
  if [[ -s "$out_file" ]]; then
    max="$(awk '$1 ~ /^[0-9]+$/ { if ($1 + 0 > m) m = $1 + 0 } END { print m + 0 }' "$out_file")"
  fi
  printf '%s\n' "${max:-0}"
}

wait_for_idle_backends() {
  local attempt count
  local sample_sql="SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') <> 'psql'"
  for ((attempt = 0; attempt < 200; attempt++)); do
    count="$(docker exec --env "PGPASSWORD=${PG_PASSWORD}" "$PG_CONTAINER" \
      psql --host 127.0.0.1 --port 5432 --username "$PG_USER" --dbname "$PG_DB" \
        --no-psqlrc --tuples-only --no-align --command "$sample_sql" 2>/dev/null || true)"
    if [[ "$count" =~ ^[0-9]+$ ]] && (( count == 0 )); then
      return 0
    fi
    sleep 0.05
  done
  return 1
}

run_one_target() {
  local target="$1" workload="$2" round="$3"
  local port run_dir warm_out warm_err warm_timeout warm_attempt
  local warm_processed warm_failed warm_failed_rc
  local out_file err_file pg_name max_backends sampler_out
  local overage_count sample_count
  local rc tps pcts p50 p95 p99 label
  local cpu_usec_start="" cpu_usec_end="" cpu_seconds="" tx_count=""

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
    for ((warm_attempt = 1; warm_attempt <= 3; warm_attempt++)); do
      info "${label}: warmup ${WARMUP}s (attempt ${warm_attempt})"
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
      if ! grep -q "^query mode: ${QUERY_MODE}$" "$warm_out"; then
        fatal "${label}: warmup did not report ${QUERY_MODE} query mode"
      fi
      if ! warm_processed="$(parse_pgbench_processed "$warm_out")"; then
        cat "$warm_out" >&2 || true
        fatal "${label}: could not parse warmup transaction count"
      fi
      if (( warm_processed > 0 )); then
        assert_pgbench_clean "$warm_out" "${label} warmup"
        break
      fi
      warm_failed_rc=0
      warm_failed="$(parse_pgbench_failed "$warm_out")" || warm_failed_rc=$?
      if (( warm_failed_rc == 0 )) && (( warm_failed != 0 )); then
        cat "$warm_out" >&2 || true
        fatal "${label}: warmup reported ${warm_failed} failed transaction(s)"
      fi
      if (( warm_failed_rc != 0 && warm_failed_rc != 2 )); then
        cat "$warm_out" >&2 || true
        fatal "${label}: malformed warmup failure output"
      fi
      if (( warm_attempt < 3 )); then
        info "${label}: warmup attempt ${warm_attempt} processed 0 transactions; retrying"
      fi
    done
    if (( warm_processed == 0 )); then
      fatal "${label}: warmup processed 0 transactions after 3 attempts"
    fi
  fi

  build_workload_args "$workload" "$DURATION"
  sampler_out="${run_dir}/sampler.max"
  rm -f -- "$sampler_out"
  start_sampler "$sampler_out"

  if [[ -n "$POOLER_CPU_LOG" && "$target" != "direct" ]]; then
    cpu_usec_start="$(current_pooler_cpu_usec || true)"
    if [[ ! "$cpu_usec_start" =~ ^[0-9]+$ ]]; then
      fatal "${label}: could not measure ${target} CPU time before measured run"
    fi
  fi

  pg_name="compare-pgbench-$$-${RANDOM}"
  CONTAINERS+=("$pg_name")
  info "${label}: measuring ${DURATION}s with ${PGBENCH_ARGS[*]}"
  rc=0
  run_pgbench_measured "$pg_name" "$port" "$run_dir" "$((DURATION + 60))" \
    "${PGBENCH_ARGS[@]}" >"$out_file" 2>"$err_file" || rc=$?
  if [[ -n "$cpu_usec_start" ]]; then
    cpu_usec_end="$(current_pooler_cpu_usec || true)"
    if [[ ! "$cpu_usec_end" =~ ^[0-9]+$ ]]; then
      fatal "${label}: could not measure ${target} CPU time after measured run"
    fi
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
  if ! grep -q "^query mode: ${QUERY_MODE}$" "$out_file"; then
    fatal "${label}: measured run did not report ${QUERY_MODE} query mode"
  fi
  if [[ ! "$max_backends" =~ ^[1-9][0-9]*$ ]]; then
    fatal "${label}: sampler did not observe any upstream client backend (got '${max_backends}')"
  fi
  if [[ "$target" != "direct" ]] && (( max_backends > POOL_SIZE )); then
    overage_count=0
    sample_count=0
    IFS=' ' read -r overage_count sample_count <<<"$(awk -v limit="$POOL_SIZE" '
      $1 ~ /^[0-9]+$/ {
        total++
        if ($1 + 0 > limit) over++
      }
      END { printf "%d %d\n", over + 0, total + 0 }
    ' "$sampler_out")"
    if (( overage_count * 2 > sample_count )); then
      fatal "${label}: observed ${max_backends} upstream backends in ${overage_count}/${sample_count} samples, exceeding pool_size ${POOL_SIZE}"
    fi
    info "${label}: transient upstream backend overshoot (${max_backends} vs pool_size ${POOL_SIZE} in ${overage_count}/${sample_count} samples)"
  fi
  if [[ "$target" != "direct" ]] && (( max_backends > MAX_SERVER_CONNS )); then
    fatal "${label}: observed ${max_backends} upstream backends, exceeding max_server_conns ${MAX_SERVER_CONNS}"
  fi

  if ! tps="$(extract_tps "$out_file")"; then
    cat "$out_file" >&2 || true
    fatal "${label}: could not parse tps from pgbench output"
  fi
  require_decimal "$tps" "${label} tps"

  if [[ -n "$cpu_usec_start" ]]; then
    if (( cpu_usec_end < cpu_usec_start )); then
      fatal "${label}: pooler CPU usage went backwards"
    fi
    tx_count="$(awk '/number of transactions actually processed:/ { print $6; exit }' "$out_file")"
    if [[ ! "$tx_count" =~ ^[1-9][0-9]*$ ]]; then
      fatal "${label}: could not parse pgbench transaction count for CPU accounting"
    fi
    cpu_seconds="$(awk -v start="$cpu_usec_start" -v end="$cpu_usec_end" 'BEGIN { printf "%.6f", (end - start) / 1000000 }')"
    if [[ ! -e "$POOLER_CPU_LOG" || ! -s "$POOLER_CPU_LOG" ]]; then
      printf '# mode=%s\n' "$MODE" >"$POOLER_CPU_LOG"
      printf '# cpu_accounting=container_cgroup_v2_usage_usec;host_proc_ticks_with_cutime_cstime\n' >>"$POOLER_CPU_LOG"
      printf 'target\tworkload\trun\tcpu_seconds\ttransactions\n' >>"$POOLER_CPU_LOG"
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
  if ! wait_for_idle_backends; then
    fatal "${label}: upstream client backends did not drain after stopping ${target}"
  fi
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

summarize_cpu_log() {
  local input="$1" output="$2"
  {
    printf 'target\tworkload\truns\tmedian_cpu_us\n'
    if [[ -s "$input" ]]; then
      awk -F '\t' '
        function median(key, count,    i, j, t) {
          for (i = 1; i <= count; i++) {
            vals[i] = data[key, i] + 0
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
        NF != 5 {
          printf "[compare-poolers] malformed CPU log row at line %d\n", NR > "/dev/stderr"
          exit 1
        }
        {
          key = $1 SUBSEP $2
          if (!(key in seen)) {
            seen[key] = 1
            keys[++key_count] = key
            target[key] = $1
            workload[key] = $2
          }
          idx = ++count[key]
          data[key, idx] = (($4 + 0) / ($5 + 0)) * 1000000
        }
        END {
          for (k = 1; k <= key_count; k++) {
            key = keys[k]
            n = count[key]
            printf "%s\t%s\t%d\t%.3f\n", target[key], workload[key], n, median(key, n)
          }
        }
      ' "$input"
    fi
  } >"$output"
}

emit_report() {
  local summary="$1" baseline_summary="$2" report_file="$3" cpu_summary="$4"
  local workload workflow_text wl_query_mode resync_note="" pgb_prepared=0
  if [[ "$MODE" == "transaction" ]]; then
    resync_note=", prepared-statement cache=100"
    pgb_prepared=100
  fi
  {
    printf '# PostgreSQL %s-pooler benchmark\n\n' "$MODE"
    printf 'Generated: %s UTC\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '## Machine\n\n'
    printf -- '- Host: %s (%s %s %s)\n' "$MACHINE_HOST" "$MACHINE_OS" "$MACHINE_KERNEL" "$MACHINE_ARCH"
    printf -- '- CPU: %s; logical CPUs: %s; sockets: %s; cores/socket: %s; threads/core: %s\n' \
      "$MACHINE_CPU_MODEL" "$MACHINE_CPUS" "$MACHINE_SOCKETS" "$MACHINE_CORES" "$MACHINE_THREADS"
    printf -- '- Memory: %s MiB total, %s MiB available at start; swap: %s MiB; cgroup memory limit: %s\n' \
      "$MACHINE_MEM_TOTAL_MIB" "$MACHINE_MEM_AVAILABLE_MIB" "$MACHINE_SWAP_TOTAL_MIB" "$MACHINE_CGROUP_MEM_MAX"
    printf -- '- cgroup CPU limit: %s; load average at start: %s; Docker server: %s\n\n' \
      "$MACHINE_CGROUP_CPU_MAX" "$MACHINE_LOADAVG" "$DOCKER_VERSION"
    printf '## Setup\n\n'
    if [[ "$MODE" == "session" ]]; then
      printf -- "- Pooling mode: \`session\`; pgbench query protocol: \`prepared\` for steady, \`extended\` for churn (Odyssey cannot run prepared \`--connect\`).\n"
    else
      printf -- "- Pooling mode: \`%s\`; pgbench query protocol: \`extended\` for both workloads.\n" "$MODE"
    fi
    printf -- "- PostgreSQL: \`%s\`\n" "$POSTGRES_IMAGE"
    printf -- "- PgBouncer: \`%s\`\n" "$PGBOUNCER_IMAGE"
    printf -- "- PgDog: \`%s\`\n" "$PGDOG_IMAGE"
    printf -- "- Pgpool-II: \`%s\`\n" "$PGPOOL_IMAGE"
    printf -- "- Odyssey: \`%s\`\n" "$ODYSSEY_IMAGE"
    printf -- "- PgCat: \`%s\`\n" "$PGCAT_IMAGE"
    printf -- "- pgagroal: \`%s\`\n" "$PGAGROAL_IMAGE"
    printf -- "- Bloodpool: host binary \`%s\`\n" "$POOLER_BIN"
    printf -- '- Scale: %s; pool_size: %s; max_client_conn: %s; max_server_conns: %s\n' \
      "$SCALE" "$POOL_SIZE" "$MAX_CLIENT_CONN" "$MAX_SERVER_CONNS"
    printf -- '- Runs: %s measured runs per target/workload; warmup: %ss; duration: %ss\n' \
      "$RUNS" "$WARMUP" "$DURATION"
    printf -- "- Pooler resource limits: every pooler target is capped at %s CPU core(s) (CPUQuota=%s%%) and %s MiB memory; Docker targets use \`--cpus\`/\`--memory\`, host Bloodpool uses a systemd user scope.\n" \
      "$CPU_LIMIT" "$CPU_QUOTA_PERCENT" "$MEMORY_LIMIT_MIB"
    printf -- '- Target order rotates each round to reduce ordering bias.\n'
    printf -- '- Upstream PostgreSQL auth: SCRAM-SHA-256 for every target.\n'
    printf -- "- Client auth: Bloodpool cleartext password, PgBouncer \`auth_type=plain\`, PgDog MD5, Pgpool-II SCRAM-SHA-256, Odyssey clear-text, PgCat MD5, pgagroal SCRAM-SHA-256.\n"
    printf -- "- Bloodpool runs \`pool_mode=%s\`, \`pool_size=%s\`, \`max_client_conn=%s\`%s.\n" "$MODE" "$POOL_SIZE" "$MAX_CLIENT_CONN" "$resync_note"
    printf -- "- PgBouncer runs \`pool_mode=%s\`, \`max_prepared_statements=%s\`.\n" "$MODE" "$pgb_prepared"
    printf -- "- PgDog runs \`pooler_mode=%s\`, \`workers=5\`, extended prepared statements, \`auth_type=md5\`, query parser off, upstream TLS disabled, and connection logging off.\n" "$MODE"
    if [[ "$MODE" == "session" ]]; then
      printf -- "- Pgpool-II runs with \`pool_mode=session\`, \`num_init_children=%s\`, and \`max_pool=1\`; process-per-client means \`num_init_children\` is the concurrent upstream cap here. Its throwaway benchmark login is stored plaintext in \`pool_passwd\` so upstream SCRAM authentication works.\n" "$POOL_SIZE"
    fi
    printf -- "- Odyssey runs with \`pool=%s\`, \`pool_size=%s\`, and \`client_max=%s\`.\n" "$MODE" "$POOL_SIZE" "$MAX_CLIENT_CONN"
    printf -- "- PgCat runs \`pool_mode=%s\`, \`worker_threads=5\`, \`pool_size=%s\`, \`idle_timeout=30000\`, \`autoreload=15000\`, and \`prepared_statements_cache_size=100\`.\n" "$MODE" "$POOL_SIZE"
    if has_target pgagroal && target_supports_mode pgagroal "$MODE"; then
      if [[ "$MODE" == "transaction" ]]; then
        printf -- "- pgagroal runs \`pipeline=transaction\`, \`max_connections=%s\`, \`blocking_timeout=30\`, and pool limit max=%s initial=%s min=1.\n" "$MAX_CLIENT_CONN" "$POOL_SIZE" "$POOL_SIZE"
      else
        printf -- "- pgagroal runs \`pipeline=performance\`, \`max_connections=%s\`, \`blocking_timeout=30\`, and pool limit max=%s initial=1 min=1.\n" "$MAX_CLIENT_CONN" "$POOL_SIZE"
      fi
    fi
    printf -- '- PgBouncer, PgDog, Pgpool-II, Odyssey, PgCat, and pgagroal run in Docker containers; measurement is single-host loopback only.\n'
    if (( ${#SKIPPED_NOTES[@]} > 0 )); then
      printf '\n## Skipped combinations\n\n'
      printf -- '- %s\n' "${SKIPPED_NOTES[@]}"
    fi
    printf '\n'

    for workload in churn steady; do
      if [[ "$MODE" == "session" && "$workload" == "steady" ]]; then
        wl_query_mode="prepared"
      else
        wl_query_mode="extended"
      fi
      if [[ "$workload" == "churn" ]]; then
        workflow_text="-c ${CLIENTS} -j ${JOBS} -T ${DURATION} -S -n -M ${wl_query_mode} --connect"
        printf '## Workload: churn (connection per transaction)\n\n'
        printf "\`pgbench %s\`\n\n" "$workflow_text"
        printf "Each client transaction opens a new client connection; \`pool_size=%s\` limits concurrent upstream sessions.\n\n" "$POOL_SIZE"
      else
        workflow_text="-c ${STEADY_CLIENTS} -j ${STEADY_JOBS} -T ${DURATION} -S -n -M ${wl_query_mode}"
        printf '## Workload: steady (persistent client connections)\n\n'
        printf "\`pgbench %s\`\n\n" "$workflow_text"
        if [[ "$MODE" == "session" ]]; then
          printf "Persistent clients fit within \`pool_size=%s\` so every client holds one upstream session.\n\n" "$POOL_SIZE"
        else
          printf "Persistent clients (%s) exceed \`pool_size=%s\`, forcing every %s-mode pooler to multiplex client sessions over %s upstream connections.\n\n" "$STEADY_CLIENTS" "$POOL_SIZE" "$MODE" "$POOL_SIZE"
        fi
      fi
      printf '| Pooler | Runs | TPS median | TPS range | vs direct | CPU µs/tx median | p50 ms | p95 ms | p99 ms | Max upstream conns | Failed |\n'
      printf '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n'
      awk -F '\t' -v wl="$workload" '
        FNR == NR {
          if ($1 == "target" || /^#/ || NF == 0) next
          cpu[$1 SUBSEP $2] = $4
          next
        }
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
            cpu_text = "n/a"
            ck = f[1] SUBSEP f[2]
            if (ck in cpu) {
              cpu_text = sprintf("%.2f", cpu[ck] + 0)
            }
            printf "| %s | %s | %.2f | %.2f-%.2f | %s | %s | %.3f | %.3f | %.3f | %s | %s |\n", \
              f[1], f[3], f[4] + 0, f[5] + 0, f[6] + 0, ratio, cpu_text, f[7] + 0, f[8] + 0, f[9] + 0, f[10], f[11]
          }
        }
      ' "$cpu_summary" "$summary"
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
    printf -- "- This report covers \`%s\` pooling mode only; pgbench query protocols are listed in Setup and every mode is measured separately.\n" "$MODE"
    printf -- '- Unsupported pooler/mode/workload combinations are listed under Skipped combinations and are not run or scored.\n'
    printf -- '- Latency percentiles are computed from pgbench client transaction logs for each run, then median across runs.\n'
    printf -- "- \`CPU µs/tx\` is median pooler CPU time per transaction over the measured pgbench window from container cgroup v2 \`cpu.stat usage_usec\` for container targets (including exited workers) or \`/proc\` process-tree ticks (including reaped children) for host binaries; direct PostgreSQL has no pooler process.\n"
    printf -- "- Pooler CPU/completion throughput is bounded by the per-target resource caps above; PostgreSQL and pgbench are not capped so the pooler remains the measured subject under a consistent envelope.\n"
    printf -- "- \`Max upstream conns\` is sampled every %ss from \`pg_stat_activity\`.\n" "$SAMPLE_INTERVAL"
    printf -- "- Validation rejects a run whose raw sampled maximum exceeds \`pool_size\` by more than two connections, or that stays above \`pool_size\` for more than 50%% of samples; transient \`starting\` upstream connections during reconnects are included in the raw maximum.\n"
  } >"$report_file"
}

main() {
  local round workload target offset pos reason key
  local baseline_summary report_file cpu_summary active_count
  local -A skip_seen=()

  parse_args "$@"
  validate_options
  parse_targets "$POOLERS_RAW"
  configure_pooler_limits

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  require_docker
  collect_machine_info
  info "Machine: ${MACHINE_HOST} | ${MACHINE_CPU_MODEL} | ${MACHINE_CPUS} CPUs | ${MACHINE_MEM_TOTAL_MIB} MiB RAM | cgroup_cpu=${MACHINE_CGROUP_CPU_MAX} cgroup_mem=${MACHINE_CGROUP_MEM_MAX} | load=${MACHINE_LOADAVG} | pooler_cpu_limit=${CPU_LIMIT} core(s) (${CPU_QUOTA_PERCENT}%) | pooler_memory_limit=${MEMORY_LIMIT_MIB} MiB"

  SKIPPED_NOTES=()
  for workload in churn steady; do
    for target in "${TARGETS[@]}"; do
      reason=""
      if ! target_supports_mode "$target" "$MODE"; then
        reason="mode ${MODE} not supported by ${target}"
      elif ! target_supports_workload "$target" "$MODE" "$workload"; then
        reason="${workload} workload not supported for ${target} in ${MODE} mode"
      fi
      if [[ -n "$reason" ]]; then
        key="${target}/${workload}"
        if [[ -z "${skip_seen[$key]:-}" ]]; then
          skip_seen["$key"]=1
          info "skip ${key}: ${reason}"
          SKIPPED_NOTES+=("${key}: ${reason}")
        fi
      fi
    done
  done

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bloodpool-compare.XXXXXX")"
  info "Work directory: ${WORK_DIR}"
  if has_target bloodpool; then
    build_bloodpool
  fi

  RESULTS_FILE="${WORK_DIR}/results.tsv"
  write_results_header "$RESULTS_FILE"
  start_postgres
  init_pgbench
  if ! wait_for_idle_backends; then
    fatal "upstream client backends did not drain after pgbench initialization"
  fi

  for ((round = 1; round <= RUNS; round++)); do
    for workload in churn steady; do
      collect_active_targets "$workload"
      active_count=${#ACTIVE_TARGETS[@]}
      if (( active_count == 0 )); then
        fatal "no targets support ${MODE} mode with ${workload} workload"
      fi
      for ((offset = 0; offset < active_count; offset++)); do
        pos=$(( (offset + round - 1) % active_count ))
        target="${ACTIVE_TARGETS[$pos]}"
        run_one_target "$target" "$workload" "$round"
      done
    done
  done

  info "Summarizing results"
  summarize_results "$RESULTS_FILE" "$WORK_DIR/summary.tsv"
  cpu_summary="$WORK_DIR/cpu-summary.tsv"
  summarize_cpu_log "$POOLER_CPU_LOG" "$cpu_summary"
  baseline_summary="$WORK_DIR/baseline-summary.tsv"
  if [[ -n "$BASELINE_PATH" ]]; then
    summarize_results "$BASELINE_PATH" "$baseline_summary"
  else
    printf 'target\tworkload\truns\tmedian_tps\tmin_tps\tmax_tps\tmedian_p50\tmedian_p95\tmedian_p99\tmax_backends\tfailed\n' >"$baseline_summary"
  fi

  report_file="$WORK_DIR/report.md"
  emit_report "$WORK_DIR/summary.tsv" "$baseline_summary" "$report_file" "$cpu_summary"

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
