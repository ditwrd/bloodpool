#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# Canonical benchmark harness for the performance-parity phase.
# Primary metric: cpu_perf_ratio (higher is better), the weaker of Bloodpool's
# steady and connection-churn CPU-efficiency ratios against PgBouncer and PgDog.
# CPU efficiency is competitor CPU-seconds per Bloodpool CPU-second per
# transaction, measured from /proc for each pooler during the exact pgbench
# window. It is stable on shared hosts, where TPS ratios swing with scheduler
# contention; the TPS ratio remains reported as perf_ratio.
# Each round runs all targets close together in rotating order and uses the
# median of paired per-round ratios. A comparison uses the lower of its two
# competitor ratios (the hardest competitor).
# Secondary metrics: feature_score (gated at 100), TPS ratios, raw TPS medians.
# Deterministic workload: fixed pgbench parameters, fresh PostgreSQL data dir,
# local Docker images only, no network/time-of-day inputs.

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

POSTGRES_IMAGE="${POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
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
    local clang_bin
    for clang_bin in "$HOME"/.local/share/mise/installs/clang/*/bin/clang; do
      if [[ -x "$clang_bin" ]]; then
        export PATH="$(dirname "$clang_bin"):$PATH"
        export BLOOD_CC="$clang_bin"
        break
      fi
    done
  fi
  if ! command -v blood >/dev/null 2>&1; then
    local blood_bin
    for blood_bin in "$HOME"/.local/share/mise/installs/github-anomalyco-blood/*/blood; do
      if [[ -x "$blood_bin" ]]; then
        export PATH="$(dirname "$blood_bin"):$PATH"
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
  python3 scripts/parity_probe.py \
    --binary "$POOLER_BIN" \
    --pg-container "$PG_CONTAINER" \
    --pg-port "$PG_PORT" \
    --pg-password bloodpool_test \
    --ca-cert "${CERT_DIR}/ca.crt" \
    --server-cert "${CERT_DIR}/server.crt" \
    --server-key "${CERT_DIR}/server.key" \
    --work-dir "${WORK_DIR}/probe" \
    | tee "${WORK_DIR}/probe.out"
  grep -q '^METRIC feature_score=' "${WORK_DIR}/probe.out" \
    || die "feature probe did not emit feature_score"
  awk -F= '
    $1 == "METRIC feature_score" && ($2 + 0) >= 100 { ok = 1 }
    END { exit(ok ? 0 : 1) }
  ' "${WORK_DIR}/probe.out" \
    || die "feature_score dropped below 100"
}

run_performance_benchmark() {
  POSTGRES_IMAGE="$POSTGRES_IMAGE" \
  POOLER_BIN="$POOLER_BIN" \
  POOLER_CPU_LOG="${WORK_DIR}/pooler-cpu.tsv" \
  scripts/compare-poolers.sh \
    --poolers bloodpool,pgbouncer,pgdog \
    --runs 7 \
    --duration 3 \
    --warmup 1 \
    --scale 1 \
    --clients 10 \
    --jobs 10 \
    --results-out "${WORK_DIR}/bench-results.tsv" \
    --markdown-out "${WORK_DIR}/bench-report.md" \
    >"${WORK_DIR}/bench.stdout" 2>"${WORK_DIR}/bench.stderr" \
    || {
      cat "${WORK_DIR}/bench.stderr" >&2
      die "performance benchmark failed"
    }
}

