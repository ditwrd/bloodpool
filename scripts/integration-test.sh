#!/usr/bin/env bash
# Bloodpool integration test suite against pinned PostgreSQL in Docker.
# Requires Linux, Docker, mise, and bash. No host psql/pgbench is assumed.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
POOLER_BIN="${REPO_ROOT}/bloodpool"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bloodpool-it.XXXXXX")"

PG_NAME="bloodpool-it-pg-$$-${RANDOM}"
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

now_ms() {
  date +%s%3N
}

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
    # rc 0 means something is listening; rc 124 means the probe timed out and is inconclusive.
    if [[ "$rc" -eq 0 || "$rc" -eq 124 ]]; then
      continue
    fi
    printf '%s\n' "$port"
    return 0
  done
  fail "could not find a free loopback port"
}

assert_eq() {
  local actual="$1" expected="$2" label="$3"
  [[ "$actual" == "$expected" ]] || fail "${label}: expected '${expected}', got '${actual}'"
}

assert_ne() {
  local actual="$1" unexpected="$2" label="$3"
  [[ "$actual" != "$unexpected" ]] || fail "${label}: expected a value different from '${unexpected}'"
}

assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  [[ "$haystack" == *"$needle"* ]] || fail "${label}: expected output to contain '${needle}', got: ${haystack}"
}

assert_line() {
  local output="$1" expected="$2" label="$3"
  if ! printf '%s\n' "$output" | grep -Fxq -- "$expected"; then
    echo "ERROR: ${label}: expected line '${expected}' in output:" >&2
    printf '%s\n' "$output" >&2
    exit 1
  fi
}

require_digits() {
  local value="$1" label="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || fail "${label}: expected numeric value, got '${value}'"
}

