#!/usr/bin/env bash
# Bloodpool benchmark smoke check against pinned PostgreSQL in Docker.
# This is only a smoke check on one host/container, not a rigorous performance result.
# Requires Linux, Docker, mise, and bash. No host psql/pgbench is assumed.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
POOLER_BIN="${REPO_ROOT}/bloodpool"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bloodpool-bench.XXXXXX")"

SCALE="${SCALE:-5}"
CLIENTS="${CLIENTS:-${BENCH_CLIENTS:-20}}"
JOBS="${JOBS:-${BENCH_JOBS:-${CLIENTS}}}"
DURATION="${DURATION:-${BENCH_DURATION:-10}}"

POOL_SIZE=10
MAX_CLIENT_CONN=100
MAX_SERVER_CONNS=50

PG_NAME="bloodpool-bench-pg-$$-${RANDOM}"
PG_CID=""
PG_PORT=""
POOL_PORT=""
POOLER_CONFIG=""
POOLER_LOG=""
CURRENT_POOLER_PID=""
CONTAINERS=()
BG_PIDS=()

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

require_positive_int() {
  local name="$1" value="$2"
  if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: ${name} must be a positive integer, got '${value}'" >&2
    exit 2
  fi
}

require_positive_int "SCALE" "$SCALE"
require_positive_int "CLIENTS" "$CLIENTS"
require_positive_int "JOBS" "$JOBS"
require_positive_int "DURATION" "$DURATION"

is_zombie_or_gone() {
  local pid="$1" stat_line rest
  stat_line="$(cat "/proc/${pid}/stat" 2>/dev/null)" || return 0
  [[ -n "$stat_line" ]] || return 0
  rest="${stat_line##*) }"
  [[ "${rest%% *}" == "Z" ]]
}

is_running() {
  ! is_zombie_or_gone "$1"
}

