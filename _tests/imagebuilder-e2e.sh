#!/usr/bin/env bash
# L2 real-run integration suite for the imagebuilder production image.
#
# Runs the real source/gateway/build roles as separate containers from one
# production image, against real local HTTP/HTTPS registries, real inner podman
# builds, Caddy, and an rclone-served S3 fixture. The build container remains
# privileged; source and gateway do not mount each other's credential paths.
# Requires a ROOTFUL podman agent for the complete suite;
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
# CODENAME and DEV_REGISTRY are injected by Woodpecker from secrets; they
# must be provided — a silent default would build from the wrong base image
# or registry and report a misleading result.
: "${CODENAME:?CODENAME env required (woodpecker secret: codename)}"
: "${DEV_REGISTRY:?DEV_REGISTRY env required (woodpecker secret: dev_registry)}"
VERSION=${VERSION:-git-$(git -C "$REPO_ROOT" rev-parse --short HEAD 2> /dev/null || echo local)}
IMAGE="$DEV_REGISTRY/drycc/imagebuilder:$VERSION"
export DEV_REGISTRY CODENAME VERSION

CORE_SCENARIOS=(
  container-build-offcluster
  container-build-oncluster
  gateway-oncluster-wrong-ca
  container-build-bearer
  container-multiptype
  tar-fetch-build
  container-build-failure
  container-build-admin-api-blocked
  container-build-env-scrub
  gateway-path-scope
  chart-config
)
EXTENDED_SCENARIOS=(
  buildpack-build
  buildpack-clear-cache
  runsc-container-sandbox
  runsc-buildpack-sandbox
)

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
  mkdir -p "$E2E_ETC/tls"
  cp "$ONCLUSTER_CA" "$E2E_ETC/tls/ca.crt"
  # The isolated sidecar namespace reaches the host's plain-HTTP base registry
  # through Podman's host alias; only the output upstream is HTTPS on-cluster.
  local base_registry="host.containers.internal:${REG_HOST##*:}"
  cat >> "$E2E_ETC/registries.conf" <<EOF

[[registry]]
prefix = "${base_registry}"
location = "${base_registry}"
insecure = true
EOF
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${base_registry}/library/busybox:latest
RUN touch /ok
EOF
  local proxy_port
  proxy_port=$(free_port)
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=on-cluster" \
    "DRYCC_REGISTRY_PROXY_HOST=127.0.0.1:${proxy_port}" \
    "DRYCC_REGISTRY_HOST=drycc-registry:5000" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=127.0.0.1:${proxy_port}/drycc/e2e-app:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_manifest_oncluster drycc/e2e-app "$VERSION"
}

scenario_gateway_oncluster_wrong_ca() {
  new_e2e_scenario gateway-oncluster-wrong-ca
  prepare_etc
  mkdir -p "$E2E_ETC/tls"
  openssl req -new -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=wrong-e2e-ca" -keyout "$E2E_TMP/wrong-ca.key" \
    -out "$E2E_ETC/tls/ca.crt" > /dev/null 2>&1
  local proxy_port
  proxy_port=$(free_port)
  E2E_RC=0
  set +e
  podman run --rm --network "$ONCLUSTER_NETWORK" \
    -v "$E2E_ETC:/etc/imagebuilder:ro" \
    -e DRYCC_REGISTRY_LOCATION=on-cluster \
    -e DRYCC_REGISTRY_HOST=drycc-registry:5000 \
    -e DRYCC_REGISTRY_USERNAME=e2e-user \
    -e DRYCC_REGISTRY_PASSWORD=e2e-pass \
    -e "GATEWAY_HOST=127.0.0.1:${proxy_port}" \
    -e GATEWAY_USER=e2e-gateway \
    -e GATEWAY_PASS=e2e-gateway-pass \
    -e "IMAGE_NAME=127.0.0.1:${proxy_port}/drycc/e2e-app:${VERSION}" \
    --entrypoint /bin/bash "$IMAGE" -c '
      source /usr/bin/init-stack >/dev/null
      exec /imagebuilder/prebuild /imagebuilder/registry
    ' > "$E2E_OUT" 2>&1
  E2E_RC=$?
  set -e
  assert_not_zero "$E2E_RC" "wrong CA prevents gateway startup"
  assert_contains "certificate-verified upstream registry drycc-registry:5000 unreachable" \
    "$E2E_OUT" "TLS authentication fails closed"
}

