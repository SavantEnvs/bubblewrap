#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

MESON_OPTS=(-Dman=disabled -Dselinux=disabled -Dbash_completion=disabled -Dzsh_completion=disabled)
OUT="$SRC/mayhem/out"
mkdir -p "$OUT"

# meson_setup <builddir> <args...>: configure once, reconfigure on a re-run (build.sh is idempotent).
meson_setup() {
  local dir="$1"; shift
  if [ -f "$dir/build.ninja" ]; then meson setup --reconfigure "$dir" "$@"; else meson setup "$dir" "$@"; fi
}

# 1) Fuzz build. bwrap is one executable whose only untrusted input is its command line
#    (parse_args_recurse in bubblewrap.c), so the whole program is the target. meson only
#    configures (it generates config.h); the sources meson.build lists for `bwrap` are then
#    compiled with afl-clang-fast (AFL instrumentation, Mayhemfile `afl: true`) + $SANITIZER_FLAGS
#    + $DEBUG_FLAGS. bubblewrap.c is compiled with -Dmain=bwrap_main so mayhem/bwrap_args_main.c
#    (a separate object, its own main) can run bwrap as `bwrap --args <input fd> /bin/true`.
AFL_CC=afl-clang-fast
meson_setup "$SRC/mayhem/build-fuzz" -Dtests=false "${MESON_OPTS[@]}"
FUZZ_CFLAGS=(-D_GNU_SOURCE -I"$SRC/mayhem/build-fuzz" -I"$SRC" $SANITIZER_FLAGS $DEBUG_FLAGS -O1)
objs=()
for src in bubblewrap bind-mount network utils chroot_realpath safe_openat; do
  extra=()
  [ "$src" = bubblewrap ] && extra=(-Dmain=bwrap_main)
  AFL_QUIET=1 "$AFL_CC" "${FUZZ_CFLAGS[@]}" "${extra[@]}" -c "$SRC/$src.c" -o "$SRC/mayhem/build-fuzz/fuzz-$src.o"
  objs+=("$SRC/mayhem/build-fuzz/fuzz-$src.o")
done
AFL_QUIET=1 "$AFL_CC" "${FUZZ_CFLAGS[@]}" -c "$SRC/mayhem/bwrap_args_main.c" -o "$SRC/mayhem/build-fuzz/bwrap_args_main.o"
AFL_QUIET=1 "$AFL_CC" "${FUZZ_CFLAGS[@]}" -c "$SRC/mayhem/lsan_off.c" -o "$SRC/mayhem/build-fuzz/lsan_off.o"
AFL_QUIET=1 "$AFL_CC" $SANITIZER_FLAGS $DEBUG_FLAGS "$SRC/mayhem/build-fuzz/bwrap_args_main.o" "${objs[@]}" \
  "$SRC/mayhem/build-fuzz/lsan_off.o" -lcap -o "$OUT/bwrap-args"
# An AFL target is its own reproducer outside afl-fuzz (no -standalone; docs/rules/c.md).

# 2) Oracle build with upstream's NORMAL flags (no sanitizers, no fuzz instrumentation): the real
#    `bwrap` and upstream's own unit test tests/test-utils, which mayhem/test.sh runs.
CFLAGS="$COVERAGE_FLAGS" LDFLAGS="$COVERAGE_FLAGS" meson_setup "$SRC/mayhem/build-test" -Dtests=true "${MESON_OPTS[@]}"
ninja -C "$SRC/mayhem/build-test" -j"$MAYHEM_JOBS" bwrap tests/test-utils
ls -l "$OUT/bwrap-args" "$SRC/mayhem/build-test/bwrap" "$SRC/mayhem/build-test/tests/test-utils"
