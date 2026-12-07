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

CORE_SCENARIOS=(
  container-build-offcluster
  container-build-oncluster
  container-multi-ptype
  tar-fetch-build
  container-build-failure
  chart-config
)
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

scenario_container_build_oncluster() {
  new_e2e_scenario container-build-oncluster
  prepare_etc
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN touch /ok
EOF
  local proxy_port
  proxy_port=$(free_port)
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=on-cluster" \
    "DRYCC_REGISTRY_PROXY_HOST=127.0.0.1:${proxy_port}" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=127.0.0.1:${proxy_port}/drycc/e2e-app:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_contains "Process caddy started" "$E2E_OUT" "real caddy proxy started"
  # the push went through the caddy proxy; the manifest is reachable directly
  assert_manifest "$REG_HOST" drycc/e2e-app "$VERSION"
}

scenario_container_multiptype() {
  new_e2e_scenario container-multi-ptype
  prepare_etc
  mkdir -p "$E2E_WS/.drycc" "$E2E_WS/dockerfiles/web" "$E2E_WS/dockerfiles/worker"
  cat > "$E2E_WS/.drycc/web.yaml" <<EOF
ptype: web
build:
  docker: dockerfiles/web
EOF
  cat > "$E2E_WS/.drycc/worker.yaml" <<EOF
ptype: worker
build:
  docker: dockerfiles/worker
EOF
  cat > "$E2E_WS/dockerfiles/web/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN touch /ok-web
EOF
  cat > "$E2E_WS/dockerfiles/worker/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN touch /ok-worker
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_manifest "$REG_HOST" drycc/e2e-app "$VERSION"
  assert_manifest "$REG_HOST" drycc/e2e-app-worker "$VERSION"
}

scenario_tar_fetch_build() {
  new_e2e_scenario tar-fetch-build
  prepare_etc
  # seed the fixture tgz into the s3 fixture bucket "apps"
  mkdir -p "$E2E_TMP/s3/apps"
  tar -C "$SCRIPT_DIR/fixtures/apps/tarball-src" -czf "$E2E_TMP/s3/apps/app.tgz" .
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app:${VERSION}" \
    "DRYCC_STORAGE_ACCESSKEY=${S3_KEY}" \
    "DRYCC_STORAGE_SECRETKEY=${S3_SECRET}" \
    "DRYCC_STORAGE_ENDPOINT=${S3_URL}" \
    "DRYCC_STORAGE_PATH_STYLE=true" \
    "DRYCC_STORAGE_BUCKET=apps" \
    "TAR_PATH=app.tgz"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_file_exists "$E2E_WS/app-marker.txt" "tarball extracted into workspace"
  assert_manifest "$REG_HOST" drycc/e2e-app "$VERSION"
}

scenario_container_build_failure() {
  new_e2e_scenario container-build-failure
  prepare_etc
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN /bin/false
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app-fail:${VERSION}"
  assert_not_zero "$E2E_RC" "broken Dockerfile fails the build"
  assert_manifest_absent "$REG_HOST" drycc/e2e-app-fail "$VERSION"
}

# extract_chart_config <rendered-yaml> <key>: prints a ConfigMap data value —
# either a quoted scalar or a 4-space-indented literal block.
extract_chart_config() {
  local file=$1 key=$2
  awk -v key="$key" '
    !done && index($0, "  " key ": \"") == 1 {
      line = $0
      sub("^  " key ": \"", "", line)
      sub("\"$", "", line)
      print line
      done = 1
      next
    }
    !done && index($0, "  " key ": |") == 1 { block = 1; next }
    block {
      if (index($0, "    ") == 1) { print substr($0, 5); next }
      exit
    }
  ' "$file"
}

scenario_chart_config() {
  new_e2e_scenario chart-config
  local rendered="$E2E_TMP/chart-rendered.yaml"
  command -v helm > /dev/null 2>&1 || fail "helm is required for chart-config"
  helm template "$REPO_ROOT/charts/imagebuilder" > "$rendered"
  extract_chart_config "$rendered" buildpacks > "$E2E_ETC/buildpacks"
  extract_chart_config "$rendered" "auths.json" > "$E2E_ETC/auths.json"
  extract_chart_config "$rendered" "registries.conf" > "$E2E_ETC/registries.conf"
  [ -s "$E2E_ETC/buildpacks" ] || fail "chart extraction produced empty buildpacks"
  [ -s "$E2E_ETC/registries.conf" ] || fail "chart extraction produced empty registries.conf"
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
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-chart:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_files_equal "$E2E_ETC/registries.conf" \
    "$E2E_HOME/.config/containers/registries.conf" "chart-rendered registries.conf consumed"
  assert_manifest "$REG_HOST" drycc/e2e-chart "$VERSION"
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
  start_s3_fixture

  local scenario
  FAILED=0
  for scenario in "${scenarios[@]}"; do
    run_scenario "$scenario"
  done

  printf '==> %s scenarios: %s failed\n' "${#scenarios[@]}" "$FAILED"
  [ "$FAILED" -eq 0 ]
}

# Execute only when run directly; sourcing defines the scenario functions so
# harness-level verification can drive them without the orchestrator.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  trap cleanup EXIT
  main "$@"
fi