get_label() {
  local output="$1" key="$2" line
  line="$(printf '%s\n' "$output" | grep -E "^${key}=" | head -n 1 || true)"
  [[ -n "$line" ]] || fail "missing '${key}=' in output: ${output}"
  printf '%s\n' "${line#*=}"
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

wait_for_sql_value() {
  local sql="$1" expected="$2" timeout_secs="$3" label="$4"
  local attempts=$((timeout_secs * 5)) i value
  for ((i = 0; i <= attempts; i++)); do
    value="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "$sql" 2>/dev/null || true)"
    if [[ "$value" == "$expected" ]]; then
      return 0
    fi
    sleep 0.2
  done
  echo "ERROR: timed out after ${timeout_secs}s waiting for ${label}" >&2
  echo "       expected '${expected}', last value '${value}'" >&2
  return 1
}

wait_until_backend_absent() {
  local pid="$1" timeout_secs="$2" label="$3"
  require_digits "$pid" "backend pid for ${label}"
  wait_for_sql_value "SELECT count(*) FROM pg_stat_activity WHERE pid = ${pid}" "0" "$timeout_secs" "$label"
}

write_config() {
  local file="$1" port="$2" pool_size="$3" max_client_conn="$4" max_server_conns="$5"
  local wait_timeout_ms="$6" idle_timeout_ms="$7" connect_timeout_ms="$8" shutdown_timeout_ms="$9"
  cat >"$file" <<EOF
listen_host = "127.0.0.1"
listen_port = ${port}
upstream_host = "127.0.0.1"
upstream_port = ${PG_PORT}
pool_mode = "session"
pool_size = ${pool_size}
max_client_conn = ${max_client_conn}
max_server_conns = ${max_server_conns}
wait_timeout_ms = ${wait_timeout_ms}
idle_timeout_ms = ${idle_timeout_ms}
connect_timeout_ms = ${connect_timeout_ms}
shutdown_timeout_ms = ${shutdown_timeout_ms}
log_level = "info"

[[users]]
name = "postgres"
password = "bloodpool_test"
EOF
}

start_pooler() {
  local config="$1" log="$2" port="$3"
  [[ -z "$CURRENT_POOLER_PID" ]] || fail "internal error: a pooler is already running"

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

start_test_pooler() {
  local name="$1" pool_size="$2" max_client_conn="$3" max_server_conns="$4"
  local wait_timeout_ms="$5" idle_timeout_ms="$6" connect_timeout_ms="$7" shutdown_timeout_ms="$8"
  local extra_user="${9:-}"

  POOL_PORT="$(find_free_port)"
  while [[ "$POOL_PORT" == "$PG_PORT" ]]; do
    POOL_PORT="$(find_free_port)"
  done
  POOLER_CONFIG="${WORK_DIR}/${name}.toml"
  POOLER_LOG="${WORK_DIR}/${name}.log"
  write_config "$POOLER_CONFIG" "$POOL_PORT" "$pool_size" "$max_client_conn" "$max_server_conns" \
    "$wait_timeout_ms" "$idle_timeout_ms" "$connect_timeout_ms" "$shutdown_timeout_ms"
  if [[ "$extra_user" == "with_second_user" ]]; then
    cat >>"$POOLER_CONFIG" <<'EOF'

[[users]]
name = "pool_two_user"
password = "bloodpool_test"
EOF
  fi
  start_pooler "$POOLER_CONFIG" "$POOLER_LOG" "$POOL_PORT"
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

echo "== 1. Basic session =="
direct_one="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'direct_one=' || 1")"
assert_eq "$direct_one" "direct_one=1" "direct PostgreSQL sanity query"
start_test_pooler "basic" 5 20 20 5000 300000 5000 5000
basic_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'pooled_one=' || 1")"
assert_eq "$basic_out" "pooled_one=1" "pooled SELECT 1"
wait_for_sql_value \
  "SELECT application_name FROM pg_stat_activity WHERE application_name = 'bloodpool' AND datname = 'postgres' LIMIT 1" \
  "bloodpool" 5 "pooler backend tagged application_name=bloodpool"
stop_pooler

echo "== 2. Authentication failure, SSL refusal, and no password in logs =="
start_test_pooler "auth" 5 20 20 5000 300000 5000 5000
wrong_password="wrong_pass_${RANDOM}_not_real"
if wrong_out="$(run_psql "$POOL_PORT" postgres postgres "$wrong_password" disable -Atq -c "SELECT 1" 2>&1)"; then
  fail "wrong password unexpectedly succeeded"
fi
assert_contains "$wrong_out" "FATAL" "wrong password response"
assert_contains "$wrong_out" "password authentication failed" "wrong password message"
if unknown_out="$(run_psql "$POOL_PORT" postgres no_such_user_bloodpool bloodpool_test disable -Atq -c "SELECT 1" 2>&1)"; then
  fail "unknown user unexpectedly succeeded"
fi
assert_contains "$unknown_out" "FATAL" "unknown user response"
assert_contains "$unknown_out" "password authentication failed" "unknown user message"
if ssl_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test require -Atq -c "SELECT 1" 2>&1)"; then
  fail "sslmode=require unexpectedly succeeded"
fi
ssl_ok_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'ssl_disabled_ok=' || 1")"
assert_eq "$ssl_ok_out" "ssl_disabled_ok=1" "sslmode=disable connection after refusals"
if ! is_running "$CURRENT_POOLER_PID"; then
  fail "pooler exited after authentication failures"
fi
for secret in "bloodpool_test" "$wrong_password"; do
  if grep -qF -- "$secret" "$POOLER_LOG"; then
    fail "pooler log leaked a password"
  fi
done
stop_pooler

echo "== 3. Reuse and reset =="
baseline_out="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'base_timeout=' || current_setting('statement_timeout'); SELECT 'base_datestyle=' || current_setting('DateStyle');")"
baseline_timeout="$(get_label "$baseline_out" base_timeout)"
baseline_datestyle="$(get_label "$baseline_out" base_datestyle)"
start_test_pooler "reuse" 1 5 1 5000 300000 5000 5000

client_a_sql="$(cat <<'SQL'
SELECT 'a_pid=' || pg_backend_pid();
SET statement_timeout = '5s';
SET application_name = 'client_a';
SET DateStyle = 'SQL, DMY';
CREATE TEMP TABLE bp_temp (id int);
INSERT INTO bp_temp VALUES (42);
PREPARE bp_prepared(int) AS SELECT $1;
LISTEN bp_channel;
SELECT 'a_timeout=' || current_setting('statement_timeout');
SELECT 'a_datestyle=' || current_setting('DateStyle');
SELECT 'a_app=' || current_setting('application_name');
SQL
)"
a_out="$(printf '%s\n' "$client_a_sql" | run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq)"
pid_a="$(get_label "$a_out" a_pid)"
require_digits "$pid_a" "client A backend pid"
assert_eq "$(get_label "$a_out" a_timeout)" "5s" "client A statement_timeout"
assert_eq "$(get_label "$a_out" a_datestyle)" "SQL, DMY" "client A DateStyle"
assert_eq "$(get_label "$a_out" a_app)" "client_a" "client A application_name"

