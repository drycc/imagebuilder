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

SCENARIOS=(
  prebuild-drops-privileges
  prebuild-mount-rshared
  build-container-default
  build-container-failure
  build-container-skip-existing
  podman-service-wait
  registries-config
  exit-trap-cleanup
)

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

scenario_build_container_default() {
  new_scenario_env build-container-default
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_order podman "version" "system service" "login" "build" "push"
  assert_call_contains podman \
    "login --username e2e-user --password e2e-pass registry.example.com:5000 --tls-verify=false" \
    "off-cluster login"
  assert_call_contains podman \
    "build . -f Dockerfile --tag registry.example.com:5000/drycc/testapp:git-abc123 --network host" \
    "default container build"
  assert_call_contains podman \
    "push registry.example.com:5000/drycc/testapp:git-abc123 --tls-verify=false" \
    "push after build"
  assert_contains "podman version 99.0" "$E2E_TMP/$SCEN.out" "reexec retry visible"
  assert_not_contains "failed" "$E2E_TMP/$SCEN.out" "no failure text"
}

scenario_build_container_failure() {
  new_scenario_env build-container-failure
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  echo 1 > "$STATE/rc-podman-build"
  run_build
  assert_not_zero "$BUILD_RC" "build failure propagates"
  assert_call_contains podman "build . -f Dockerfile" "build attempted"
  assert_call_not_contains podman "push " "no push after failed build"
}

scenario_build_container_skip_existing() {
  new_scenario_env build-container-skip-existing
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  mkdir -p "$STATE/images"
  echo "sha256-abc" > "$STATE/images/registry.example.com_5000_drycc_testapp_git-abc123"
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains podman "login --username e2e-user" "login still happens"
  assert_call_contains podman "images -q registry.example.com:5000/drycc/testapp:git-abc123" \
    "existing image queried"
  assert_call_not_contains podman "build " "no build for existing image"
}

scenario_podman_service_wait() {
  new_scenario_env podman-service-wait
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  echo 1 > "$STATE/rc-podman-service"
  run_build
  assert_not_zero "$BUILD_RC" "missing podman service fails the build"
  assert_contains "Process podman failed" "$E2E_TMP/$SCEN.out" "failure message"
  assert_call_not_contains podman "login " "no login without podman service"
}

scenario_registries_config() {
  new_scenario_env registries-config
  cp "$SCRIPT_DIR/fixtures/etc/registries.conf" /etc/imagebuilder/registries.conf
  cp "$SCRIPT_DIR/fixtures/etc/auths.json" /etc/imagebuilder/auths.json
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_files_equal "$SCRIPT_DIR/fixtures/etc/registries.conf" \
    "$SCEN_HOME/.config/containers/registries.conf" "registries.conf installed"
  assert_files_equal "$SCRIPT_DIR/fixtures/etc/auths.json" \
    "$SCEN_HOME/.docker/config.json" "auths.json installed"
}

scenario_exit_trap_cleanup() {
  new_scenario_env exit-trap-cleanup
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "successful build exit code"
  assert_call_contains pkill "caddy" "exit trap kills caddy"
  assert_call_contains pkill "podman" "exit trap kills podman"

  new_scenario_env exit-trap-cleanup
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  echo 1 > "$STATE/rc-podman-build"
  run_build
  assert_not_zero "$BUILD_RC" "failing build exit code"
  assert_call_contains pkill "caddy" "exit trap still kills caddy on failure"
  assert_call_contains pkill "podman" "exit trap still kills podman on failure"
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
  # The subshell keeps its own errexit; the parent must not treat the
  # scenario's nonzero exit as fatal, so errexit is off only around the call.
  # (Do NOT use `( ... ) || status=$?` — the conditional context disables
  # errexit INSIDE the subshell and lets failed assertions pass silently.)
  status=0
  set +e
  (
    set -Eeuo pipefail
    "scenario_${name//-/_}"
  ) > "$E2E_TMP/${name}.harness.out" 2>&1
  status=$?
  set -e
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

  # Snapshot the pristine /etc/imagebuilder so scenarios that overwrite it
  # (registries-config and later ones) start from a clean state.
  if [ -d /etc/imagebuilder ] && [ ! -d /etc/imagebuilder.orig ]; then
    cp -a /etc/imagebuilder /etc/imagebuilder.orig
  fi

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
