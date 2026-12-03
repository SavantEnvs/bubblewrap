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

BUILD="$SRC/mayhem/build-test"
BWRAP="$BUILD/bwrap"
TEST_UTILS="$BUILD/tests/test-utils"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/bwrap-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
passed=0 failed=0

check() {  # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then passed=$((passed + 1)); echo "PASS $1"
  else failed=$((failed + 1)); echo "FAIL $1"; echo "  expected: $2"; echo "  actual:   $3"; fi
}

# 1) Upstream's own unit test (tests/test-utils.c, TAP): every assertion prints `ok N - ...`, a
#    failed one die()s. Count the oks and require the plan line, so a neutered binary fails.
if [ -x "$TEST_UTILS" ]; then
  out="$("$TEST_UTILS" 2>&1)"; rc=$?
  oks="$(printf '%s\n' "$out" | grep -c '^ok [0-9]')"
  printf '%s\n' "$out" | grep -q '^not ok' && rc=1
  check "test-utils: exit status" 0 "$rc"
  check "test-utils: TAP plan" "1..26" "$(printf '%s\n' "$out" | grep '^1\.\.')"
  check "test-utils: ok count" 26 "$oks"
else
  check "test-utils: binary present" yes no
fi

# 2) Known-answer probes of bwrap's command-line parser (parse_args_recurse), the code the
#    bwrap-args fuzz target drives. Each input is rejected during option parsing, before bwrap
#    tries to create namespaces, so the result does not depend on the host's userns policy.
probe() {  # probe <name> <expected stderr> <expected rc> <bwrap args...>
  local name="$1" exp="$2" exprc="$3"; shift 3
  local err rc
  err="$("$BWRAP" "$@" 2>&1 >/dev/null </dev/null)"; rc=$?
  check "$name" "$exp (rc=$exprc)" "$err (rc=$rc)"
}
probe_args() {  # probe_args <name> <expected stderr> <NUL-separated args file content (printf format)>
  local name="$1" exp="$2" err rc
  printf -- "$3" > "$TMP/args"
  err="$("$BWRAP" --args 3 /bin/true 3<"$TMP/args" 2>&1 >/dev/null </dev/null)"; rc=$?
  check "$name" "$exp (rc=1)" "$err (rc=$rc)"
}

check "bwrap --version" "bubblewrap 0.13.2" "$("$BWRAP" --version 2>&1)"
probe "empty --bind source (b6c225df3e)" "bwrap: --bind does not take an empty path argument" 1 --bind "" /x /bin/true
probe "empty --chdir path" "bwrap: --chdir does not take an empty path argument" 1 --chdir "" /bin/true
probe "--chmod out of range" "bwrap: --chmod takes an octal argument <= 07777" 1 --chmod 999 /x /bin/true
probe "--uid not a number" "bwrap: Invalid uid: abc" 1 --uid abc /bin/true
probe_args "--args: unknown option" "bwrap: Unknown option --foo" '--foo\0'
probe_args "--args: nested --args" "bwrap: --args not supported in arguments file" '--args\0003\0'
probe_args "--args: missing operand" "bwrap: --perms takes an argument" '--perms\0'
probe_args "--args: empty --ro-bind dest" "bwrap: --ro-bind does not take an empty path argument" '--ro-bind\0/usr\0\0'

echo "bubblewrap functional tests: $passed passed, $failed failed"
emit_ctrf "bwrap-tap+kat" "$passed" "$failed" 0