client_b_sql="$(cat <<'SQL'
SELECT 'b_pid=' || pg_backend_pid();
SELECT 'b_temp_absent=' || CASE WHEN to_regclass('pg_temp.bp_temp') IS NULL THEN 'yes' ELSE 'no' END;
SELECT 'b_prepared=' || count(*) FROM pg_prepared_statements;
SELECT 'b_listening=' || count(*) FROM pg_listening_channels();
SELECT 'b_timeout=' || current_setting('statement_timeout');
SELECT 'b_datestyle=' || current_setting('DateStyle');
SELECT 'b_app=' || current_setting('application_name');
SQL
)"
b_out="$(printf '%s\n' "$client_b_sql" | run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq)"
pid_b="$(get_label "$b_out" b_pid)"
require_digits "$pid_b" "client B backend pid"
assert_eq "$pid_b" "$pid_a" "backend reused for client B"
assert_eq "$(get_label "$b_out" b_temp_absent)" "yes" "temp table removed by reset"
assert_eq "$(get_label "$b_out" b_prepared)" "0" "prepared statements removed by reset"
assert_eq "$(get_label "$b_out" b_listening)" "0" "LISTEN channels removed by reset"
assert_eq "$(get_label "$b_out" b_timeout)" "$baseline_timeout" "statement_timeout reset to baseline"
assert_eq "$(get_label "$b_out" b_datestyle)" "$baseline_datestyle" "DateStyle reset to baseline"
assert_eq "$(get_label "$b_out" b_app)" "bloodpool" "application_name reset to bloodpool"
wait_for_sql_value \
  "SELECT application_name FROM pg_stat_activity WHERE pid = ${pid_b}" \
  "bloodpool" 5 "reused backend remains tagged bloodpool"
stop_pooler

echo "== 4. Pool key isolation =="
run_psql "$PG_PORT" postgres postgres bloodpool_test disable -q -c "CREATE DATABASE pool_two" >/dev/null
run_psql "$PG_PORT" postgres postgres bloodpool_test disable -q -c "CREATE ROLE pool_two_user LOGIN PASSWORD 'bloodpool_test'" >/dev/null
start_test_pooler "keys" 3 20 5 5000 300000 5000 5000 with_second_user

p1_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'p1=' || pg_backend_pid() || '|' || current_database()")"
p1_value="$(get_label "$p1_out" p1)"
[[ "$p1_value" == *"|"* ]] || fail "malformed p1 value: ${p1_value}"
p1_pid="${p1_value%%|*}"
p1_db="${p1_value#*|}"
require_digits "$p1_pid" "postgres database backend pid"
assert_eq "$p1_db" "postgres" "postgres database connection"

p2_out="$(run_psql "$POOL_PORT" pool_two postgres bloodpool_test disable -Atq -c "SELECT 'p2=' || pg_backend_pid() || '|' || current_database()")"
p2_value="$(get_label "$p2_out" p2)"
[[ "$p2_value" == *"|"* ]] || fail "malformed p2 value: ${p2_value}"
p2_pid="${p2_value%%|*}"
p2_db="${p2_value#*|}"
require_digits "$p2_pid" "pool_two database backend pid"
assert_eq "$p2_db" "pool_two" "pool_two database connection"
assert_ne "$p2_pid" "$p1_pid" "database pool keys use distinct backends"