scenario_container_build_bearer() {
  new_e2e_scenario container-build-bearer
  # off-cluster push through the gateway against a real Bearer-token registry:
  # the gateway exchanges the random per-build credential for a token scoped
  # to the app repository, so the push lands without the real credential ever
  # reaching the build.
  prepare_etc
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN touch /ok
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${BEARER_REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${BEARER_REG_HOST}/drycc/e2e-bearer:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  # the manifest is reachable under the original domain, authenticated via
  # the fixture's token server
  assert_manifest_bearer "$BEARER_REG_HOST" drycc/e2e-bearer "$VERSION"
}

scenario_container_multiptype() {
  new_e2e_scenario container-multiptype
  prepare_etc
  mkdir -p "$E2E_WS/.drycc" "$E2E_WS/dockerfiles/web" "$E2E_WS/dockerfiles/worker"
  cat > "$E2E_WS/.drycc/web.yaml" <<EOF
ptype: web
build:
  docker: dockerfiles/web/Dockerfile
EOF
  cat > "$E2E_WS/.drycc/worker.yaml" <<EOF
ptype: worker
build:
  docker: dockerfiles/worker/Dockerfile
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
  # the build script appends the ptype suffix to IMAGE_NAME's TAG
  # (${IMAGE_NAME}-worker), not to the repository name
  assert_manifest "$REG_HOST" drycc/e2e-app "$VERSION"
  assert_manifest "$REG_HOST" drycc/e2e-app "${VERSION}-worker"
}

scenario_tar_fetch_build() {
  new_e2e_scenario tar-fetch-build
  prepare_etc
  # Build the fixture tgz at runtime: the inner build pulls the base image
  # from the REAL e2e registry, so a static fixture Dockerfile (L1's
  # registry.example.com placeholder) would not resolve on a real agent
  # (CI-694: "lookup registry.example.com: no such host").
  local tar_src="$E2E_TMP/tar-src"
  mkdir -p "$E2E_TMP/s3/apps" "$tar_src"
  echo "e2e buildpack app marker" > "$tar_src/app-marker.txt"
  printf 'FROM %s/library/busybox:latest\nRUN touch /ok\n' "$REG_HOST" \
    > "$tar_src/Dockerfile"
  tar -C "$tar_src" -czf "$E2E_TMP/s3/apps/app.tgz" .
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

scenario_container_build_admin_api_blocked() {
  new_e2e_scenario container-build-admin-api-blocked
  prepare_etc
  # The build container shares the pod network namespace. If Caddy's admin
  # API (localhost:2019) is reachable, a malicious RUN could POST /load and
  # read GATEWAY_AUTH, i.e. the real registry credential. This must fail.
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN if wget -q --spider http://127.0.0.1:2019/config/ 2>/dev/null; then \
      echo "caddy admin API reachable from the build container" >&2; \
      exit 1; \
    fi
RUN touch /admin-blocked
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-admin:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_manifest "$REG_HOST" drycc/e2e-admin "$VERSION"
}

scenario_container_build_env_scrub() {
  new_e2e_scenario container-build-env-scrub
  prepare_etc
  # Bare names in .build-arg make pack/podman resolve the value from their own
  # environment. With the scrubbed environment the resolved values must be
  # empty, so a build that declares these ARGs sees nothing.
  printf 'DRYCC_REGISTRY_PASSWORD\nDRYCC_STORAGE_SECRETKEY\n' > "$E2E_WS/.build-arg"
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
ARG DRYCC_REGISTRY_PASSWORD
ARG DRYCC_STORAGE_SECRETKEY
RUN if [ -n "\$DRYCC_REGISTRY_PASSWORD" ] || [ -n "\$DRYCC_STORAGE_SECRETKEY" ]; then \
      echo "secret leaked into the build environment" >&2; \
      exit 1; \
    fi
RUN touch /env-scrubbed
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "DRYCC_STORAGE_ACCESSKEY=leaktest-accesskey" \
    "DRYCC_STORAGE_SECRETKEY=leaktest-secretkey" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-envscrub:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_manifest "$REG_HOST" drycc/e2e-envscrub "$VERSION"
}

scenario_gateway_path_scope() {
  new_e2e_scenario gateway-path-scope
  prepare_etc
  start_gateway \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${BEARER_REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${BEARER_REG_HOST}/drycc/scopeapp:${VERSION}" \
    "LOG_LEVEL=error"
  local auth="$GATEWAY_USER:$GATEWAY_PASS" base="http://${GATEWAY_HOST}"
  local ping own_read other_read catalog own_write other_write encoded_write dotdot_write encoded_read dotdot_read
  ping=$(curl -s -o /dev/null -w '%{http_code}' -u "$auth" "$base/v2/")
  own_read=$(curl -s -o /dev/null -w '%{http_code}' -u "$auth" \
    "$base/v2/drycc/scopeapp/manifests/latest")
  other_read=$(curl -s -o /dev/null -w '%{http_code}' -u "$auth" \
    "$base/v2/other/repo/manifests/latest")
  catalog=$(curl -s -o /dev/null -w '%{http_code}' -u "$auth" "$base/v2/_catalog")
  own_write=$(curl -s -o /dev/null -w '%{http_code}' -X POST -u "$auth" \
    "$base/v2/drycc/scopeapp/blobs/uploads/")
  other_write=$(curl -s -o /dev/null -w '%{http_code}' -X POST -u "$auth" \
    "$base/v2/other/repo/blobs/uploads/")
  encoded_write=$(curl --path-as-is -s -o /dev/null -w '%{http_code}' -X POST -u "$auth" \
    "$base/v2/drycc%2Fscopeapp%2F..%2Fother/repo/blobs/uploads/")
  dotdot_write=$(curl --path-as-is -s -o /dev/null -w '%{http_code}' -X POST -u "$auth" \
    "$base/v2/drycc/scopeapp/../../other/repo/blobs/uploads/")
  encoded_read=$(curl --path-as-is -s -o /dev/null -w '%{http_code}' -u "$auth" \
    "$base/v2/drycc%2Fscopeapp%2F..%2Fother/repo/manifests/latest")
  dotdot_read=$(curl --path-as-is -s -o /dev/null -w '%{http_code}' -u "$auth" \
    "$base/v2/drycc/scopeapp/../../other/repo/manifests/latest")
  stop_gateway
  {
    echo "ping=$ping own_read=$own_read other_read=$other_read catalog=$catalog"
    echo "own_write=$own_write other_write=$other_write encoded_write=$encoded_write dotdot_write=$dotdot_write"
    echo "encoded_read=$encoded_read dotdot_read=$dotdot_read"
  } > "$E2E_OUT"
  assert_contains "ping=401" "$E2E_OUT" "API ping is forwarded for registry authentication"
  assert_contains "own_read=401" "$E2E_OUT" "current-repository read reaches the Bearer upstream"
  assert_contains "other_read=403" "$E2E_OUT" "cross-repository read is rejected"
  assert_contains "catalog=403" "$E2E_OUT" "catalog read is rejected"
  assert_contains "own_write=401" "$E2E_OUT" "current-repository write reaches the Bearer upstream"
  assert_contains "other_write=403" "$E2E_OUT" "cross-repository write is rejected"
  assert_contains "encoded_write=403" "$E2E_OUT" "encoded write traversal is rejected"
  assert_contains "dotdot_write=403" "$E2E_OUT" "dot-dot write traversal is rejected"
  assert_contains "encoded_read=403" "$E2E_OUT" "encoded read traversal is rejected"
  assert_contains "dotdot_read=403" "$E2E_OUT" "dot-dot read traversal is rejected"
}

scenario_chart_config() {
  new_e2e_scenario chart-config
  local rendered="$E2E_TMP/chart-rendered.yaml"
  command -v helm > /dev/null 2>&1 || fail "helm is required for chart-config"
  # Render with the e2e registry marked insecure: the chart's default
  # registries.conf points at the production HTTPS registry, which the inner
  # podman cannot use to pull the e2e busybox base. The value override keeps
  # the pipeline real (helm -> ConfigMap -> /etc/imagebuilder -> build).
  local registries_value
  registries_value=$(printf 'unqualified-search-registries = ["%s"]\n\n[[registry]]\nprefix = "%s"\nlocation = "%s"\ninsecure = true\n' \
    "$REG_HOST" "$REG_HOST" "$REG_HOST")
  helm template "$REPO_ROOT/charts/imagebuilder" \
    --set-string containerRegistries="$registries_value" > "$rendered"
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
# Extended: buildpack scenarios with a minimal local CNB builder
# ---------------------------------------------------------------------------

# make_builder: builds and pushes the minimal CNB fixture stack+builder into
# the local registry. The recipe was validated end-to-end (pack builder
# create + pack build --publish) against the real pack CLI:
#   - stack build image needs CNB_USER_ID/GROUP_ID envs AND `USER <uid>`
#     (the lifecycle's detector refuses to run as root), plus a matching
#     passwd/group record (creator looks up the uid to set HOME and USER)
#   - buildpack API 0.12 (lifecycle 0.21 supports up to 0.12)
#   - builder.toml order groups use `id`, not `buildpack`
#   - launch.toml processes.command is an ARRAY in lifecycle 0.21
# pack itself runs in a container from the production image, driving the
# HOST podman socket (works rootless and rootful; the socket path is
# detected via podman info).
make_builder() {
  local cnb="$E2E_TMP/cnb" pack_socket
  mkdir -p "$cnb/cnb"
  # builder.toml references the buildpack via uri "cnb" (relative to the
  # config), so the fixture must live at $cnb/cnb exactly as validated
  cp -a "$SCRIPT_DIR/fixtures/cnb/." "$cnb/cnb/"

  cat > "$cnb/stack-build.Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
ENV CNB_STACK_ID=drycc.e2e
LABEL io.buildpacks.stack.id=drycc.e2e
ENV CNB_USER_ID=1000 CNB_GROUP_ID=1000
RUN addgroup -g 1000 cnb && adduser -D -u 1000 -G cnb cnb \
    && mkdir -p /cnb && chown 1000:1000 /cnb
USER 1000
EOF
  cat > "$cnb/stack-run.Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
ENV CNB_STACK_ID=drycc.e2e
LABEL io.buildpacks.stack.id=drycc.e2e
ENV CNB_USER_ID=1000 CNB_GROUP_ID=1000
RUN mkdir -p /cnb
EOF
  podman build -q -t "${REG_HOST}/drycc/e2e-stack-build:1" \
    -f "$cnb/stack-build.Dockerfile" "$cnb" > /dev/null \
    || fail "stack build image failed"
  podman build -q -t "${REG_HOST}/drycc/e2e-stack-run:1" \
    -f "$cnb/stack-run.Dockerfile" "$cnb" > /dev/null \
    || fail "stack run image failed"
  podman push -q --tls-verify=false "${REG_HOST}/drycc/e2e-stack-build:1" > /dev/null \
    || fail "stack build image push failed"
  podman push -q --tls-verify=false "${REG_HOST}/drycc/e2e-stack-run:1" > /dev/null \
    || fail "stack run image push failed"

  cat > "$cnb/builder.toml" <<EOF
[[buildpacks]]
id = "drycc/noop"
version = "0.0.1"
uri = "cnb"

[[order]]
[[order.group]]
id = "drycc/noop"
version = "0.0.1"

[stack]
id = "drycc.e2e"
build-image = "${REG_HOST}/drycc/e2e-stack-build:1"
run-image = "${REG_HOST}/drycc/e2e-stack-run:1"
EOF

  pack_socket=$(podman info -f '{{.Host.RemoteSocket.Path}}')
  podman run --rm --network host \
    -v "$pack_socket:/var/run/docker.sock" \
    -v "$cnb:/ctx" -w /ctx \
    --entrypoint /opt/drycc/pack/bin/pack "$IMAGE" \
    builder create "${REG_HOST}/drycc/e2e-builder:1" \
    --config /ctx/builder.toml --pull-policy if-not-present \
    > "$E2E_TMP/pack-builder-create.log" 2>&1 \
    || { cat "$E2E_TMP/pack-builder-create.log" >&2; fail "pack builder create failed"; }
  podman push -q --tls-verify=false "${REG_HOST}/drycc/e2e-builder:1" > /dev/null \
    || fail "builder image push failed"
  log "minimal CNB builder ready: ${REG_HOST}/drycc/e2e-builder:1"
}

scenario_buildpack_build() {
  new_e2e_scenario buildpack-build
  prepare_etc
  printf '%s\n' "${REG_HOST}/drycc/e2e-builder:1" > "$E2E_ETC/buildpacks"
  echo "e2e buildpack app" > "$E2E_WS/app.txt"
  run_imagebuilder \
    "DRYCC_STACK=buildpack" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app-pack:${VERSION}" \
    "DRYCC_DEBUG=1"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_not_contains "Process podman failed" "$E2E_OUT" "inner podman service started"
  assert_contains "is trusted" "$E2E_OUT" "the platform builder uses trusted creator"
  assert_not_contains "pack.local/lifecycle/" "$E2E_OUT" \
    "trusted creator does not create a separate lifecycle image"
  assert_contains "e2e noop buildpack ran" "$E2E_OUT" "the fixture buildpack executed"
  assert_manifest "$REG_HOST" drycc/e2e-app-pack "$VERSION"
  assert_manifest "$REG_HOST" drycc/e2e-app-pack latest
  assert_manifest "$REG_HOST" drycc/e2e-app-pack cache
}

scenario_buildpack_clear_cache() {
  new_e2e_scenario buildpack-clear-cache
  prepare_etc
  printf '%s\n' "${REG_HOST}/drycc/e2e-builder:1" > "$E2E_ETC/buildpacks"
  echo "e2e buildpack app" > "$E2E_WS/app.txt"
  touch "$E2E_WS/.clear-cache"
  # DRYCC_DEBUG=1 makes the build script append --verbose to the pack
  # command; real pack never echoes its argv, but at debug level it logs
  # "Build cache '<volume>' cleared" (validated against pack 0.40.10).
  run_imagebuilder \
    "DRYCC_STACK=buildpack" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app-pack-cc:${VERSION}" \
    "DRYCC_DEBUG=1"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_contains "is trusted" "$E2E_OUT" "clear-cache retains trusted creator"
  assert_not_contains "pack.local/lifecycle/" "$E2E_OUT" \
    "clear-cache does not create a separate lifecycle image"
  if ! grep -qE "Build cache .+ cleared" "$E2E_OUT"; then
    printf 'assert FAILED: no "Build cache ... cleared" line in %s\n' "$E2E_OUT" >&2
    return 1
  fi
  assert_manifest "$REG_HOST" drycc/e2e-app-pack-cc "$VERSION"
}

scenario_runsc_container_sandbox() {
  new_e2e_scenario runsc-container-sandbox
  prepare_etc
  # RUN steps must execute inside gVisor: /proc/version reports the Sentry
  # kernel, and a file written in one step must survive into the next (the
  # overlay2=none workaround keeps buildah layer commits intact).
  cat > "$E2E_WS/Dockerfile" <<EOF
FROM ${REG_HOST}/library/busybox:latest
RUN cat /proc/version
RUN echo cross-step-persistence > /probe.txt
RUN dd if=/dev/zero of=/payload.bin bs=65536 count=1
RUN cat /probe.txt
EOF
  run_imagebuilder \
    "DRYCC_STACK=container" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-runsc:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_contains "gvisor" "$E2E_OUT" "RUN steps execute inside the gVisor sandbox"
  assert_contains "cross-step-persistence" "$E2E_OUT" "layer commits survive across RUN steps"
  assert_manifest "$REG_HOST" drycc/e2e-runsc "$VERSION"
  assert_fresh_image_content "${REG_HOST}/drycc/e2e-runsc:${VERSION}"
}

scenario_runsc_buildpack_sandbox() {
  new_e2e_scenario runsc-buildpack-sandbox
  prepare_etc
  printf '%s\n' "${REG_HOST}/drycc/e2e-builder:1" > "$E2E_ETC/buildpacks"
  echo "e2e buildpack app" > "$E2E_WS/app.txt"
  # pack's phase containers go through the same podman runtime, so a working
  # buildpack build under the runsc image proves the phases are sandboxed.
  run_imagebuilder \
    "DRYCC_STACK=buildpack" \
    "DRYCC_REGISTRY_LOCATION=off-cluster" \
    "DRYCC_REGISTRY_HOST=${REG_HOST}" \
    "DRYCC_REGISTRY_USERNAME=e2e-user" \
    "DRYCC_REGISTRY_PASSWORD=e2e-pass" \
    "IMAGE_NAME=${REG_HOST}/drycc/e2e-app-pack-runsc:${VERSION}"
  assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  assert_contains "e2e noop buildpack ran" "$E2E_OUT" "buildpack build phase ran"
  # Runtime evidence: the build phase's /proc/version must be the Sentry
  # kernel, which distinguishes this from a plain crun run.
  if ! grep -qE 'e2e-buildpack-kernel:.*gvisor' "$E2E_OUT"; then
    printf 'assert FAILED: buildpack build phase did not run under gVisor\n' >&2
    return 1
  fi
  assert_manifest "$REG_HOST" drycc/e2e-app-pack-runsc "$VERSION"
}

# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

cleanup() {
  local status=$?
  stop_gateway
  stop_s3_fixture
  stop_bearer_registry
  stop_oncluster_registry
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
  # Guard the dash-to-underscore name mapping (CI-694/695 bit twice):
  # `scenario_${name//-/_}` must resolve to a defined function, and the
  # scenario must call new_e2e_scenario with the EXACT same name so
  # $E2E_TMP/<name>/run.out matches the failure-reporting path.
  if ! declare -f "scenario_${name//-/_}" > /dev/null; then
    printf 'FAIL %s: no function scenario_%s (name/spacing mismatch?)\n' \
      "$name" "${name//-/_}" >&2
    FAILED=$((FAILED + 1))
    return 0
  fi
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
  # print the container output NOW: the retry's new_e2e_scenario wipes the
  # scenario directory (rm -rf), so waiting would lose this evidence.
  # Use the deterministic path — E2E_OUT is set inside the scenario subshell
  # and is NOT visible to the parent (nounset would abort the whole suite;
  # this was CI pipeline 693's "E2E_OUT: unbound variable").
  if [ -f "$E2E_TMP/${name}/run.out" ]; then
    printf '=== %s run.out (first attempt) ===\n' "$name" >&2
    tail -n 40 "$E2E_TMP/${name}/run.out" >&2
  fi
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
  if [ -f "$E2E_TMP/${name}/run.out" ]; then
    printf '=== %s run.out (retry) ===\n' "$name" >&2
    tail -n 40 "$E2E_TMP/${name}/run.out" >&2
  fi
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

# run_self_check: proves the failure-reporting path works without crashing.
# Regression guard for the CI-693 bug: run_scenario's failure path read
# E2E_OUT (set only inside the scenario subshell) and nounset aborted the
# whole suite, hiding the actual container error.
run_self_check() {
  local rc=0 name fn
  # every registered scenario must resolve to a defined function whose
  # internal new_e2e_scenario call matches the registered name (CI-694: a
  # name-mapping mismatch reported exit 127; CI-695: a stale internal name
  # misdirected run.out so the failure output was never printed)
  for name in "${CORE_SCENARIOS[@]}" "${EXTENDED_SCENARIOS[@]}"; do
    fn="scenario_${name//-/_}"
    if ! declare -f "$fn" > /dev/null; then
      fail "self-check: scenario $name has no function $fn"
    fi
    if ! declare -f "$fn" | grep -Fq "new_e2e_scenario $name"; then
      fail "self-check: $fn does not call 'new_e2e_scenario $name' (run.out path mismatch)"
    fi
  done
  FAILED=0
  scenario_selfcheck_simfail() {
    new_e2e_scenario selfcheck-simfail
    E2E_RC=1
    printf 'simulated inner container output\n' > "$E2E_OUT"
    assert_eq 0 "$E2E_RC" "imagebuilder exit code"
  }
  unset E2E_OUT || true
  set +e
  (
    set -Eeuo pipefail
    run_scenario selfcheck-simfail
  ) > "$E2E_TMP/self-check.out" 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne 0 ] || ! grep -Fq "simulated inner container output" "$E2E_TMP/self-check.out"; then
    cat "$E2E_TMP/self-check.out" >&2
    fail "self-check: the failure path must survive and print the container output (exit $rc)"
  fi
  log "self-check PASS: failure path survives and prints the container output"
}

main() {
  local scenarios=("${CORE_SCENARIOS[@]}")
  if [ "$PROFILE" = "extended" ]; then
    scenarios=("${CORE_SCENARIOS[@]}" "${EXTENDED_SCENARIOS[@]}")
  fi

  local only_arg=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --list)
        printf '%s\n' "${scenarios[@]}"
        return 0
        ;;
      --only)
        [ "$#" -ge 2 ] || fail "--only requires a scenario name"
        scenarios=("$2")
        only_arg=1
        shift
        ;;
      --self-check)
        run_self_check
        return $?
        ;;
      *)
        fail "unknown option: $1"
        ;;
    esac
    shift
  done

  # E2E_ONLY (env) selects a single scenario; an explicit --only argument wins.
  if [ -n "$E2E_ONLY" ] && [ "$only_arg" -eq 0 ]; then
    scenarios=("$E2E_ONLY")
  fi

  log "profile=$PROFILE scenarios: ${scenarios[*]}"
  check_rootful
  build_image
  # The production image no longer changes root mount propagation. A simple
  # privileged container probe retains the rootful runner capability check.
  podman run --rm --privileged --entrypoint /bin/true "$IMAGE" \
    || fail "privileged containers cannot run on this agent (rootful? cgroup v2?)"
  log "rootful capability check passed"
  start_local_registry
  case " ${scenarios[*]} " in
    *" container-build-oncluster "* | *" gateway-oncluster-wrong-ca "*)
      start_oncluster_registry
      ;;
  esac
  case " ${scenarios[*]} " in
    *" container-build-bearer "* | *" gateway-path-scope "*)
      start_bearer_registry
      ;;
  esac
  start_s3_fixture
  # buildpack scenarios need the minimal CNB builder fixture
  case " ${scenarios[*]} " in
    *" buildpack-"* | *" runsc-buildpack-sandbox "*)
      make_builder
      ;;
  esac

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
