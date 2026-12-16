#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# EDIT: RUN the test runner that mayhem/build.sh produced, then map its output to counts.
#   ctest:        (cd build-tests && ctest) ; parse "<P> tests passed, <F> failed out of <T>"
#   gtest binary: ./build-tests/<prog> ; parse "[==========] N ... ran." / "[  PASSED  ] P" / "[ SKIPPED ] S"
#   make/minunit: ./out/<runner> ; parse its pass/fail/total
# Do NOT compile here — if the runner is absent, fail (build.sh should have produced it).

BIN="$SRC/mayhem/out/test"
for b in redis-server redis-cli redis-check-rdb redis-check-aof; do
  [ -x "$BIN/$b" ] || { echo "missing $BIN/$b — run mayhem/build.sh first" >&2; exit 1; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/redis-test.XXXXXX")"
SOCK="$WORK/redis.sock"
"$BIN/redis-server" --port 0 --unixsocket "$SOCK" --dir "$WORK" --save "" --appendonly yes \
  --daemonize no --logfile "$WORK/server.log" &
SPID=$!
for _ in $(seq 1 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
cleanup() { kill "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

passed=0; failed=0
cli() { "$BIN/redis-cli" -s "$SOCK" "$@" 2>&1; }
check() {  # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then passed=$((passed+1)); echo "PASS $1";
  else failed=$((failed+1)); echo "FAIL $1: expected [$2] got [$3]"; fi
}

check ping "PONG" "$(cli PING)"
cli SET foo bar >/dev/null
check get "bar" "$(cli GET foo)"
cli INCRBY counter 41 >/dev/null
check incr "42" "$(cli INCR counter)"
cli RPUSH l a b c >/dev/null
check lrange "$(printf 'a\nb\nc')" "$(cli LRANGE l 0 -1)"
cli HSET h f1 v1 f2 v2 >/dev/null
check hget "v2" "$(cli HGET h f2)"
cli ZADD z 3 c 1 a 2 b >/dev/null
check zrange "$(printf 'a\nb\nc')" "$(cli ZRANGE z 0 -1)"
cli SET k1 ohmytext >/dev/null; cli SET k2 mynewtext >/dev/null
check lcs "mytext" "$(cli LCS k1 k2)"
cli XADD s 1-1 f v >/dev/null; cli XADD s 2-1 f w >/dev/null
check xlen "2" "$(cli XLEN s)"
check eval "bar!" "$(cli EVAL "return redis.call('get',KEYS[1])..'!'" 1 foo)"
check function "mylib" "$(cli FUNCTION LOAD "#!lua name=mylib
redis.register_function('f', function(keys, args) return args[1] .. args[1] end)")"
check fcall "xyxy" "$(cli FCALL f 0 xy)"
check pfcount "3" "$(cli PFADD hll a b c >/dev/null; cli PFCOUNT hll)"
check save "OK" "$(cli SAVE)"
check check-rdb "yes" "$("$BIN/redis-check-rdb" "$WORK/dump.rdb" 2>&1 | grep -q 'RDB looks OK' && echo yes)"
check check-aof "yes" "$("$BIN/redis-check-aof" "$WORK/appendonlydir/appendonly.aof.manifest" 2>&1 | grep -q 'is valid' && echo yes)"

emit_ctrf "redis-cli-known-answers" "$passed" "$failed" 0