p3_out="$(run_psql "$POOL_PORT" postgres pool_two_user bloodpool_test disable -Atq -c "SELECT 'p3=' || pg_backend_pid() || '|' || current_user || '|' || current_database()")"
p3_value="$(get_label "$p3_out" p3)"
IFS='|' read -r p3_pid p3_user p3_db <<<"$p3_value"
require_digits "$p3_pid" "second user backend pid"
assert_eq "$p3_user" "pool_two_user" "second configured user connection"
assert_eq "$p3_db" "postgres" "second configured user database"
assert_ne "$p3_pid" "$p1_pid" "second user uses a distinct backend from postgres"
assert_ne "$p3_pid" "$p2_pid" "second user uses a distinct backend from pool_two"

wait_for_sql_value "SELECT usename || '|' || datname FROM pg_stat_activity WHERE pid = ${p1_pid}" \
  "postgres|postgres" 5 "pg_stat_activity key (postgres, postgres)"
wait_for_sql_value "SELECT usename || '|' || datname FROM pg_stat_activity WHERE pid = ${p2_pid}" \
  "postgres|pool_two" 5 "pg_stat_activity key (postgres, pool_two)"
wait_for_sql_value "SELECT usename || '|' || datname FROM pg_stat_activity WHERE pid = ${p3_pid}" \
  "pool_two_user|postgres" 5 "pg_stat_activity key (pool_two_user, postgres)"
stop_pooler

echo "== 5. Load, limits, and prepared statements =="
if ! run_pgbench "$PG_PORT" postgres postgres bloodpool_test -i -s 1 --unlogged-tables \
  >"$WORK_DIR/pgbench_init.out" 2>"$WORK_DIR/pgbench_init.err"; then
  cat "$WORK_DIR/pgbench_init.out" >&2 2>/dev/null || true
  cat "$WORK_DIR/pgbench_init.err" >&2 2>/dev/null || true
  fail "pgbench initialization failed"
fi
start_test_pooler "load" 2 30 5 10000 300000 5000 5000

# --connect is required for session pooling when pgbench clients exceed pool_size:
# otherwise pgbench opens all client connections before starting queries and blocks
# waiting for backends that the connected clients would hold until they finish.
# -j must equal -c here: with fewer threads than clients, a pgbench thread blocks
# opening one client's per-transaction connection while another client in the same
# thread holds a pooled backend, deadlocking until wait_timeout_ms expires.
load_name="bloodpool-it-load-$$-${RANDOM}"
CONTAINERS+=("$load_name")
docker run --rm --name "$load_name" --network host \
  -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
  "$POSTGRES_IMAGE" \
  pgbench -h 127.0.0.1 -p "$POOL_PORT" -U postgres -d postgres \
    -S -n -M prepared --connect -c 4 -j 4 -T 3 \
  >"$WORK_DIR/pgbench_prepared.out" 2>"$WORK_DIR/pgbench_prepared.err" &
load_pid=$!
BG_PIDS+=("$load_pid")

max_pooler_backends=0
max_total_backends=0
sample_count=0
sample_sql="SELECT COALESCE(sum(CASE WHEN application_name = 'bloodpool' THEN 1 ELSE 0 END), 0)::text || ' ' || count(*)::text FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()"
while is_running "$load_pid"; do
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

load_status=0
if wait_child "$load_pid" $(((3 + 60) * 20)) "pooled pgbench prepared load"; then
  load_status=0
else
  load_status=$?
fi
if [[ "$load_status" -ne 0 ]]; then
  cat "$WORK_DIR/pgbench_prepared.out" >&2 2>/dev/null || true
  cat "$WORK_DIR/pgbench_prepared.err" >&2 2>/dev/null || true
  fail "pooled pgbench prepared run failed with status ${load_status}"
fi
assert_pgbench_clean "$WORK_DIR/pgbench_prepared.out" "pooled pgbench prepared run"
if ! grep -q '^query mode: prepared$' "$WORK_DIR/pgbench_prepared.out"; then
  fail "pooled pgbench prepared run did not report prepared query mode"
fi
if ((sample_count == 0)); then
  fail "collected no pg_stat_activity samples during pooled pgbench run"
fi
if ((max_pooler_backends > 2)); then
  fail "sampled pooler backend count ${max_pooler_backends} exceeded pool_size 2"
fi
if ((max_pooler_backends < 1)); then
  fail "never sampled a pooler backend during the pooled pgbench run"
fi
if ((max_total_backends > 5)); then
  fail "sampled total backend count ${max_total_backends} exceeded max_server_conns 5"
