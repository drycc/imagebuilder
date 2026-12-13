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
#   DEV_REGISTRY      build registry injected by Woodpecker (required; the
#                     expected platform builder derives from it)
#   CODENAME          base image codename injected by Woodpecker (required)
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"

# CODENAME and DEV_REGISTRY are injected by Woodpecker from secrets and
# passed into the test container by `make test-functional`. They select the
# base image the test image is built from and the platform builder baked
# into /etc/imagebuilder/buildpacks, so the expected builder reference below
# derives from them. A default here would silently assert against a builder
# that was never built.
: "${DEV_REGISTRY:?DEV_REGISTRY must be set by Woodpecker; no default is allowed}"
: "${CODENAME:?CODENAME must be set by Woodpecker; no default is allowed}"

# The platform builder baked into /etc/imagebuilder/buildpacks by
# rootfs/Dockerfile.test at image build time.
PLATFORM_BUILDER="${DEV_REGISTRY}/drycc/buildpacks:${CODENAME}"
PLATFORM_LIFECYCLE="${DEV_REGISTRY}/drycc/lifecycle:${CODENAME}"

# Activate installed stacks (jq/yq/gosu) exactly as the production entrypoint
# does; a no-op outside the container. Redirected: some stack profile.d
# scripts emit blank lines that would pollute --list output.
if [ -f /usr/bin/init-stack ]; then
  # shellcheck source=/dev/null disable=SC2030,SC2031
  source /usr/bin/init-stack > /dev/null
fi

SCENARIOS=(
  prebuild-drops-privileges
  prebuild-image-default
  prebuild-no-rshared
  prebuild-requires-drycc-uid
  build-container-default
  build-only-external-gateway
  build-container-oci-isolation
  build-container-failure
  build-container-skip-existing
  podman-service-wait
  registries-config
  podman-runtime-config
  podman-runtime-config-indented
  exit-trap-cleanup
  build-container-buildarg
  build-container-multiptype
  build-container-dockerfile-key
  build-container-dockerfile-injection-rejected
  get-object-success
  get-object-waits-for-storage
  fetch-source-extract-cleanup
  build-only-rejects-source-input
  registry-oncluster-tls
  registry-oncluster-no-http-fallback
  registry-gateway-bearer
  registry-foreground-pid1
  registry-loopback-required
  build-gateway-required
  caddy-start-failure
  debug-log-level
  pack-builder-config
  buildpack-custom-builder
  buildpack-custom-builder-schema-v2
  buildpack-builder-injection-rejected
  buildpack-command
  buildpack-project-buildpacks-rejected
  buildpack-clear-cache
  buildpack-verbose
  buildpack-failure
)

scenario_prebuild_drops_privileges() {
  new_scenario_env prebuild-drops-privileges
  run_prebuild id
  assert_eq 0 "$BUILD_RC" "prebuild exit code"
  assert_contains "uid=${DRYCC_UID}" "$E2E_TMP/$SCEN.out" "gosu dropped to uid ${DRYCC_UID}"
  assert_contains "gid=${DRYCC_GID}" "$E2E_TMP/$SCEN.out" "gosu dropped to gid ${DRYCC_GID}"
}