emit_perf_metrics() {
  local results="${WORK_DIR}/bench-results.tsv"
  [[ -f "$results" ]] || die "benchmark results file missing"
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
    function tps_median(target, workload, count,    i, j, t) {
      for (i = 1; i <= count; i++) {
        vals[i] = tps[target SUBSEP workload SUBSEP i] + 0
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
      tps[$1 SUBSEP $2 SUBSEP $3] = $4 + 0
      seen_count[$1 SUBSEP $2]++
    }
    END {
      ws[1] = "steady"
      ws[2] = "churn"
      targets[1] = "bloodpool"
      targets[2] = "pgbouncer"
      targets[3] = "pgdog"
      for (ti = 1; ti <= 3; ti++) {
        t = targets[ti]
        for (wi = 1; wi <= 2; wi++) {
          w = ws[wi]
          n = seen_count[t SUBSEP w]
          if (n < 5) {
            printf "[autoresearch] missing benchmark samples for %s/%s\n", t, w > "/dev/stderr"
            exit 1
          }
          if (ti == 1) {
            if (w == "steady") steady_n = n
            else churn_n = n
          } else if (n != (w == "steady" ? steady_n : churn_n)) {
            printf "[autoresearch] unequal sample counts for %s/%s\n", t, w > "/dev/stderr"
            exit 1
          }
        }
      }
      for (wi = 1; wi <= 2; wi++) {
        w = ws[wi]
        n = (w == "steady" ? steady_n : churn_n)
        for (r = 1; r <= n; r++) {
          b = tps["bloodpool" SUBSEP w SUBSEP r]
          pgb = tps["pgbouncer" SUBSEP w SUBSEP r]
          pgd = tps["pgdog" SUBSEP w SUBSEP r]
          if (!(b > 0) || !(pgb > 0) || !(pgd > 0)) {
            printf "[autoresearch] invalid TPS sample in %s round %d\n", w, r > "/dev/stderr"
            exit 1
          }
          data[w "-pgb", r] = b / pgb
          data[w "-pgd", r] = b / pgd
        }
        vs_pgb = median(w "-pgb", n)
        vs_pgd = median(w "-pgd", n)
        ratio = (vs_pgb < vs_pgd ? vs_pgb : vs_pgd)
        if (w == "steady") {
          steady_ratio = ratio
          steady_vs_pgb = vs_pgb
          steady_vs_pgd = vs_pgd
        } else {
          churn_ratio = ratio
          churn_vs_pgb = vs_pgb
          churn_vs_pgd = vs_pgd
        }
        med_b = tps_median("bloodpool", w, n)
        med_pgb = tps_median("pgbouncer", w, n)
        med_pgd = tps_median("pgdog", w, n)
        if (w == "steady") {
          b_steady = med_b
          pgb_steady = med_pgb
          pgd_steady = med_pgd
        } else {
          b_churn = med_b
          pgb_churn = med_pgb
          pgd_churn = med_pgd
        }
      }
      perf_ratio = (steady_ratio < churn_ratio ? steady_ratio : churn_ratio)
      printf "METRIC bloodpool_steady_tps=%.3f\n", b_steady
      printf "METRIC pgbouncer_steady_tps=%.3f\n", pgb_steady
      printf "METRIC pgdog_steady_tps=%.3f\n", pgd_steady
      printf "METRIC perf_steady_ratio=%.4f\n", steady_ratio
      printf "METRIC perf_steady_vs_pgbouncer=%.4f\n", steady_vs_pgb
      printf "METRIC perf_steady_vs_pgdog=%.4f\n", steady_vs_pgd
      printf "METRIC bloodpool_churn_tps=%.3f\n", b_churn
      printf "METRIC pgbouncer_churn_tps=%.3f\n", pgb_churn
      printf "METRIC pgdog_churn_tps=%.3f\n", pgd_churn
      printf "METRIC perf_churn_ratio=%.4f\n", churn_ratio
      printf "METRIC perf_churn_vs_pgbouncer=%.4f\n", churn_vs_pgb
      printf "METRIC perf_churn_vs_pgdog=%.4f\n", churn_vs_pgd
      printf "METRIC perf_ratio=%.4f\n", perf_ratio
    }
  ' "$results"
}

emit_cpu_metrics() {
  local cpu_log="${WORK_DIR}/pooler-cpu.tsv"
  [[ -s "$cpu_log" ]] || die "pooler CPU log missing"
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
    function cpu_median(target, workload, count,    i, j, t) {
      for (i = 1; i <= count; i++) {
        vals[i] = cpu_us[target SUBSEP workload SUBSEP i] + 0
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
      printf "[autoresearch] malformed CPU log row at line %d\n", NR > "/dev/stderr"
      exit 1
    }
    {
      cputx[$1 SUBSEP $2 SUBSEP $3] = ($4 + 0) / ($5 + 0)
      cpu_us[$1 SUBSEP $2 SUBSEP $3] = cputx[$1 SUBSEP $2 SUBSEP $3] * 1000000
      seen_count[$1 SUBSEP $2]++
    }
    END {
      ws[1] = "steady"
      ws[2] = "churn"
      targets[1] = "bloodpool"
      targets[2] = "pgbouncer"
      targets[3] = "pgdog"
      for (ti = 1; ti <= 3; ti++) {
        t = targets[ti]
        for (wi = 1; wi <= 2; wi++) {
          w = ws[wi]
          n = seen_count[t SUBSEP w]
          if (n < 5) {
            printf "[autoresearch] missing CPU samples for %s/%s\n", t, w > "/dev/stderr"
            exit 1
          }
          if (ti == 1) {
            if (w == "steady") steady_n = n
            else churn_n = n
          } else if (n != (w == "steady" ? steady_n : churn_n)) {
            printf "[autoresearch] unequal CPU sample counts for %s/%s\n", t, w > "/dev/stderr"
            exit 1
          }
        }
      }
      for (wi = 1; wi <= 2; wi++) {
        w = ws[wi]
        n = (w == "steady" ? steady_n : churn_n)
        for (r = 1; r <= n; r++) {
          b = cputx["bloodpool" SUBSEP w SUBSEP r]
          pgb = cputx["pgbouncer" SUBSEP w SUBSEP r]
          pgd = cputx["pgdog" SUBSEP w SUBSEP r]
          if (!(b > 0) || !(pgb > 0) || !(pgd > 0)) {
            printf "[autoresearch] invalid CPU sample in %s round %d\n", w, r > "/dev/stderr"
            exit 1
          }
          data[w "-pgb", r] = pgb / b
          data[w "-pgd", r] = pgd / b
        }
        vs_pgb = median(w "-pgb", n)
        vs_pgd = median(w "-pgd", n)
        ratio = (vs_pgb < vs_pgd ? vs_pgb : vs_pgd)
        med_b = cpu_median("bloodpool", w, n)
        med_pgb = cpu_median("pgbouncer", w, n)
        med_pgd = cpu_median("pgdog", w, n)
        if (w == "steady") {
          cpu_steady_ratio = ratio
          cpu_steady_vs_pgb = vs_pgb
          cpu_steady_vs_pgd = vs_pgd
          b_cpu_steady = med_b
          pgb_cpu_steady = med_pgb
          pgd_cpu_steady = med_pgd
        } else {
          cpu_churn_ratio = ratio
          cpu_churn_vs_pgb = vs_pgb
          cpu_churn_vs_pgd = vs_pgd
          b_cpu_churn = med_b
          pgb_cpu_churn = med_pgb
          pgd_cpu_churn = med_pgd
        }
      }
      cpu_perf_ratio = (cpu_steady_ratio < cpu_churn_ratio ? cpu_steady_ratio : cpu_churn_ratio)
      printf "METRIC bloodpool_steady_cpu_us=%.3f\n", b_cpu_steady
      printf "METRIC pgbouncer_steady_cpu_us=%.3f\n", pgb_cpu_steady
      printf "METRIC pgdog_steady_cpu_us=%.3f\n", pgd_cpu_steady
      printf "METRIC cpu_steady_ratio=%.4f\n", cpu_steady_ratio
      printf "METRIC cpu_steady_vs_pgbouncer=%.4f\n", cpu_steady_vs_pgb
      printf "METRIC cpu_steady_vs_pgdog=%.4f\n", cpu_steady_vs_pgd
      printf "METRIC bloodpool_churn_cpu_us=%.3f\n", b_cpu_churn
      printf "METRIC pgbouncer_churn_cpu_us=%.3f\n", pgb_cpu_churn
      printf "METRIC pgdog_churn_cpu_us=%.3f\n", pgd_cpu_churn
      printf "METRIC cpu_churn_ratio=%.4f\n", cpu_churn_ratio
      printf "METRIC cpu_churn_vs_pgbouncer=%.4f\n", cpu_churn_vs_pgb
      printf "METRIC cpu_churn_vs_pgdog=%.4f\n", cpu_churn_vs_pgd
      printf "METRIC cpu_perf_ratio=%.4f\n", cpu_perf_ratio
    }
  ' "$cpu_log"
}

build_pooler
run_unit_tests
start_postgres
run_feature_probes
run_performance_benchmark
emit_perf_metrics
emit_cpu_metrics

printf '[autoresearch] harness complete\n' >&2