fi
echo "Sampled ${sample_count} times: max pooler backends ${max_pooler_backends} (pool_size 2), max total ${max_total_backends} (max_server_conns 5)"

if ! run_pgbench "$POOL_PORT" postgres postgres bloodpool_test \
  -S -n --connect -c 4 -j 4 -T 2 \
  >"$WORK_DIR/pgbench_simple.out" 2>"$WORK_DIR/pgbench_simple.err"; then
  cat "$WORK_DIR/pgbench_simple.out" >&2 2>/dev/null || true
  cat "$WORK_DIR/pgbench_simple.err" >&2 2>/dev/null || true
  fail "pooled pgbench simple-query run failed"
fi
assert_pgbench_clean "$WORK_DIR/pgbench_simple.out" "pooled pgbench simple-query run"
if ! grep -q '^query mode: simple$' "$WORK_DIR/pgbench_simple.out"; then
  fail "pooled pgbench simple-query run did not report simple query mode"
fi
stop_pooler

echo "== 6. Wait timeout =="
start_test_pooler "wait" 1 10 1 1000 300000 5000 5000
hold_name="bloodpool-it-hold-$$-${RANDOM}"
CONTAINERS+=("$hold_name")
docker run --rm --name "$hold_name" --network host \
  -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
  "$POSTGRES_IMAGE" \
  psql "host=127.0.0.1 port=${POOL_PORT} dbname=postgres user=postgres sslmode=disable connect_timeout=10" \
    -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "SELECT pg_sleep(8)" \
  >"$WORK_DIR/hold.out" 2>&1 &
hold_pid=$!
BG_PIDS+=("$hold_pid")

wait_for_sql_value \
  "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(8)%'" \
  "1" 5 "held pg_sleep backend"

second_start_ms="$(now_ms)"
if second_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 1" 2>&1)"; then
  fail "second client unexpectedly acquired the only backend while it was held"
fi
second_elapsed_ms=$(( $(now_ms) - second_start_ms ))
assert_contains "$second_out" "FATAL" "wait timeout FATAL response"
assert_contains "$second_out" "too many clients and wait queue timeout expired" "wait timeout FATAL message"
# psql connection-failure output omits the SQLSTATE field; protocol_tests.blood verifies
# error_response encodes SQLSTATE 53300 in the wire ErrorResponse start-up path.
if ((second_elapsed_ms >= 6000)); then
  fail "second client took ${second_elapsed_ms}ms; expected wait timeout near 1000ms before the 8s query ended"
fi

hold_status=0
if wait_child "$hold_pid" 200 "held pg_sleep client"; then
  hold_status=0
else
  hold_status=$?
fi
if [[ "$hold_status" -ne 0 ]]; then
  cat "$WORK_DIR/hold.out" >&2 2>/dev/null || true
  fail "held pg_sleep client failed with status ${hold_status}"
fi

after_timeout_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'after_timeout=' || 1")"
assert_eq "$after_timeout_out" "after_timeout=1" "client after wait timeout release"

backend_count="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool'")"
require_digits "$backend_count" "pooler backend count after wait timeout"
if ((backend_count > 1)); then
  fail "leaked backends after wait timeout: found ${backend_count}, expected at most 1"
fi
active_count="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active'")"
assert_eq "$active_count" "0" "no active pooler backends after wait timeout scenario"
stop_pooler

echo "== 7. Idle expiry =="
start_test_pooler "idle" 2 10 5 5000 500 5000 5000
idle_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'idle_pid=' || pg_backend_pid()")"
idle_pid="$(get_label "$idle_out" idle_pid)"
require_digits "$idle_pid" "idle scenario backend pid"
wait_until_backend_absent "$idle_pid" 8 "idle backend expiry"
fresh_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'fresh_pid=' || pg_backend_pid()")"
fresh_pid="$(get_label "$fresh_out" fresh_pid)"
require_digits "$fresh_pid" "fresh backend pid after idle expiry"
assert_ne "$fresh_pid" "$idle_pid" "fresh backend pid after idle expiry"
stop_pooler

