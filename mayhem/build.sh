#!/usr/bin/env bash
#
# mayhem/build.sh — build the redis fuzz targets and the functional-test binaries.
#
# Outputs (all under $SRC/mayhem/out/, gitignored):
#   test/redis-server, test/redis-cli         normal-flags build used by mayhem/test.sh
#   redis-check-rdb, redis-check-aof          sanitized redis-server (mode picked by argv[0])
#   fuzz_resp, fuzz_restore, fuzz_eval, fuzz_function   in-process server harnesses (libFuzzer)
#   fuzz_hiredis_reader                       hiredis reply parser (libFuzzer)
#   <fuzzer>-standalone                       run-once reproducers
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${STANDALONE_FUZZ_MAIN:?STANDALONE_FUZZ_MAIN (from the base image) is required}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
OUT="$SRC/mayhem/out"
rm -rf "$OUT"
mkdir -p "$OUT/test"

# The redis Makefiles keep build settings in src/.make-settings and the deps' .make-* files;
# distclean between the two configurations so no object of one leaks into the other.

# 1) Functional-test build: the project's normal flags (libc malloc so no jemalloc configure).
make distclean >/dev/null
env -u CFLAGS -u LDFLAGS -u DEBUG_FLAGS make -j"$MAYHEM_JOBS" MALLOC=libc \
    CFLAGS="$COVERAGE_FLAGS" LDFLAGS="$COVERAGE_FLAGS" >/dev/null
cp src/redis-server src/redis-cli src/redis-check-rdb src/redis-check-aof "$OUT/test/"

# 2) Sanitized + coverage-instrumented build of the server, Lua and hiredis.
#    fuzzer-no-link (SanCov) needs the sanitizer runtime to provide the callbacks, so it is only
#    added when sanitizers are on (an empty SANITIZER_FLAGS builds a plain reproducer).
COV_FLAGS=""
[ -n "$SANITIZER_FLAGS" ] && COV_FLAGS="-fsanitize=fuzzer-no-link"
# UBSan's -fsanitize=function is relaxed: redis defines callbacks K&R-style (`monotime f()`) and
# calls them through prototyped pointers (`monotime (*)(void)`, ae.c -> monotonic.c), which trips on
# the very first event-loop call of every input. ASan and every other UBSan check stay on and halting.
SANITIZER_FLAGS="$SANITIZER_FLAGS${SANITIZER_FLAGS:+ -fno-sanitize=function}"
make distclean >/dev/null
# LeakSanitizer off at build time: the hook object goes into every link, redis-server included
# (it is the redis-check-rdb / redis-check-aof target).
BLD="$OUT/obj"
mkdir -p "$BLD"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o "$BLD/lsan_off.o"
export CFLAGS="$SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS"
export LDFLAGS="$SANITIZER_FLAGS $COV_FLAGS $BLD/lsan_off.o"
make -j"$MAYHEM_JOBS" MALLOC=libc OPTIMIZATION=-O1 DEBUG="$DEBUG_FLAGS" >/dev/null
cp src/redis-server "$OUT/redis-check-rdb"
cp src/redis-server "$OUT/redis-check-aof"

pv() { make -s -C src -f Makefile -f ../mayhem/print-var.mk MALLOC=libc OPTIMIZATION=-O1 DEBUG="$DEBUG_FLAGS" "print-$1"; }
FINAL_CFLAGS="$(pv FINAL_CFLAGS)"
FINAL_LIBS="$(pv FINAL_LIBS)"
OBJS=""
for o in $(pv REDIS_SERVER_OBJ); do
    [ "$o" = server.o ] || OBJS="$OBJS src/$o"
done
DEPLIBS="deps/hiredis/libhiredis.a deps/lua/src/liblua.a deps/hdr_histogram/libhdrhistogram.a"
INC="-Isrc -Ideps/hiredis -Ideps/lua/src -Ideps/hdr_histogram"

$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$BLD/standalone_main.o"
# server.c minus its main(), so the harness can drive the server in-process.
(cd src && $CC $FINAL_CFLAGS -w -Dmain=redis_main -c server.c -o "$BLD/server_nomain.o")

# One harness source, four entry modes.
for m in resp:FUZZ_MODE_RESP restore:FUZZ_MODE_RESTORE eval:FUZZ_MODE_EVAL function:FUZZ_MODE_FUNCTION; do
    name="fuzz_${m%%:*}"; mode="${m#*:}"
    (cd src && $CC $FINAL_CFLAGS -I. -DFUZZ_MODE="$mode" -c ../mayhem/harnesses/fuzz_server.c -o "$BLD/$name.o")
    $CC $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$BLD/$name.o" "$BLD/server_nomain.o" $OBJS \
        $DEPLIBS "$BLD/lsan_off.o" $FINAL_LIBS -o "$OUT/$name"
    $CC $SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS "$BLD/standalone_main.o" "$BLD/$name.o" "$BLD/server_nomain.o" $OBJS \
        $DEPLIBS "$BLD/lsan_off.o" $FINAL_LIBS -o "$OUT/$name-standalone"
done

# hiredis reply reader.
$CC $SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS -Ideps/hiredis -c mayhem/harnesses/fuzz_hiredis_reader.c \
    -o "$BLD/fuzz_hiredis_reader.o"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$BLD/fuzz_hiredis_reader.o" \
    deps/hiredis/libhiredis.a "$BLD/lsan_off.o" -o "$OUT/fuzz_hiredis_reader"
$CC $SANITIZER_FLAGS $COV_FLAGS $DEBUG_FLAGS "$BLD/standalone_main.o" "$BLD/fuzz_hiredis_reader.o" \
    deps/hiredis/libhiredis.a "$BLD/lsan_off.o" -o "$OUT/fuzz_hiredis_reader-standalone"

echo "build.sh: done"; ls -la "$OUT"
