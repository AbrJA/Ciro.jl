#!/usr/bin/env bash
# Ciro.jl (:uring and :sockets) vs khttp (Rust) benchmark with an external
# client (oha). Starts and cleans up each server as a separate process.
#
# Requires: oha (https://github.com/hatoo/oha), curl, python3 (for JSON parsing)
#
# Usage:   ./benchmarks/run_bench.sh
# Options (environment):
#   DURATION=5s CONNECTIONS=64 JULIA_THREADS=4
#   CIRO_URING_PORT=18080 CIRO_SOCKETS_PORT=18081 KHTTP_PORT=3000
#   SERVER_CPUSET=0-3 CLIENT_CPUSET=4-7   # optional taskset pinning
#   OHA_EXTRA_ARGS=""                     # e.g. "--latency-correction"
#
# Each endpoint is measured in keep-alive (HTTP/1.1 default) and
# Connection: close mode. The same oha settings are used for every server.
set -eo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DURATION="${DURATION:-5s}"
CONNECTIONS="${CONNECTIONS:-64}"
JULIA_THREADS="${JULIA_THREADS:-4}"
CIRO_URING_PORT="${CIRO_URING_PORT:-18080}"
CIRO_SOCKETS_PORT="${CIRO_SOCKETS_PORT:-18081}"
KHTTP_PORT="${KHTTP_PORT:-3000}"
OHA_EXTRA_ARGS="${OHA_EXTRA_ARGS:-}"
SERVER_CPUSET="${SERVER_CPUSET:-}"
CLIENT_CPUSET="${CLIENT_CPUSET:-}"

command -v oha >/dev/null || { echo "ERROR: oha not found (https://github.com/hatoo/oha)" >&2; exit 1; }
command -v curl >/dev/null || { echo "ERROR: curl not found" >&2; exit 1; }
command -v python3 >/dev/null || { echo "ERROR: python3 not found (needed to parse oha JSON)" >&2; exit 1; }

SERVER_TASKSET=()
CLIENT_TASKSET=()
if [ -n "$SERVER_CPUSET" ]; then
    command -v taskset >/dev/null || { echo "ERROR: taskset not found for SERVER_CPUSET" >&2; exit 1; }
    SERVER_TASKSET=(taskset -c "$SERVER_CPUSET")
fi
if [ -n "$CLIENT_CPUSET" ]; then
    command -v taskset >/dev/null || { echo "ERROR: taskset not found for CLIENT_CPUSET" >&2; exit 1; }
    CLIENT_TASKSET=(taskset -c "$CLIENT_CPUSET")
fi