echo "== 8. Cancellation =="
start_test_pooler "cancel" 2 10 5 5000 300000 5000 5000
cancel_name="bloodpool-it-cancel-$$-${RANDOM}"
CONTAINERS+=("$cancel_name")
docker run --rm --name "$cancel_name" --network host \
  -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
  "$POSTGRES_IMAGE" \
  psql "host=127.0.0.1 port=${POOL_PORT} dbname=postgres user=postgres sslmode=disable connect_timeout=10" \
    -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "SELECT pg_sleep(10)" \
  >"$WORK_DIR/cancel.out" 2>&1 &
cancel_pid=$!
BG_PIDS+=("$cancel_pid")

wait_for_sql_value \
  "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(10)%'" \
  "1" 5 "active pg_sleep backend before cancel"
cancel_backend_pid="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT pid FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(10)%' LIMIT 1")"
require_digits "$cancel_backend_pid" "cancelled backend pid"

cancel_start_ms="$(now_ms)"
docker kill --signal=INT "$cancel_name" >/dev/null
cancel_status=0
if wait_child "$cancel_pid" 300 "cancelled psql client"; then
  cancel_status=0
else
  cancel_status=$?
fi
cancel_elapsed_ms=$(( $(now_ms) - cancel_start_ms ))
cancel_output="$(cat "$WORK_DIR/cancel.out")"
if [[ "$cancel_output" != *"57014"* && "$cancel_output" != *"canceling statement due to user request"* ]]; then
  fail "psql output did not report query cancellation: ${cancel_output}"
fi
if ((cancel_elapsed_ms >= 7000)); then
  fail "cancelled client exited after ${cancel_elapsed_ms}ms; expected well before the 10s sleep (status ${cancel_status})"
fi
wait_until_backend_absent "$cancel_backend_pid" 8 "cancelled backend discard"
next_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'next_pid=' || pg_backend_pid()")"
next_pid="$(get_label "$next_out" next_pid)"
require_digits "$next_pid" "backend pid after cancellation"
assert_ne "$next_pid" "$cancel_backend_pid" "cancelled backend must not be reused"
stop_pooler

echo "== 9. Disconnect inside a transaction =="
start_test_pooler "txdisconnect" 2 10 5 5000 300000 5000 5000
tx_sql="$(cat <<'SQL'
BEGIN;
SELECT 'tx_pid=' || pg_backend_pid();
SELECT 1;
SQL
)"
tx_out="$(printf '%s\n' "$tx_sql" | run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq)"
tx_pid="$(get_label "$tx_out" tx_pid)"
require_digits "$tx_pid" "transaction backend pid"
wait_until_backend_absent "$tx_pid" 8 "backend from disconnected transaction"
later_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'later_pid=' || pg_backend_pid()")"
later_pid="$(get_label "$later_out" later_pid)"
require_digits "$later_pid" "backend pid after disconnected transaction"
assert_ne "$later_pid" "$tx_pid" "backend from uncommitted transaction must not be reused"
stop_pooler

echo "== 10. COPY TO STDOUT and COPY FROM STDIN =="
start_test_pooler "copy" 1 10 5 5000 300000 5000 5000
copy_out_sql="$(cat <<'SQL'
SELECT 'copy_out_pid=' || pg_backend_pid();
COPY (SELECT g FROM generate_series(1, 5) AS g) TO STDOUT;
SQL
)"
copy_out="$(printf '%s\n' "$copy_out_sql" | run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq)"
copy_pid="$(get_label "$copy_out" copy_out_pid)"
require_digits "$copy_pid" "COPY TO STDOUT backend pid"
for row in 1 2 3 4 5; do
  assert_line "$copy_out" "$row" "COPY TO STDOUT row ${row}"
done

cat >"$WORK_DIR/copy_in.sql" <<'SQL'
SELECT 'copy_in_pid=' || pg_backend_pid();
CREATE TEMP TABLE bp_copy (id int);
COPY bp_copy FROM STDIN;
10
20
30
\.
SELECT 'copy_in_count=' || count(*) FROM bp_copy;
SQL
copy_in_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq <"$WORK_DIR/copy_in.sql")"
assert_eq "$(get_label "$copy_in_out" copy_in_pid)" "$copy_pid" "backend reused after COPY TO STDOUT"
assert_eq "$(get_label "$copy_in_out" copy_in_count)" "3" "COPY FROM STDIN row count"

