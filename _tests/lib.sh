#!/usr/bin/env bash
# Shared helpers for the imagebuilder test suites.
#
# This file is sourced by functional-test.sh (L1, inside the test image) and
# imagebuilder-e2e.sh (L2, on the host). It intentionally does not enable
# `set -e`; the orchestrators own shell options.
#
# shellcheck disable=SC2034  # contract variables (SCEN, STATE, BUILD_RC...) are set here and read by other files

if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drycc-imagebuilder-test.XXXXXX")
fi

DRYCC_UID=${DRYCC_UID:-1001}
DRYCC_GID=${DRYCC_GID:-1001}

log() { printf '\033[32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN: %s\033[0m\n' "$*" >&2; }
fail() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  exit 1
}

# wait_for <timeout-seconds> <command...>
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 1
  done
}

# ---------------------------------------------------------------------------
# Assertions (L1 scenarios run with errexit; a failed assertion fails the
# scenario subshell)
# ---------------------------------------------------------------------------

assert_eq() {
  local expected=$1 actual=$2 label=$3
  if [ "$expected" != "$actual" ]; then
    printf 'assert_eq FAILED [%s]: expected <%s>, got <%s>\n' \
      "$label" "$expected" "$actual" >&2
    return 1
  fi
}

assert_contains() {
  local needle=$1 file=$2 label=$3
  if ! grep -Fq -- "$needle" "$file"; then
    printf 'assert_contains FAILED [%s]: <%s> not found in %s\n' \
      "$label" "$needle" "$file" >&2
    return 1
  fi
}

assert_not_contains() {
  local needle=$1 file=$2 label=$3
  if grep -Fq -- "$needle" "$file"; then
    printf 'assert_not_contains FAILED [%s]: <%s> found in %s\n' \
      "$label" "$needle" "$file" >&2
    return 1
  fi
}

assert_file_contains() { assert_contains "$@"; }

# ---------------------------------------------------------------------------
# L1 functional-suite helpers
# ---------------------------------------------------------------------------

SCEN=""
WORKSPACE=""
SCEN_HOME=""
STATE=""
BUILD_RC=0

# new_scenario_env <name>
#
# WORKSPACE is deliberately /workspace (not a per-scenario directory): the
# build script extracts tarballs into the absolute path /workspace (build:104)
# and prebuild chowns that same path, so the scenarios must exercise the real
# one. /workspace is cleaned before every scenario.
new_scenario_env() {
  SCEN=$1
  local base="$E2E_TMP/$SCEN"
  rm -rf "$base"
  mkdir -p "$base/home" "$base/state"
  chmod 0777 "$base/state"
  chown "${DRYCC_UID}:${DRYCC_GID}" "$base/home"
  rm -rf /workspace
  mkdir -p /workspace
  SCEN_HOME="$base/home"
  STATE="$base/state"
  WORKSPACE=/workspace
  BUILD_RC=0
}

# run_prebuild <command...>
#
# Invokes the real prebuild (as root; it drops privileges itself via gosu)
# with HOME pointed at the per-scenario home. Captures output and exit code.
run_prebuild() {
  local out="$E2E_TMP/${SCEN}.out"
  BUILD_RC=0
  (
    cd "$WORKSPACE"
    export HOME="$SCEN_HOME"
    export DRYCC_UID DRYCC_GID
    /imagebuilder/prebuild "$@"
  ) > "$out" 2>&1 || BUILD_RC=$?
}

# can_mount_rshared
#
# Probes whether this environment can perform `mount --make-rshared /`
# (privileged container / root). Cached in SKIP_PREBUILD once resolved;
# SKIP_PREBUILD=1 from the environment forces the degraded path.
can_mount_rshared() {
  mount --make-rshared / > /dev/null 2>&1
}

resolve_privilege_mode() {
  if [ "${SKIP_PREBUILD:-0}" != "1" ]; then
    if can_mount_rshared; then
      SKIP_PREBUILD=0
    else
      warn "cannot mount --make-rshared / (unprivileged runner); prebuild scenarios will SKIP"
      SKIP_PREBUILD=1
    fi
  fi
  export SKIP_PREBUILD
}