scenario_prebuild_image_default() {
  # Builder-created Jobs never set DRYCC_UID/DRYCC_GID; the image must bake
  # them as ENV so prebuild still drops privileges. Unlike run_prebuild, this
  # subshell deliberately does NOT export them, so the only possible source
  # is the container's initial environment (Dockerfile ENV).
  new_scenario_env prebuild-image-default
  local out="$E2E_TMP/$SCEN.out"
  BUILD_RC=0
  set +e
  (
    cd "$WORKSPACE"
    exec /imagebuilder/prebuild id
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
  assert_eq 0 "$BUILD_RC" "prebuild exit code with only image-provided defaults"
  assert_contains "uid=1001" "$out" "gosu dropped to the image default uid"
  assert_contains "gid=1001" "$out" "gosu dropped to the image default gid"
}

scenario_prebuild_no_rshared() {
  new_scenario_env prebuild-no-rshared
  install_doubles
  run_prebuild true
  assert_eq 0 "$BUILD_RC" "prebuild succeeds without mount capability"
  assert_call_not_contains mount "--make-rshared /" "root mount propagation is never changed"
}

scenario_prebuild_requires_drycc_uid() {
  # The env guards fire before the mount, so this scenario needs no
  # privilege and never SKIPs. bash aborts at the FIRST failing guard, so
  # each guard is exercised with the other variable set.
  new_scenario_env prebuild-requires-drycc-uid
  local out="$E2E_TMP/$SCEN.out"
  BUILD_RC=0
  set +e
  (
    cd "$WORKSPACE"
    exec env -u DRYCC_UID DRYCC_GID=1001 /imagebuilder/prebuild true
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
  assert_not_zero "$BUILD_RC" "missing DRYCC_UID must fail prebuild"
  assert_contains "DRYCC_UID env required" "$out" "explicit error message"

  local out2="$E2E_TMP/${SCEN}-gid.out"
  BUILD_RC=0
  set +e
  (
    cd "$WORKSPACE"
    exec env -u DRYCC_GID DRYCC_UID=1001 /imagebuilder/prebuild true
  ) > "$out2" 2>&1
  BUILD_RC=$?
  set -e
  assert_not_zero "$BUILD_RC" "missing DRYCC_GID must fail prebuild"
  assert_contains "DRYCC_GID env required" "$out2" "explicit error message"
}

scenario_build_container_default() {
  new_scenario_env build-container-default
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  # SELF_CHECK_BREAK flips this expectation so the self-check can prove the
  # suite actually fails on a broken assertion (Task 6).
  assert_eq "${SELF_CHECK_BREAK:-0}" "$BUILD_RC" "build exit code"
  assert_call_order podman "version" "system service" "login" "build" "push"
  assert_call_contains podman \
    "login --username job-deadbeefcafe1234 --password cmFuZG9tLXNlY3JldC1wYXNz 127.0.0.1:5555 --tls-verify=false" \
    "off-cluster login"
  assert_call_contains podman \
    "build . -f Dockerfile --tag 127.0.0.1:5555/drycc/testapp:git-abc123 --network host" \
    "default container build"
  assert_call_contains podman \
    "push 127.0.0.1:5555/drycc/testapp:git-abc123 --tls-verify=false" \
    "push after build"
  assert_contains "podman version 99.0" "$E2E_TMP/$SCEN.out" "reexec retry visible"
  assert_not_contains "failed" "$E2E_TMP/$SCEN.out" "no failure text"
}

scenario_build_only_external_gateway() {
  new_scenario_env build-only-external-gateway
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build \
    "GATEWAY_HOST=127.0.0.1:5556" \
    "GATEWAY_USER=external-user" \
    "GATEWAY_PASS=external-pass"
  assert_eq 0 "$BUILD_RC" "build needs no long-lived registry or storage secret"
  assert_call_contains podman \
    "login --username external-user --password external-pass 127.0.0.1:5556 --tls-verify=false" \
    "builder-provided gateway credential and endpoint are consumed unchanged"
  assert_call_contains podman \
    "push 127.0.0.1:5556/drycc/testapp:git-abc123 --tls-verify=false" \
    "off-cluster image is rewritten onto the external gateway"
  assert_call_not_contains caddy "run " "build-only role never starts Caddy"
}

scenario_build_container_oci_isolation() {
  new_scenario_env build-container-oci-isolation
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  # Every RUN step must go through the OCI runtime (runsc), not buildah's
  # default chroot isolation, so untrusted code lands in the sandbox.
  assert_call_contains podman "--isolation=oci" "RUN steps go through the OCI runtime"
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
  echo "sha256-abc" > "$STATE/images/127.0.0.1_5555_drycc_testapp_git-abc123"
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains podman "login --username job-deadbeefcafe1234" "login still happens"
  assert_call_contains podman "images -q 127.0.0.1:5555/drycc/testapp:git-abc123" \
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

scenario_podman_runtime_config() {
  new_scenario_env podman-runtime-config
  # Production-like stack config: rewriting the runtime must keep conmon_path
  # and the other stack settings, and leave crun unselected.
  printf '[engine]\nruntime="/opt/drycc/podman/bin/crun"\nconmon_path=["/opt/drycc/podman/libexec/podman/conmon"]\n' \
    > /opt/drycc/podman/etc/containers/containers.conf
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  local conf="$SCEN_HOME/.config/containers/containers.conf"
  assert_contains 'runtime = "/usr/local/bin/runsc-wrapper"' "$conf" "runtime pinned to gVisor wrapper"
  assert_contains 'conmon_path' "$conf" "stack conmon_path preserved"
  assert_not_contains 'podman/bin/crun' "$conf" "crun not left selected"
  rm -f /opt/drycc/podman/etc/containers/containers.conf
}

scenario_podman_runtime_config_indented() {
  new_scenario_env podman-runtime-config-indented
  # A leading-whitespace runtime key must still be rewritten; a naive
  # '^runtime' sed would miss it and silently leave crun selected (fail-open).
  printf '[engine]\n  runtime="/opt/drycc/podman/bin/crun"\n' \
    > /opt/drycc/podman/etc/containers/containers.conf
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_contains 'runtime = "/usr/local/bin/runsc-wrapper"' \
    "$SCEN_HOME/.config/containers/containers.conf" "indented runtime key pinned"
  assert_not_contains 'podman/bin/crun' \
    "$SCEN_HOME/.config/containers/containers.conf" "crun not left selected"
  rm -f /opt/drycc/podman/etc/containers/containers.conf
}

scenario_exit_trap_cleanup() {
  new_scenario_env exit-trap-cleanup
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "successful build exit code"
  assert_call_not_contains pkill "caddy" "build-only role never kills the external gateway"
  assert_call_contains pkill "podman" "exit trap stops its own podman service"

  new_scenario_env exit-trap-cleanup
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  echo 1 > "$STATE/rc-podman-build"
  run_build
  assert_not_zero "$BUILD_RC" "failing build exit code"
  assert_call_not_contains pkill "caddy" "failed builds leave the external gateway alone"
  assert_call_contains pkill "podman" "exit trap still stops podman on failure"
}

scenario_build_container_buildarg() {
  new_scenario_env build-container-buildarg
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-buildarg"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains podman \
    "build . -f Dockerfile --tag 127.0.0.1:5555/drycc/testapp:git-abc123 --network host --build-arg FOO=bar --build-arg BAZ=qux" \
    "build args from .build-arg appended in file order"
}

scenario_build_container_multiptype() {
  new_scenario_env build-container-multiptype
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-multiptype"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains podman \
    "build . -f dockerfiles/web/Dockerfile --tag 127.0.0.1:5555/drycc/testapp:git-abc123 --network host --build-arg PTYPE_ARG=1" \
    "web ptype build with its build args"
  assert_call_contains podman \
    "build . -f dockerfiles/worker/Dockerfile --tag 127.0.0.1:5555/drycc/testapp:git-abc123-worker --network host" \
    "worker ptype build"
  assert_call_count podman "build ." 2 "exactly two ptype builds"
  assert_contains "PTYPE_ARG=1" /home/drycc/.config/build-arg-web "ptype build-arg file"
}

scenario_build_container_dockerfile_key() {
  new_scenario_env build-container-dockerfile-key
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-dockerfile-key"
  install_doubles
  run_build
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains podman \
    "build . -f dockerfiles/custom/Dockerfile --tag 127.0.0.1:5555/drycc/testapp:git-abc123 --network host" \
    "build.docker key selects the dockerfile"
}

scenario_get_object_success() {
  new_scenario_env get-object-success
  install_doubles
  run_get_object
  assert_eq 0 "$BUILD_RC" "get_object exit code"
  assert_call_contains rclone "config create storage s3 provider=Other" \
    "rclone config from DRYCC_STORAGE_* env"
  assert_call_contains rclone "access_key_id=key" "access key"
  assert_call_contains rclone "secret_access_key=secret" "secret key"
  assert_call_contains rclone "endpoint=http://s3.example.com" "endpoint"
  assert_call_contains rclone "force_path_style=true" "path style"
  assert_call_contains rclone "copyto storage:bucket/apps/app.tgz /tmp/custom-source.tgz" \
    "caller-selected destination is honored"
  assert_file_absent "$SCEN_HOME/.config/rclone/rclone.conf" \
    "storage configuration is removed after the transfer"
  assert_not_contains "waiting for object storage" "$E2E_TMP/$SCEN.out" "no retry needed"
}

scenario_get_object_waits_for_storage() {
  new_scenario_env get-object-waits-for-storage
  install_doubles
  echo 1 > "$STATE/rc-rclone-lsd"
  run_get_object
  assert_eq 0 "$BUILD_RC" "get_object exit code"
  assert_contains "waiting for object storage to become ready..." "$E2E_TMP/$SCEN.out" \
    "retry message"
  assert_call_contains sleep "9s" "storage wait sleeps 9s"
  assert_call_contains rclone "copyto storage:bucket/apps/app.tgz" "copy still runs after retry"
}

scenario_fetch_source_extract_cleanup() {
  new_scenario_env fetch-source-extract-cleanup
  install_doubles
  local tgz archive
  tgz=$(pack_fixture_tgz "$SCRIPT_DIR/fixtures/apps/tarball-src")
  run_fetch_source "RCLONE_FIXTURE_TGZ=$tgz"
  assert_eq 0 "$BUILD_RC" "source-only role exit code"
  assert_file_exists /workspace/app-marker.txt "tar extracted into shared workspace"
  assert_file_exists /workspace/Dockerfile "extracted app has a Dockerfile"
  archive=$(cat "$STATE/copy-destination")
  assert_file_absent "$archive" "private source archive is removed"
  assert_file_absent "$SCEN_HOME/.config/rclone/rclone.conf" \
    "source role leaves no storage configuration"
  assert_call_not_contains caddy "run " "source role never starts Caddy"
}

scenario_build_only_rejects_source_input() {
  new_scenario_env build-only-rejects-source-input
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  install_doubles
  local tgz
  tgz=$(pack_fixture_tgz "$SCRIPT_DIR/fixtures/apps/tarball-src")
  run_build \
    "TAR_PATH=apps/app.tgz" \
    "RCLONE_FIXTURE_TGZ=$tgz" \
    "DRYCC_STORAGE_ACCESSKEY=key" \
    "DRYCC_STORAGE_SECRETKEY=secret" \
    "DRYCC_STORAGE_ENDPOINT=http://s3.example.com" \
    "DRYCC_STORAGE_BUCKET=bucket"
  assert_not_zero "$BUILD_RC" "TAR_PATH belongs only to fetch-source"
  assert_contains "TAR_PATH is only valid for fetch-source" "$E2E_TMP/$SCEN.out" \
    "wrong role wiring fails explicitly"
  assert_call_not_contains rclone "copyto" "build-only role never downloads source"
  assert_call_not_contains caddy "run " "build-only role never starts Caddy"
  assert_call_not_contains podman "build ." "rejected source input cannot trigger a build"
}

scenario_registry_oncluster_tls() {
  new_scenario_env registry-oncluster-tls
  install_doubles
  mkdir -p "$STATE/probe"
  : > "$STATE/probe/require-ca"
  echo 401 > "$STATE/probe/https-code"
  cat > "$STATE/probe/auth-header" <<'EOF'
WWW-Authenticate: Basic realm="basic-realm"
EOF
  run_registry \
    "DRYCC_REGISTRY_LOCATION=on-cluster" \
    "DRYCC_REGISTRY_HOST=drycc-registry:5000" \
    "IMAGE_NAME=127.0.0.1:5555/drycc/testapp:git-abc123"
  assert_eq 0 "$BUILD_RC" "gateway rendered with certificate-verified HTTPS"
  assert_call_contains curl "--cacert /etc/imagebuilder/tls/ca.crt" \
    "upstream probe authenticates the mounted public CA"
  assert_call_contains curl "https://drycc-registry:5000/v2/" "exact on-cluster upstream"
  assert_call_not_contains curl "http://drycc-registry:5000/v2/" "no plaintext upstream probe"
  assert_contains "reverse_proxy https://drycc-registry:5000" "$STATE/Caddyfile" \
    "Caddy uses the exact HTTPS upstream"
  assert_contains "tls_trust_pool file /etc/imagebuilder/tls/ca.crt" "$STATE/Caddyfile" \
    "Caddy authenticates the registry certificate"
  assert_contains "admin off" "$STATE/Caddyfile" "admin API remains disabled"
  assert_contains "builder-user" "$STATE/Caddyfile" "builder-provided gateway user is used"
  assert_contains "path /v2/ /v2/drycc/testapp/*" "$STATE/Caddyfile" \
    "reads are limited to the API ping and current app repository"
  assert_contains "method GET HEAD OPTIONS" "$STATE/Caddyfile" "read methods are explicit"
  assert_contains "path /v2/drycc/testapp/*" "$STATE/Caddyfile" "writes use the same repository scope"
  assert_contains "respond 403" "$STATE/Caddyfile" "catalog, traversal and cross-repository requests deny by default"
  assert_contains 'header_up Authorization "Basic {env.GATEWAY_AUTH}"' "$STATE/Caddyfile" \
    "real Basic credential reaches Caddy through its private environment"
  assert_not_contains "Basic ZTJlLXVzZXI6ZTJlLXBhc3M=" "$STATE/Caddyfile" \
    "real credential never lands in the Caddyfile"
}

scenario_registry_oncluster_no_http_fallback() {
  new_scenario_env registry-oncluster-no-http-fallback
  install_doubles
  mkdir -p "$STATE/probe"
  : > "$STATE/probe/require-ca"
  echo 000 > "$STATE/probe/https-code"
  echo 200 > "$STATE/probe/http-code"
  run_registry_sync \
    "DRYCC_REGISTRY_LOCATION=on-cluster" \
    "DRYCC_REGISTRY_HOST=drycc-registry:5000" \
    "IMAGE_NAME=127.0.0.1:5555/drycc/testapp:git-abc123"
  assert_not_zero "$BUILD_RC" "failed certificate-verified HTTPS fails the gateway"
  assert_call_not_contains curl "http://drycc-registry:5000/v2/" \
    "plaintext HTTP is never attempted as a fallback"
  assert_call_not_contains caddy "run " "untrusted upstream cannot start the gateway"
}

scenario_registry_gateway_bearer() {
  new_scenario_env registry-gateway-bearer
  install_doubles
  # The off-cluster HTTP Bearer fixture keeps its existing scheme fallback and
  # token rewriting behavior; mandatory CA-verified HTTPS is on-cluster only.
  mkdir -p "$STATE/probe"
  cat > "$STATE/probe/auth-header" <<'EOF'
Www-Authenticate: Bearer realm="https://registry.example.com:5000/service/token",service="token-service"
EOF
  run_registry \
    "DRYCC_REGISTRY_HOST=registry.example.com:5000" \
    "IMAGE_NAME=registry.example.com:5000/drycc/testapp:git-abc123"
  assert_eq 0 "$BUILD_RC" "Bearer gateway rendered"

  # The token-exchange handle must be ordered BEFORE the write deny-all, or
  # token requests are answered with 403 (this ordering was a real bug).
  local caddy="$STATE/Caddyfile"
  assert_contains "handle @token" "$caddy" "token exchange handle rendered"
  assert_contains "reverse_proxy https://registry.example.com:5000" "$caddy" \
    "bearer upstream uses https"
  assert_contains "scope=repository:drycc/testapp:pull,push" "$STATE/gateway-env.log" \
    "token query forces the app repository scope"
  assert_contains "GATEWAY_CHALLENGE=Bearer realm=\"http://127.0.0.1:5555/service/token\"" \
    "$STATE/gateway-env.log" "challenge points the client back at the gateway"
  assert_contains "GATEWAY_AUTH=ZTJlLXVzZXI6ZTJlLXBhc3M=" "$STATE/gateway-env.log" \
    "real credential exported to the gateway only"
  assert_contains 'header_up Authorization "Basic {env.GATEWAY_AUTH}"' "$STATE/Caddyfile" \
    "token exchange injects the real credential upstream (fully quoted)"
  assert_not_contains "Basic ZTJlLXVzZXI6ZTJlLXBhc3M=" "$caddy" \
    "real credential never lands in the Caddyfile"
  local token_line deny_line
  token_line=$(grep -n "handle @token" "$caddy" | head -n1 | cut -d: -f1)
  deny_line=$(grep -n "handle @other_write" "$caddy" | head -n1 | cut -d: -f1)
  if [ -z "$token_line" ] || [ -z "$deny_line" ] || [ "$token_line" -ge "$deny_line" ]; then
    printf 'assert FAILED [%s]: token handle (line %s) must precede the deny-all (line %s) in %s\n' \
      "token exchange ordered before the write deny-all" "$token_line" "$deny_line" "$caddy" >&2
    return 1
  fi
}

scenario_registry_foreground_pid1() {
  new_scenario_env registry-foreground-pid1
  install_doubles
  run_registry
  assert_eq 0 "$BUILD_RC" "foreground gateway configuration started"
  local registry_pid caddy_pid
  registry_pid=$(cat "$STATE/registry.pid")
  caddy_pid=$(cat "$STATE/caddy.pid")
  assert_eq "$registry_pid" "$caddy_pid" "registry execs Caddy without a wrapper/background child"
  assert_not_contains "GATEWAY_HOST=" "$E2E_TMP/$SCEN.out" \
    "foreground role emits no shell assignments or credentials"
  assert_contains "http://127.0.0.1:5555" "$STATE/Caddyfile" \
    "builder-provided loopback endpoint is bound"
}

scenario_registry_loopback_required() {
  new_scenario_env registry-loopback-required
  install_doubles
  run_registry_sync "GATEWAY_HOST=0.0.0.0:5555"
  assert_not_zero "$BUILD_RC" "non-loopback gateway listener is rejected"
  assert_contains "GATEWAY_HOST must use 127.0.0.1" "$E2E_TMP/$SCEN.out" \
    "listener validation explains the isolation boundary"
  assert_call_not_contains caddy "run " "invalid listener cannot start Caddy"
}

scenario_build_gateway_required() {
  local var
  for var in GATEWAY_HOST GATEWAY_USER GATEWAY_PASS; do
    new_scenario_env "build-gateway-required-$var"
    copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
    install_doubles
    run_build "$var="
    assert_not_zero "$BUILD_RC" "missing $var fails build-only mode"
    assert_contains "$var env required" "$E2E_TMP/$SCEN.out" "explicit $var error"
    assert_call_not_contains podman "login " "no login without $var"
    assert_call_not_contains caddy "run " "missing $var never starts an internal gateway"
  done
}

scenario_caddy_start_failure() {
  new_scenario_env caddy-start-failure
  install_doubles
  echo 1 > "$STATE/rc-caddy"
  run_registry_sync
  assert_eq 1 "$BUILD_RC" "foreground gateway propagates Caddy startup failure"
  assert_call_contains caddy "run --config" "Caddy startup was attempted"
  assert_call_not_contains podman "login " "gateway role never invokes a build client"
}

scenario_debug_log_level() {
  # LOG_LEVEL=debug keeps the foreground Caddy output visible; quiet mode
  # discards it without passing redirection tokens as Caddy arguments.
  local round mode
  for round in 1 2 3; do
    for mode in debug quiet; do
      new_scenario_env "debug-log-level-$mode-$round"
      install_doubles
      echo 1 > "$STATE/rc-caddy"
      local overrides=()
      if [ "$mode" = "debug" ]; then
        overrides+=("LOG_LEVEL=debug")
      fi
      run_registry_sync "${overrides[@]}"
      assert_eq 1 "$BUILD_RC" "gateway exit code ($mode round $round)"
      if [ "$mode" = "debug" ]; then
        assert_contains "caddy double listening" "$E2E_TMP/$SCEN.out" \
          "caddy output visible in debug mode (round $round)"
      else
        assert_not_contains "caddy double listening" "$E2E_TMP/$SCEN.out" \
          "caddy output suppressed in quiet mode (round $round)"
      fi
      assert_call_not_contains caddy "/dev/null" \
        "redirect must not leak into caddy argv (round $round)"
    done
  done
}

scenario_pack_builder_config() {
  new_scenario_env pack-builder-config
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code (default builder)"
  assert_call_contains pack \
    "build 127.0.0.1:5555/drycc/testapp:git-abc123 --builder ${PLATFORM_BUILDER} --trust-builder" \
    "default builder uses its embedded lifecycle through trusted creator"
  assert_call_not_contains pack "--lifecycle-image" \
    "default builder does not fetch a separate lifecycle"

  new_scenario_env pack-builder-config
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  echo "docker.io/heroku/builder:24" > /workspace/.pack-builder
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "workspace .pack-builder is ignored"
  assert_call_contains pack \
    "--builder ${PLATFORM_BUILDER} --trust-builder" \
    "workspace file does not replace the platform builder"
  assert_call_not_contains pack "docker.io/heroku/builder:24" \
    "workspace custom builder is never read"
}

scenario_buildpack_custom_builder() {
  new_scenario_env buildpack-custom-builder
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  cat > /workspace/project.toml <<'EOF'
[build]
builder = "docker.io/heroku/builder:24"
EOF
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code (custom builder)"
  assert_call_contains pack \
    "--builder docker.io/heroku/builder:24 --lifecycle-image ${PLATFORM_LIFECYCLE}" \
    "custom builder runs the untrusted flow with the platform lifecycle"
  assert_call_not_contains pack "--trust-builder" \
    "custom builder is not trusted"
}

scenario_buildpack_custom_builder_schema_v2() {
  # Schema 0.2/0.3 live in the io.buildpacks namespace; the builder field must
  # be recognized there too, not only under [build] (schema 0.1).
  new_scenario_env buildpack-custom-builder-schema-v2
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  cat > /workspace/project.toml <<'EOF'
[_]
schema-version = "0.2"

[io.buildpacks]
builder = "docker.io/heroku/builder:24"
EOF
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code (schema 0.2 builder)"
  assert_call_contains pack \
    "--builder docker.io/heroku/builder:24 --lifecycle-image ${PLATFORM_LIFECYCLE}" \
    "schema 0.2 builder runs the untrusted flow"
  assert_call_not_contains pack "--trust-builder" "schema 0.2 builder is not trusted"

  new_scenario_env buildpack-custom-builder-schema-v2
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  cat > /workspace/project.toml <<'EOF'
[_]
schema-version = "0.3"

[io.buildpacks]
builder = "docker.io/heroku/builder:24"
EOF
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code (schema 0.3 builder)"
  assert_call_contains pack \
    "--builder docker.io/heroku/builder:24 --lifecycle-image ${PLATFORM_LIFECYCLE}" \
    "schema 0.3 builder runs the untrusted flow"
  assert_call_not_contains pack "--trust-builder" "schema 0.3 builder is not trusted"
}

scenario_buildpack_builder_injection_rejected() {
  new_scenario_env buildpack-builder-injection
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  cat > /workspace/project.toml <<'EOF'
[build]
builder = "example.com/evil/builder:1 --trust-builder --volume /home/drycc:/host"
EOF
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_not_zero "$BUILD_RC" "descriptor builder with injected flags is rejected"
  assert_contains "invalid builder reference" "$E2E_TMP/$SCEN.out"     "builder validation rejects the descriptor"
  assert_call_not_contains pack "build " "pack is never invoked"
}

scenario_build_container_dockerfile_injection_rejected() {
  new_scenario_env build-container-dockerfile-injection
  copy_fixture "$SCRIPT_DIR/fixtures/apps/container-default"
  mkdir -p /workspace/.drycc
  cat > /workspace/.drycc/web.yaml <<'EOF'
ptype: web
build:
  docker: "Dockerfile --volume /home/drycc:/host"
EOF
  install_doubles
  run_build
  assert_not_zero "$BUILD_RC" "injected dockerfile path is rejected"
  assert_contains "invalid Dockerfile path" "$E2E_TMP/$SCEN.out"     "dockerfile validation rejects the descriptor"
  assert_call_not_contains podman "build " "podman build is never invoked"
}

scenario_buildpack_command() {
  new_scenario_env buildpack-command
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains pack \
    "build 127.0.0.1:5555/drycc/testapp:git-abc123 --builder ${PLATFORM_BUILDER} --trust-builder --env DRYCC_APP=testapp --docker-host unix:///run/podman/podman.sock --previous-image 127.0.0.1:5555/drycc/testapp:latest --publish --cache-image 127.0.0.1:5555/drycc/testapp:cache --tag 127.0.0.1:5555/drycc/testapp:latest --default-process web --env-file /home/drycc/.config/build-arg --network host" \
    "full pack invocation line"
  assert_contains "PACK_VOLUME_KEY=testapp" "$STATE/calls-pack.log.detail" \
    "PACK_VOLUME_KEY exported for the pack volume"
  assert_contains "DOCKER_HOST=unix:///run/podman/podman.sock" "$STATE/calls-pack.log.detail" \
    "DOCKER_HOST derived from podman info"
  assert_contains "FOO=bar" "$STATE/calls-pack.log.detail" "env-file carries .build-arg"
}

scenario_buildpack_project_buildpacks_rejected() {
  new_scenario_env buildpack-project-buildpacks-rejected
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  cat > /workspace/project.toml <<'EOF'
[build]
[[build.buildpacks]]
uri = "example.com/untrusted/buildpack"
EOF
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_not_zero "$BUILD_RC" "project.toml external buildpack is rejected"
  assert_contains "external buildpacks in project.toml are not supported" \
    "$E2E_TMP/$SCEN.out" "external buildpack rejection explains the contract"
  [ ! -f "$STATE/calls-pack.log" ] || fail "pack must not run with external project buildpacks"

  new_scenario_env buildpack-project-buildpacks-rejected
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  printf '[build]\nbuildpacks = []\n' > /workspace/project.toml
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "an empty project buildpack list is allowed"
  assert_call_contains pack "--trust-builder" \
    "empty project buildpacks retain the trusted creator path"
}

scenario_buildpack_clear_cache() {
  new_scenario_env buildpack-clear-cache
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  touch /workspace/.clear-cache
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains pack " --network host --clear-cache" "clear-cache flag appended last"
}

scenario_buildpack_verbose() {
  new_scenario_env buildpack-verbose
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  install_doubles
  run_build "DRYCC_STACK=buildpack" "DRYCC_DEBUG=1"
  assert_eq 0 "$BUILD_RC" "build exit code"
  assert_call_contains pack " --network host --verbose" "verbose flag appended in debug mode"
  assert_call_not_contains pack " --clear-cache" "no clear-cache without the file"
}

scenario_buildpack_failure() {
  new_scenario_env buildpack-failure
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  install_doubles
  echo 1 > "$STATE/rc-pack"
  run_build "DRYCC_STACK=buildpack"
  assert_not_zero "$BUILD_RC" "pack failure propagates"

  new_scenario_env buildpack-failure
  copy_fixture "$SCRIPT_DIR/fixtures/apps/buildpack"
  install_doubles
  run_build "DRYCC_STACK=buildpack"
  assert_eq 0 "$BUILD_RC" "build exit code without forced failure"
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
    dump_scenario_artifacts "$name"
    FAILED=$((FAILED + 1))
  fi
  return 0
}

# dump_scenario_artifacts <name>: copy failure evidence into the repo-mounted
# _tests/.artifacts/<name>/ (gitignored) so debugging survives the container.
dump_scenario_artifacts() {
  local name=$1
  local dest="$SCRIPT_DIR/.artifacts/$name"
  rm -rf "$dest"
  mkdir -p "$dest"
  cp -a "$E2E_TMP/${name}.harness.out" "$dest/" 2> /dev/null || true
  cp -a "$E2E_TMP/${name}.out" "$dest/" 2> /dev/null || true
  cp -a "$E2E_TMP/${name}/state" "$dest/" 2> /dev/null || true
  find /workspace > "$dest/workspace-listing.txt" 2> /dev/null || true
  printf '\033[33mWARN: artifacts for %s saved under %s\033[0m\n' "$name" "$dest" >&2
}

run_suite() {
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

# run_self_check: prove the suite's assertions bite. Phase 1 runs the suite
# and requires green; phase 2 flips one expectation via SELF_CHECK_BREAK and
# requires the suite to go red. Each phase runs in a SUBSHELL so
# run_scenario's internal `set -e` restoration (which would otherwise leak
# into this function's set +e region and kill the script on phase 2's
# intentionally-red tail test) stays scoped.
run_self_check() {
  local phase1_rc=0 phase2_rc=0
  log "self-check phase 1: the suite must pass on its own"
  SKIPPED=0
  FAILED=0
  set +e
  (
    run_suite
  )
  phase1_rc=$?
  log "self-check phase 2: a broken assertion must fail the suite"
  SKIPPED=0
  FAILED=0
  SELF_CHECK_BREAK=1
  export SELF_CHECK_BREAK
  (
    run_suite
  )
  phase2_rc=$?
  unset SELF_CHECK_BREAK
  set -e
  if [ "$phase1_rc" -ne 0 ]; then
    fail "self-check phase 1: suite red on its own (exit $phase1_rc)"
  fi
  if [ "$phase2_rc" -eq 0 ]; then
    fail "self-check phase 2: suite stayed green with a broken assertion"
  fi
  log "self-check PASS: assertions bite (broken suite exit $phase2_rc)"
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
        run_self_check
        return $?
        ;;
      *)
        fail "unknown option: $1"
        ;;
    esac
    shift
  done

  run_suite
}

main "$@"