post_copy_out="$(printf '%s\n' "SELECT 'post_copy_pid=' || pg_backend_pid();" "SELECT 1;" | run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq)"
assert_eq "$(get_label "$post_copy_out" post_copy_pid)" "$copy_pid" "backend reusable after COPY FROM STDIN"
assert_line "$post_copy_out" "1" "query result after COPY sessions"
stop_pooler

echo "== 11. Upstream failure =="
start_test_pooler "upstream" 2 10 5 5000 300000 5000 5000
first_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'first_pid=' || pg_backend_pid()")"
first_pid="$(get_label "$first_out" first_pid)"
require_digits "$first_pid" "initial pooler backend pid"
wait_for_sql_value \
  "SELECT count(*) FROM pg_stat_activity WHERE pid = ${first_pid} AND application_name = 'bloodpool' AND state = 'idle'" \
  "1" 5 "idle pooler backend before termination"
term_out="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT pg_terminate_backend(${first_pid})")"
assert_eq "$term_out" "t" "pg_terminate_backend on idle backend"
wait_until_backend_absent "$first_pid" 5 "terminated idle backend disappearance"
recovered_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'recovered_pid=' || pg_backend_pid()")"
recovered_pid="$(get_label "$recovered_out" recovered_pid)"
require_digits "$recovered_pid" "recovered backend pid"
assert_ne "$recovered_pid" "$first_pid" "pooler must replace a terminated idle backend"

active_name="bloodpool-it-upactive-$$-${RANDOM}"
CONTAINERS+=("$active_name")
docker run --rm --name "$active_name" --network host \
  -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
  "$POSTGRES_IMAGE" \
  psql "host=127.0.0.1 port=${POOL_PORT} dbname=postgres user=postgres sslmode=disable connect_timeout=10" \
    -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "SELECT pg_sleep(10)" \
  >"$WORK_DIR/upactive.out" 2>&1 &
active_client_pid=$!
BG_PIDS+=("$active_client_pid")
wait_for_sql_value \
  "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(10)%'" \
  "1" 5 "active pooler backend before termination"
active_backend_pid="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT pid FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(10)%' LIMIT 1")"
require_digits "$active_backend_pid" "active backend pid before termination"
term_active_out="$(run_psql "$PG_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT pg_terminate_backend(${active_backend_pid})")"
assert_eq "$term_active_out" "t" "pg_terminate_backend on active backend"
active_status=0
if wait_child "$active_client_pid" 200 "client after active backend termination"; then
  active_status=0
else
  active_status=$?
fi
if ((active_status == 0)); then
  cat "$WORK_DIR/upactive.out" >&2 2>/dev/null || true
  fail "client unexpectedly succeeded after active backend termination"
fi
if ! is_running "$CURRENT_POOLER_PID"; then
  fail "pooler died after active upstream termination"
fi
wait_until_backend_absent "$active_backend_pid" 5 "terminated active backend disappearance"
alive_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 'alive_pid=' || pg_backend_pid()")"
alive_pid="$(get_label "$alive_out" alive_pid)"
require_digits "$alive_pid" "backend pid after active upstream failure"
assert_ne "$alive_pid" "$active_backend_pid" "pooler must serve a fresh backend after active termination"
stop_pooler

echo "== 12. Graceful and forced shutdown =="
start_test_pooler "shutdown" 2 10 5 5000 300000 5000 5000
grace_name="bloodpool-it-grace-$$-${RANDOM}"
CONTAINERS+=("$grace_name")
docker run --rm --name "$grace_name" --network host \
  -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
  "$POSTGRES_IMAGE" \
  psql "host=127.0.0.1 port=${POOL_PORT} dbname=postgres user=postgres sslmode=disable connect_timeout=10" \
    -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "SELECT pg_sleep(4)" \
  >"$WORK_DIR/grace.out" 2>&1 &
grace_pid=$!
BG_PIDS+=("$grace_pid")
wait_for_sql_value \
  "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(4)%'" \
  "1" 5 "active query before graceful shutdown"

grace_pooler_pid="$CURRENT_POOLER_PID"
shutdown_start_ms="$(now_ms)"
kill -TERM "$grace_pooler_pid"

