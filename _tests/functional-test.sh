#!/usr/bin/env bash
# L1 functional suite for the imagebuilder build scripts.
#
# Runs INSIDE the test image (rootfs/Dockerfile.test) via
# `make test-functional`. Scenarios invoke the real prebuild/build/get_object
# scripts with PATH doubles standing in for every external command.
#
# Usage:
#   functional-test.sh [--list] [--only <scenario>] [--self-check]
#
# Environment:
#   SKIP_PREBUILD=1   force the degraded (no prebuild mount) path
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"

# Activate installed stacks (jq/yq/gosu) exactly as the production entrypoint
# does; a no-op outside the container.
if [ -f /usr/bin/init-stack ]; then
  # shellcheck source=/dev/null
  source /usr/bin/init-stack
fi

SCENARIOS=(prebuild-drops-privileges prebuild-mount-rshared)

scenario_prebuild_drops_privileges() {
  if [ "${SKIP_PREBUILD:-0}" = "1" ]; then
    skip_scenario "SKIP_PREBUILD=1 (mount would fail before the gosu drop)"
  fi
  new_scenario_env prebuild-drops-privileges
  run_prebuild id
  assert_eq 0 "$BUILD_RC" "prebuild exit code"
  assert_contains "uid=${DRYCC_UID}" "$E2E_TMP/$SCEN.out" "gosu dropped to uid ${DRYCC_UID}"
  assert_contains "gid=${DRYCC_GID}" "$E2E_TMP/$SCEN.out" "gosu dropped to gid ${DRYCC_GID}"
}

scenario_prebuild_mount_rshared() {
  if [ "${SKIP_PREBUILD:-0}" = "1" ]; then
    skip_scenario "SKIP_PREBUILD=1 (cannot mount --make-rshared / here)"
  fi
  new_scenario_env prebuild-mount-rshared
  run_prebuild true
  assert_eq 0 "$BUILD_RC" "prebuild exit code after rshared mount"
}

# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

SKIP_RC=200

skip_scenario() {
  printf '%s\n' "$*" > "$E2E_TMP/${SCEN}.skip"
  exit "$SKIP_RC"
}

run_scenario() {
  local name=$1 status
  SCEN="$name"
  status=0
  (
    set -Eeuo pipefail
    "scenario_${name//-/_}"
  ) > "$E2E_TMP/${name}.harness.out" 2>&1 || status=$?
  if [ "$status" -eq 0 ]; then
    printf 'PASS %s\n' "$name"
  elif [ "$status" -eq "$SKIP_RC" ]; then
    printf 'SKIP %s: %s\n' "$name" "$(cat "$E2E_TMP/${name}.skip" 2> /dev/null || true)"
    SKIPPED=$((SKIPPED + 1))
  else
    printf 'FAIL %s (exit %s)\n' "$name" "$status" >&2
    cat "$E2E_TMP/${name}.harness.out" >&2
    FAILED=$((FAILED + 1))
  fi
  return 0
}

SKIPPED=0
FAILED=0

main() {
  resolve_privilege_mode

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --list)
        printf '%s\n' "${SCENARIOS[@]}"
        return 0
        ;;
      --only)
        if [ "$#" -lt 2 ]; then
          fail "--only requires a scenario name"
        fi
        SCENARIOS=("$2")
        shift
        ;;
      --self-check)
        # Implemented in a later task; reserved here so the flag is stable.
        fail "--self-check is not implemented yet"
        ;;
      *)
        fail "unknown option: $1"
        ;;
    esac
    shift
  done

  local scenario
  for scenario in "${SCENARIOS[@]}"; do
    run_scenario "$scenario"
  done

  local total=${#SCENARIOS[@]}
  local passed=$((total - FAILED - SKIPPED))
  printf '==> %s scenarios: %s passed, %s skipped, %s failed\n' \
    "$total" "$passed" "$SKIPPED" "$FAILED"
  [ "$FAILED" -eq 0 ]
}

main "$@"
