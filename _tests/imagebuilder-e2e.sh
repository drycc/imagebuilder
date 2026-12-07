#!/usr/bin/env bash
# L2 real-run integration suite for the imagebuilder production image.
#
# Runs the real entrypoint chain (init-stack -> prebuild -> build) with
# `podman run --privileged` against a real local registry:2, real inner
# podman builds, a real caddy proxy (on-cluster scenarios) and a real
# rclone-served S3 fixture (tar scenario). Requires a ROOTFUL podman agent;
# rootless outer containers cannot provide the subuid mapping the inner
# builds need. The design lives in
# docs/specs/2026-12-07-imagebuilder-test-suite-design.md.
#
# Usage:
#   imagebuilder-e2e.sh --list
#   imagebuilder-e2e.sh [--only <scenario>]
#
# Environment:
#   PROFILE        core (default) or extended
#   E2E_ONLY       run one scenario
#   E2E_KEEP=1     keep the registry and artifacts after the run
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"

PROFILE=${PROFILE:-core}
E2E_ONLY=${E2E_ONLY:-}
E2E_KEEP=${E2E_KEEP:-0}
DEV_REGISTRY=${DEV_REGISTRY:-registry.drycc.cc}
CODENAME=${CODENAME:-trixie}
VERSION=${VERSION:-git-$(git -C "$REPO_ROOT" rev-parse --short HEAD 2> /dev/null || echo local)}
IMAGE="$DEV_REGISTRY/drycc/imagebuilder:$VERSION"
export DEV_REGISTRY CODENAME VERSION

CORE_SCENARIOS=(container-build-offcluster)
EXTENDED_SCENARIOS=()

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

scenario_container_build_offcluster() {
  new_e2e_scenario container-build-offcluster
  prepare_etc
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN touch /ok
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_not_contains "Process podman failed" "$E2E_OUT" "inner podman service started"
  assert_manifest "$REG_HOST" drycc/e2e-app "$VERSION"
}

# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

cleanup() {
  local status=$?
  stop_s3_fixture
  stop_local_registry
  if [ "$status" -ne 0 ] || [ "${E2E_KEEP:-0}" = "1" ]; then
    if [ -d "$E2E_TMP" ]; then
      printf '\033[33mWARN: artifacts kept at %s\033[0m\n' "$E2E_TMP" >&2
    fi
  else
    rm -rf "$E2E_TMP"
  fi
  exit "$status"
}
trap cleanup EXIT

run_scenario() {
  local name=$1 status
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
    return 0
  fi
  # one retry for nested-podman flakiness (design §12)
  warn "scenario $name failed (exit $status); retrying once"
  printf 'FAIL %s (exit %s) — first attempt\n' "$name" "$status" >&2
  cat "$E2E_TMP/${name}.harness.out" >&2
  status=0
  set +e
  (
    set -Eeuo pipefail
    "scenario_${name//-/_}"
  ) > "$E2E_TMP/${name}.harness-retry.out" 2>&1
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    printf 'PASS %s (after retry)\n' "$name"
    return 0
  fi
  printf 'FAIL %s (exit %s) — retry also failed\n' "$name" "$status" >&2
  cat "$E2E_TMP/${name}.harness-retry.out" >&2
  cat "$E2E_OUT" >&2 2> /dev/null || true
  FAILED=$((FAILED + 1))
}

build_image() {
  if podman image exists "$IMAGE"; then
    log "image $IMAGE already built"
    return
  fi
  log "build production image $IMAGE"
  DRYCC_REGISTRY="$DEV_REGISTRY" VERSION="$VERSION" \
    make -C "$REPO_ROOT" podman-build > "$E2E_TMP/image-build.log" 2>&1 \
    || { cat "$E2E_TMP/image-build.log" >&2; fail "production image build failed"; }
}

main() {
  local scenarios=("${CORE_SCENARIOS[@]}")
  if [ "$PROFILE" = "extended" ]; then
    scenarios=("${CORE_SCENARIOS[@]}" "${EXTENDED_SCENARIOS[@]}")
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --list)
        printf '%s\n' "${scenarios[@]}"
        return 0
        ;;
      --only)
        [ "$#" -ge 2 ] || fail "--only requires a scenario name"
        scenarios=("$2")
        shift
        ;;
      *)
        fail "unknown option: $1"
        ;;
    esac
    shift
  done

  log "profile=$PROFILE scenarios: ${scenarios[*]}"
  check_rootful
  build_image
  # probe: a privileged container of the built image must be able to mount
  podman run --rm --privileged --entrypoint mount "$IMAGE" --make-rshared / \
    || fail "privileged containers cannot mount on this agent (rootful? cgroup v2?)"
  log "rootful capability check passed"
  start_local_registry

  local scenario
  FAILED=0
  for scenario in "${scenarios[@]}"; do
    run_scenario "$scenario"
  done

  printf '==> %s scenarios: %s failed\n' "${#scenarios[@]}" "$FAILED"
  [ "$FAILED" -eq 0 ]
}

main "$@"