listener_closed=0
for ((i = 0; i < 100; i++)); do
  if ! port_is_open "$POOL_PORT"; then
    listener_closed=1
    break
  fi
  sleep 0.05
done
if ((listener_closed == 0)); then
  fail "pooler listener did not close after SIGTERM"
fi
if new_out="$(run_psql "$POOL_PORT" postgres postgres bloodpool_test disable -Atq -c "SELECT 1" 2>&1)"; then
  fail "new client connection unexpectedly succeeded after listener closed during shutdown"
fi

grace_status=0
if wait_child "$grace_pid" 200 "active client during graceful shutdown"; then
  grace_status=0
else
  grace_status=$?
fi
if ((grace_status != 0)); then
  cat "$WORK_DIR/grace.out" >&2 2>/dev/null || true
  fail "active query failed during graceful shutdown with status ${grace_status}"
fi

CURRENT_POOLER_PID=""
pooler_status=0
if wait_child "$grace_pooler_pid" 200 "pooler graceful shutdown exit"; then
  pooler_status=0
else
  pooler_status=$?
fi
shutdown_elapsed_ms=$(( $(now_ms) - shutdown_start_ms ))
if ((pooler_status != 0)); then
  fail "pooler exited with status ${pooler_status} on graceful shutdown"
fi
if ((shutdown_elapsed_ms >= 6000)); then
  fail "pooler graceful shutdown took ${shutdown_elapsed_ms}ms, exceeding the 5s grace period"
fi
echo "Graceful shutdown finished in ${shutdown_elapsed_ms}ms; active query completed successfully"

# Forced shutdown timeout: short grace period, long active query.
start_test_pooler "forced" 2 10 5 5000 300000 5000 500
forced_name="bloodpool-it-forced-$$-${RANDOM}"
CONTAINERS+=("$forced_name")
docker run --rm --name "$forced_name" --network host \
  -e PGPASSWORD=bloodpool_test -e PGSSLMODE=disable \
  "$POSTGRES_IMAGE" \
  psql "host=127.0.0.1 port=${POOL_PORT} dbname=postgres user=postgres sslmode=disable connect_timeout=10" \
    -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "SELECT pg_sleep(10)" \
  >"$WORK_DIR/forced.out" 2>&1 &
forced_pid=$!
BG_PIDS+=("$forced_pid")
wait_for_sql_value \
  "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bloodpool' AND state = 'active' AND query ILIKE '%pg_sleep(10)%'" \
  "1" 5 "active query before forced shutdown"

forced_pooler_pid="$CURRENT_POOLER_PID"
forced_start_ms="$(now_ms)"
kill -TERM "$forced_pooler_pid"
CURRENT_POOLER_PID=""
forced_pooler_status=0
if wait_child "$forced_pooler_pid" 200 "pooler forced shutdown timeout"; then
  forced_pooler_status=0
else
  forced_pooler_status=$?
fi
if ((forced_pooler_status != 0)); then
  fail "pooler exited with status ${forced_pooler_status} on forced shutdown"
fi
forced_pooler_elapsed=$(( $(now_ms) - forced_start_ms ))
if ((forced_pooler_elapsed >= 4000)); then
  fail "pooler forced shutdown took ${forced_pooler_elapsed}ms, expected about the 500ms grace timeout"
fi

forced_status=0
if wait_child "$forced_pid" 200 "client after forced shutdown"; then
  forced_status=0
else
  forced_status=$?
fi
forced_elapsed=$(( $(now_ms) - forced_start_ms ))
forced_output="$(cat "$WORK_DIR/forced.out")"
if ((forced_status == 0)); then
  fail "active query client unexpectedly succeeded after forced shutdown: ${forced_output}"
fi
if [[ "$forced_output" != *"57P01"* && "$forced_output" != *"terminating connection due to administrator command"* ]]; then
  fail "forced shutdown client did not report FATAL 57P01: ${forced_output}"
fi
if ((forced_elapsed >= 6000)); then
  fail "client exited ${forced_elapsed}ms after forced shutdown, expected well before the 10s query"
fi
echo "Forced shutdown finished in ${forced_pooler_elapsed}ms and terminated the active client in ${forced_elapsed}ms"

echo "All integration scenarios passed."