TMPDIR_BENCH="$(mktemp -d)"
PIDS=()
cleanup() {
    for pid in "${PIDS[@]:-}"; do
        [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
    done
    for pid in "${PIDS[@]:-}"; do
        [ -n "$pid" ] || continue
        for _ in $(seq 1 20); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.05
        done
        kill -9 "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    rm -rf "$TMPDIR_BENCH"
}
trap cleanup EXIT INT TERM

port_in_use() {
    curl -sf --max-time 1 "http://127.0.0.1:$1/" >/dev/null 2>&1
}

wait_ready() {
    local name="$1" port="$2" pid="$3" log="$4" tries=0
    while [ "$tries" -lt 600 ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "ERROR: $name exited during startup" >&2
            cat "$log" >&2 || true
            exit 1
        fi
        if port_in_use "$port"; then
            return 0
        fi
        sleep 0.05
        tries=$((tries + 1))
    done
    echo "ERROR: $name did not listen on :$port" >&2
    cat "$log" >&2 || true
    exit 1
}

start_ciro() {
    local name="$1" backend="$2" port="$3"
    if [ "$backend" = "uring" ] && [ ! -f "$ROOT/lib/ciro.so" ]; then
        echo "SKIP: $name (lib/ciro.so missing; run: make -C lib)" >&2
        return 1
    fi
    local log="$TMPDIR_BENCH/$name.log"
    CIRO_PORT="$port" CIRO_BACKEND="$backend" \
        "${SERVER_TASKSET[@]}" julia --startup-file=no --project="$ROOT" \
        --threads="$JULIA_THREADS" "$ROOT/benchmarks/ciro_bench.jl" \
        >"$log" 2>&1 &
    local pid=$!
    PIDS+=("$pid")
    wait_ready "$name" "$port" "$pid" "$log"
    echo "READY: $name on :$port (pid $pid)" >&2
}

start_khttp() {
    local bin="$ROOT/benchmarks/khttp/target/release/server"
    if [ ! -x "$bin" ]; then
        echo "SKIP: khttp (build: cd benchmarks/khttp && cargo build --release)" >&2
        return 1
    fi
    if port_in_use "$KHTTP_PORT"; then
        echo "SKIP: khttp (port :$KHTTP_PORT already in use)" >&2
        return 1
    fi
    local log="$TMPDIR_BENCH/khttp.log"
    "${SERVER_TASKSET[@]}" "$bin" >"$log" 2>&1 &
    local pid=$!
    PIDS+=("$pid")
    wait_ready "khttp" "$KHTTP_PORT" "$pid" "$log"
    echo "READY: khttp on :$KHTTP_PORT (pid $pid)" >&2
}

echo "================================================================"
echo " Ciro.jl (:uring, :sockets) vs khttp — oha external client"
echo "================================================================"
echo "Duration: $DURATION | Connections: $CONNECTIONS | Julia threads: $JULIA_THREADS"
if [ -n "$SERVER_CPUSET" ] || [ -n "$CLIENT_CPUSET" ]; then
    echo "CPU pinning: server=${SERVER_CPUSET:-any} client=${CLIENT_CPUSET:-any}"
fi
echo ""

if port_in_use "$CIRO_URING_PORT"; then
    echo "ERROR: port :$CIRO_URING_PORT already in use" >&2; exit 1
fi
if port_in_use "$CIRO_SOCKETS_PORT"; then
    echo "ERROR: port :$CIRO_SOCKETS_PORT already in use" >&2; exit 1
fi

HAVE_URING=0
HAVE_SOCKETS=0
HAVE_KHTTP=0
if start_ciro "ciro-uring" "uring" "$CIRO_URING_PORT"; then HAVE_URING=1; fi
if start_ciro "ciro-sockets" "sockets" "$CIRO_SOCKETS_PORT"; then HAVE_SOCKETS=1; fi
if start_khttp; then HAVE_KHTTP=1; fi

if [ "$HAVE_URING" -eq 0 ] && [ "$HAVE_SOCKETS" -eq 0 ]; then
    echo "ERROR: no Ciro backend available to benchmark" >&2
    exit 1
fi

FAILED=0
RESULTS="$TMPDIR_BENCH/results.tsv"
touch "$RESULTS"

run_case() {
    local name="$1" port="$2" method="$3" endpoint="$4"
    shift 4
    local json="$TMPDIR_BENCH/oha.json"
    local -a method_args=()
    [ "$method" = "POST" ] && method_args=(-m POST -d "")
    if ! "${CLIENT_TASKSET[@]}" oha -z "$DURATION" -c "$CONNECTIONS" \
            --no-tui --output-format json "${method_args[@]}" "$@" \
            "http://127.0.0.1:${port}${endpoint}" >"$json" 2>"$TMPDIR_BENCH/oha.err"; then
        echo "ERROR: oha failed for $name $method $endpoint" >&2
        cat "$TMPDIR_BENCH/oha.err" >&2 || true
        FAILED=1
        return
    fi
    python3 - "$name" "$method" "$endpoint" "$json" <<'PY' | tee -a "$RESULTS"
import json, sys
name, method, path, fname = sys.argv[1:5]
with open(fname) as f:
    d = json.load(f)
m = d["metrics"]
lat = m["latency_ms"]
rps = m["requests_per_sec"]
p50, p95, p99 = lat["p50"], lat["p95"], lat["p99"]
ok = m["success_rate"]
print(f"{name:<12} {method:<4} {path:<10} {rps:>10.0f} {p50:>8.3f} {p95:>8.3f} {p99:>8.3f} {ok:>7.3f}")
PY
}

print_header() {
    printf "%-12s %-4s %-10s %10s %8s %8s %8s %7s\n" \
        "server" "meth" "endpoint" "req/s" "p50_ms" "p95_ms" "p99_ms" "success"
    echo "----------------------------------------------------------------------------------------"
}

KA=()
CL=(-H "Connection: close")

print_header
for server in "ciro-uring:$CIRO_URING_PORT:$HAVE_URING" \
              "ciro-sockets:$CIRO_SOCKETS_PORT:$HAVE_SOCKETS" \
              "khttp:$KHTTP_PORT:$HAVE_KHTTP"; do
    IFS=: read -r name port enabled <<<"$server"
    [ "$enabled" -eq 1 ] || continue
    for endpoint in "/" "/user/42"; do
        run_case "$name" "$port" "GET" "$endpoint" "${KA[@]}"
        run_case "$name" "$port" "GET" "$endpoint" "${CL[@]}"
    done
    run_case "$name" "$port" "POST" "/user" "${KA[@]}"
    run_case "$name" "$port" "POST" "/user" "${CL[@]}"
done

echo ""
echo "Modes: no extra header = keep-alive; -H 'Connection: close' = close per request."
if [ "$FAILED" -ne 0 ]; then
    echo "Some benchmark runs failed." >&2
    exit 1
fi