cleanup() {
  local st=$?
  trap - EXIT INT TERM
  set +e

  if [[ -n "${CURRENT_POOLER_PID:-}" ]]; then
    local pooler_pid="$CURRENT_POOLER_PID"
    CURRENT_POOLER_PID=""
    if ! is_zombie_or_gone "$pooler_pid"; then
      kill -TERM "$pooler_pid" 2>/dev/null
      local i
      for ((i = 0; i < 40; i++)); do
        is_zombie_or_gone "$pooler_pid" && break
        sleep 0.05
      done
      if ! is_zombie_or_gone "$pooler_pid"; then
        kill -KILL "$pooler_pid" 2>/dev/null
      fi
    fi
    wait "$pooler_pid" 2>/dev/null
  fi

  local c
  for c in "${CONTAINERS[@]:-}"; do
    if [[ -n "$c" ]]; then
      docker rm -f "$c" >/dev/null 2>&1
    fi
  done

  local p
  for p in "${BG_PIDS[@]:-}"; do
    if [[ -n "$p" ]] && ! is_zombie_or_gone "$p"; then
      kill -TERM "$p" 2>/dev/null
    fi
  done

  local j alive
  for ((j = 0; j < 20; j++)); do
    alive=0
    for p in "${BG_PIDS[@]:-}"; do
      if [[ -n "$p" ]] && ! is_zombie_or_gone "$p"; then
        alive=1
        break
      fi
    done
    [[ "$alive" -eq 0 ]] && break
    sleep 0.05
  done

  for p in "${BG_PIDS[@]:-}"; do
    if [[ -n "$p" ]]; then
      if ! is_zombie_or_gone "$p"; then
        kill -KILL "$p" 2>/dev/null
      fi
      wait "$p" 2>/dev/null
    fi
  done

  rm -rf -- "$WORK_DIR"
  exit "$st"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_child() {
  local pid="$1" max_ticks="$2" label="$3" i st
  for ((i = 0; i < max_ticks; i++)); do
    if is_zombie_or_gone "$pid"; then
      if wait "$pid"; then
        return 0
      else
        st=$?
        return "$st"
      fi
    fi
    sleep 0.05
  done
  echo "ERROR: timeout waiting for ${label} (pid ${pid})" >&2
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  return 124
}

port_is_open() {
  local port="$1" rc=0
  timeout 0.2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" 2>/dev/null || rc=$?
  [[ "$rc" -eq 0 ]]
}

find_free_port() {
  local attempt port rc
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
  fail "could not find a free loopback port"
}

require_digits() {
  local value="$1" label="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "${label}: expected numeric value, got '${value}'"
}

require_decimal() {
  local value="$1" label="$2"
  [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || fail "${label}: expected numeric value, got '${value}'"
}

run_psql() {
  local port="$1" db="$2" user="$3" password="$4" sslmode="$5"
  shift 5
  docker run -i --rm --network host \
    -e "PGPASSWORD=${password}" \
    -e PGSSLMODE=disable \
    "$POSTGRES_IMAGE" \
    psql "host=127.0.0.1 port=${port} dbname=${db} user=${user} sslmode=${sslmode} connect_timeout=10" \
      -v ON_ERROR_STOP=1 -v VERBOSITY=verbose "$@"
}

run_pgbench() {
  local port="$1" db="$2" user="$3" password="$4"
  shift 4
  docker run --rm --network host \
    -e "PGPASSWORD=${password}" \
    -e PGSSLMODE=disable \
    "$POSTGRES_IMAGE" \
    pgbench -h 127.0.0.1 -p "$port" -U "$user" -d "$db" "$@"
}

run_pgbench_logged() {
  local name="$1" port="$2" log_dir="$3" prefix="$4"
  shift 4
  docker run --rm --name "$name" --network host --user "$(id -u):$(id -g)" \
    -v "${log_dir}:/pgbench-log:rw" \
    -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
    "$POSTGRES_IMAGE" \
    pgbench -h 127.0.0.1 -p "$port" -U postgres -d postgres \
      --log --log-prefix="/pgbench-log/${prefix}" "$@"
}

write_config() {
  local file="$1"
  cat >"$file" <<EOF
listen_host = "127.0.0.1"
listen_port = ${POOL_PORT}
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
log_level = "info"

[[users]]
name = "postgres"
password = "bloodpool_test"
EOF
}

start_pooler() {
  local config="$1" log="$2" port="$3"
  "$POOLER_BIN" --config "$config" >"$log" 2>&1 &
  local pid=$!
  CURRENT_POOLER_PID="$pid"

  local i st
  for ((i = 0; i < 200; i++)); do
    if is_zombie_or_gone "$pid"; then
      if wait "$pid"; then st=0; else st=$?; fi
      CURRENT_POOLER_PID=""
      echo "ERROR: pooler exited during startup with status ${st}" >&2
      cat "$log" >&2 2>/dev/null || true
      return 1
    fi
    if port_is_open "$port"; then
      return 0
    fi
    sleep 0.05
  done
  echo "ERROR: pooler did not start listening on 127.0.0.1:${port} within timeout" >&2
  cat "$log" >&2 2>/dev/null || true
  return 1
}

stop_pooler() {
  local pid="${CURRENT_POOLER_PID:-}"
  [[ -n "$pid" ]] || return 0
  CURRENT_POOLER_PID=""

  if ! is_zombie_or_gone "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for ((i = 0; i < 200; i++)); do
      is_zombie_or_gone "$pid" && break
      sleep 0.05
    done
    if ! is_zombie_or_gone "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  if wait "$pid"; then :; else :; fi
}

start_postgres() {
  PG_PORT="$(find_free_port)"
  PG_CID="$(docker run -d --name "$PG_NAME" \
    -e POSTGRES_PASSWORD=bloodpool_test \
    -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
    -e POSTGRES_DB=postgres \
    -p "127.0.0.1:${PG_PORT}:5432" \
    "$POSTGRES_IMAGE")"
  CONTAINERS+=("$PG_CID")

  local i
  for ((i = 0; i < 240; i++)); do
    if docker exec -e PGPASSWORD=bloodpool_test "$PG_CID" \
      psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -Atqc "SELECT 1" 2>/dev/null | grep -qx '1'; then
      return 0
    fi
    sleep 0.25
  done
  echo "ERROR: PostgreSQL did not become ready on 127.0.0.1:${PG_PORT}" >&2
  docker logs "$PG_CID" >&2 2>/dev/null || true
  fail "PostgreSQL readiness check failed"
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
        exit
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
  local file="$1" label="$2" processed failed rc
  if ! processed="$(parse_pgbench_processed "$file")"; then
    echo "ERROR: ${label}: could not parse pgbench transaction count" >&2
    cat "$file" >&2 || true
    fail "${label}: malformed pgbench output"
  fi
  require_digits "$processed" "${label} processed transactions"
  if ((processed <= 0)); then
    fail "${label}: pgbench processed 0 transactions"
  fi

  rc=0
  failed="$(parse_pgbench_failed "$file")" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    require_digits "$failed" "${label} failed transactions"
    if ((failed != 0)); then
      fail "${label}: pgbench reported ${failed} failed transaction(s)"
    fi
  elif [[ "$rc" -ne 2 ]]; then
    echo "ERROR: ${label}: could not parse pgbench failed-transaction count" >&2
    cat "$file" >&2 || true
    fail "${label}: malformed pgbench failure output"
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
  shopt -s nullglob
  files=("$log_dir/${prefix}"*)
  shopt -u nullglob
  if (( ${#files[@]} == 0 )); then
    fail "${label}: no pgbench transaction log files found in ${log_dir}"
  fi

  local latencies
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
    fail "${label}: malformed pgbench transaction log"
  fi
  if [[ -z "$latencies" ]]; then
    fail "${label}: pgbench transaction log contained no transactions"
  fi

  local count
  count="$(awk 'END { print NR }' <<<"$latencies")"
  require_positive_int_value() {
    local name="$1" value="$2"
    if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
      fail "${name}: expected positive integer, got '${value}'"
    fi
  }
  require_positive_int_value "${label} log lines" "$count"

  local r50=$(((50 * count + 99) / 100))
  local r95=$(((95 * count + 99) / 100))
  local r99=$(((99 * count + 99) / 100))
  local pcts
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
    fail "${label}: could not compute latency percentiles from pgbench logs"
  fi
  printf '%s\n' "$pcts"
}

# Build the pooler if the binary is missing or older than package sources.
NEED_BUILD=0
if [[ ! -x "$POOLER_BIN" ]]; then
  NEED_BUILD=1
elif [[ -n "$(find "$REPO_ROOT" -maxdepth 1 -type f \
  \( -name '*.blood' -o -name 'package.blood' -o -name 'package.lock' -o -name 'mise.toml' \) \
  -newer "$POOLER_BIN" -print -quit)" ]]; then
  NEED_BUILD=1
fi
if [[ "$NEED_BUILD" -eq 1 ]]; then
  echo "Building bloodpool..."
  (cd "$REPO_ROOT" && mise exec -- blood build bloodpool.main -o "$POOLER_BIN")
fi

start_postgres

echo "Initializing pgbench tables (scale ${SCALE}, unlogged)..."
if ! run_pgbench "$PG_PORT" postgres postgres bloodpool_test \
  -i -s "$SCALE" --unlogged-tables \
  >"$WORK_DIR/pgbench_init.out" 2>"$WORK_DIR/pgbench_init.err"; then
  cat "$WORK_DIR/pgbench_init.out" >&2 2>/dev/null || true
  cat "$WORK_DIR/pgbench_init.err" >&2 2>/dev/null || true
  fail "pgbench initialization failed"
fi

POOL_PORT="$(find_free_port)"
while [[ "$POOL_PORT" == "$PG_PORT" ]]; do
  POOL_PORT="$(find_free_port)"
done
POOLER_CONFIG="${WORK_DIR}/bench.toml"
POOLER_LOG="${WORK_DIR}/bench-pooler.log"
write_config "$POOLER_CONFIG"
start_pooler "$POOLER_CONFIG" "$POOLER_LOG" "$POOL_PORT"

LOG_ROOT="${WORK_DIR}/pgbench_logs"
mkdir -p "$LOG_ROOT/direct" "$LOG_ROOT/pooled"
chmod 777 "$LOG_ROOT" "$LOG_ROOT/direct" "$LOG_ROOT/pooled"

# Workload: defaults -c 20 -j 20 -T 10 -S -n -M prepared.
# --connect is required with session pooling when clients (20) exceed pool_size (10):
# without it, pgbench opens all client connections before running queries and would
# block waiting for backends held by other clients that cannot start yet.
# JOBS defaults to CLIENTS: with fewer pgbench threads than clients, a thread blocks
# opening one client's per-transaction connection while another client in the same
# thread holds a pooled backend, deadlocking until wait_timeout_ms expires.
WORKLOAD_ARGS=(-c "$CLIENTS" -j "$JOBS" -T "$DURATION" -S -n -M prepared --connect)

echo "Running direct pgbench workload..."
direct_name="bloodpool-bench-direct-$$-${RANDOM}"
CONTAINERS+=("$direct_name")
if ! run_pgbench_logged "$direct_name" "$PG_PORT" "$LOG_ROOT/direct" "direct" \
  "${WORKLOAD_ARGS[@]}" \
  >"$WORK_DIR/direct.out" 2>"$WORK_DIR/direct.err"; then
  cat "$WORK_DIR/direct.out" >&2 2>/dev/null || true
  cat "$WORK_DIR/direct.err" >&2 2>/dev/null || true
  fail "direct pgbench run failed"
fi

echo "Running pooled pgbench workload with pg_stat_activity sampling..."
pooled_name="bloodpool-bench-pooled-$$-${RANDOM}"
CONTAINERS+=("$pooled_name")
run_pgbench_logged "$pooled_name" "$POOL_PORT" "$LOG_ROOT/pooled" "pooled" \
  "${WORKLOAD_ARGS[@]}" \
  >"$WORK_DIR/pooled.out" 2>"$WORK_DIR/pooled.err" &
pooled_pid=$!
BG_PIDS+=("$pooled_pid")

max_pooler_backends=0
max_total_backends=0
sample_count=0
sample_sql="SELECT COALESCE(sum(CASE WHEN application_name = 'bloodpool' THEN 1 ELSE 0 END), 0)::text || ' ' || count(*)::text FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()"
while is_running "$pooled_pid"; do
  sample="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "$sample_sql")"
  read -r sampled_pooler sampled_total <<<"$sample"
  require_digits "$sampled_pooler" "sampled pooler backend count"
  require_digits "$sampled_total" "sampled total backend count"
  if ((sampled_pooler > max_pooler_backends)); then
    max_pooler_backends=$sampled_pooler
  fi
  if ((sampled_total > max_total_backends)); then
    max_total_backends=$sampled_total
  fi
  sample_count=$((sample_count + 1))
  sleep 0.1
done

pooled_status=0
if wait_child "$pooled_pid" $(((DURATION + 120) * 20)) "pooled pgbench run"; then
  pooled_status=0
else
  pooled_status=$?
fi
if [[ "$pooled_status" -ne 0 ]]; then
  cat "$WORK_DIR/pooled.out" >&2 2>/dev/null || true
  cat "$WORK_DIR/pooled.err" >&2 2>/dev/null || true
  fail "pooled pgbench run failed with status ${pooled_status}"
fi

assert_pgbench_clean "$WORK_DIR/direct.out" "direct pgbench run"
assert_pgbench_clean "$WORK_DIR/pooled.out" "pooled pgbench run"
if ! grep -q '^query mode: prepared$' "$WORK_DIR/direct.out"; then
  fail "direct pgbench run did not report prepared query mode"
fi
if ! grep -q '^query mode: prepared$' "$WORK_DIR/pooled.out"; then
  fail "pooled pgbench run did not report prepared query mode"
fi

if ((sample_count == 0)); then
  fail "collected no pg_stat_activity samples during the pooled run"
fi
if ((max_pooler_backends > POOL_SIZE)); then
  fail "sampled pooler backend count ${max_pooler_backends} exceeded pool_size ${POOL_SIZE}"
fi
if ((max_pooler_backends < 1)); then
  fail "never sampled a pooler backend during the pooled run"
fi
if ((max_total_backends > MAX_SERVER_CONNS)); then
  fail "sampled total backend count ${max_total_backends} exceeded max_server_conns ${MAX_SERVER_CONNS}"
fi

direct_tps=""
if ! direct_tps="$(extract_tps "$WORK_DIR/direct.out")"; then
  cat "$WORK_DIR/direct.out" >&2 2>/dev/null || true
  fail "could not parse TPS from direct pgbench output"
fi
pooled_tps=""
if ! pooled_tps="$(extract_tps "$WORK_DIR/pooled.out")"; then
  cat "$WORK_DIR/pooled.out" >&2 2>/dev/null || true
  fail "could not parse TPS from pooled pgbench output"
fi
require_decimal "$direct_tps" "direct TPS"
require_decimal "$pooled_tps" "pooled TPS"

direct_pcts=""
if ! direct_pcts="$(percentiles_from_logs "$LOG_ROOT/direct" "direct" "direct pgbench")"; then
  fail "could not parse latency percentiles from direct pgbench logs"
fi
pooled_pcts=""
if ! pooled_pcts="$(percentiles_from_logs "$LOG_ROOT/pooled" "pooled" "pooled pgbench")"; then
  fail "could not parse latency percentiles from pooled pgbench logs"
fi
read -r direct_p50 direct_p95 direct_p99 <<<"$direct_pcts"
read -r pooled_p50 pooled_p95 pooled_p99 <<<"$pooled_pcts"
require_decimal "$direct_p50" "direct p50"
require_decimal "$direct_p95" "direct p95"
require_decimal "$direct_p99" "direct p99"
require_decimal "$pooled_p50" "pooled p50"
require_decimal "$pooled_p95" "pooled p95"
require_decimal "$pooled_p99" "pooled p99"

echo
echo "Bloodpool benchmark smoke check (one host/container; NOT a rigorous performance result)"
echo "Workload: -c ${CLIENTS} -j ${JOBS} -T ${DURATION} -S -n -M prepared --connect; scale=${SCALE}; pool_size=${POOL_SIZE}; max_server_conns=${MAX_SERVER_CONNS}"
printf '%-8s %14s %12s %12s %12s\n' "mode" "TPS" "p50_ms" "p95_ms" "p99_ms"
printf '%-8s %14s %12s %12s %12s\n' "direct" "$direct_tps" "$direct_p50" "$direct_p95" "$direct_p99"
printf '%-8s %14s %12s %12s %12s\n' "pooled" "$pooled_tps" "$pooled_p50" "$pooled_p95" "$pooled_p99"
echo "Pooled samples: ${sample_count}; max pooler backends ${max_pooler_backends} <= pool_size ${POOL_SIZE}; max total backends ${max_total_backends} <= max_server_conns ${MAX_SERVER_CONNS}"
echo "This is a smoke check only, not a rigorous performance result."

stop_pooler
