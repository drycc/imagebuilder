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
# Scenario scripts run as uid 1001 and must be able to traverse into
# E2E_TMP and the per-scenario directories (mktemp creates them 0700).
chmod 0711 "$E2E_TMP"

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

# assert_call_count <cmd> <pattern> <expected> <label>: number of lines in
# the normalized call log that contain the pattern.
assert_call_count() {
  local cmd=$1 pattern=$2 expected=$3 label=$4
  local file="$STATE/calls-$cmd.log" actual
  actual=$(_normalize_calls "$file" 2> /dev/null | grep -Fc -- "$pattern" || true)
  if [ "$actual" != "$expected" ]; then
    printf 'assert_call_count FAILED [%s]: expected %s lines matching <%s>, got %s\n' \
      "$label" "$expected" "$pattern" "$actual" >&2
    return 1
  fi
}

assert_file_exists() {
  local file=$1 label=$2
  if [ ! -f "$file" ]; then
    printf 'assert_file_exists FAILED [%s]: %s does not exist\n' "$label" "$file" >&2
    return 1
  fi
}

assert_not_zero() {
  local value=$1 label=$2
  if [ "$value" = "0" ]; then
    printf 'assert_not_zero FAILED [%s]: value is 0\n' "$label" >&2
    return 1
  fi
}

assert_files_equal() {
  local a=$1 b=$2 label=$3
  if ! cmp -s "$a" "$b"; then
    printf 'assert_files_equal FAILED [%s]: %s differs from %s\n' "$label" "$a" "$b" >&2
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Doubles call-log assertions.
#
# Doubles write calls-<cmd>.log (one argv per line, space-joined). Lines from
# the podman double carry the fixed alias prefix
# `--log-level <lvl> --cgroup-manager=cgroupfs --events-backend=file`,
# which is stripped before matching.
# ---------------------------------------------------------------------------

_normalize_calls() {
  sed 's/^--log-level [a-z]* --cgroup-manager=[a-z]* --events-backend=[a-z]* //' "$1"
}

assert_call_contains() {
  local cmd=$1 pattern=$2 label=$3
  local file="$STATE/calls-$cmd.log"
  if [ ! -f "$file" ] || ! _normalize_calls "$file" | grep -Fq -- "$pattern"; then
    printf 'assert_call_contains FAILED [%s]: <%s> not found in %s\n' \
      "$label" "$pattern" "$file" >&2
    return 1
  fi
}

assert_call_not_contains() {
  local cmd=$1 pattern=$2 label=$3
  local file="$STATE/calls-$cmd.log"
  if [ -f "$file" ] && _normalize_calls "$file" | grep -Fq -- "$pattern"; then
    printf 'assert_call_not_contains FAILED [%s]: <%s> found in %s\n' \
      "$label" "$pattern" "$file" >&2
    return 1
  fi
}

# assert_call_order <cmd> <pattern...>: the first line matching each pattern
# must appear strictly after the previous pattern's first match.
assert_call_order() {
  local cmd=$1
  shift
  local file="$STATE/calls-$cmd.log" last=0 n pattern
  if [ ! -f "$file" ]; then
    printf 'assert_call_order FAILED: no log %s\n' "$file" >&2
    return 1
  fi
  for pattern in "$@"; do
    n=$(_normalize_calls "$file" | grep -Fn -- "$pattern" | head -n 1 | cut -d: -f 1)
    if [ -z "$n" ] || [ "$n" -le "$last" ]; then
      printf 'assert_call_order FAILED: <%s> missing or out of order in %s\n' \
        "$pattern" "$file" >&2
      return 1
    fi
    last=$n
  done
}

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
#
# SCEN_HOME is always /home/drycc: prebuild execs `gosu <uid>`, and gosu
# resets HOME to the target user's passwd home — the harness cannot point it
# elsewhere (this matches production, where the image bakes /home/drycc).
# Per-scenario isolation comes from cleaning the dotdirs instead.
new_scenario_env() {
  SCEN=$1
  local base="$E2E_TMP/$SCEN"
  rm -rf "$base"
  mkdir -p "$base/state"
  chmod 0755 "$base"
  chmod 0777 "$base/state"
  rm -rf /workspace
  mkdir -p /workspace
  rm -rf /home/drycc/.config /home/drycc/.docker
  chown "${DRYCC_UID}:${DRYCC_GID}" /home/drycc
  if [ -d /etc/imagebuilder.orig ]; then
    rm -rf /etc/imagebuilder
    cp -a /etc/imagebuilder.orig /etc/imagebuilder
  fi
  SCEN_HOME=/home/drycc
  STATE="$base/state"
  WORKSPACE=/workspace
  DOUBLES="$base/doubles"
  BUILD_RC=0
}

copy_fixture() {
  cp -a "$1/." /workspace/
}

# run_prebuild <command...>
#
# Invokes the real prebuild (as root; it drops privileges itself via gosu)
# with HOME pointed at the per-scenario home. Captures output and exit code.
run_prebuild() {
  local out="$E2E_TMP/${SCEN}.out"
  BUILD_RC=0
  set +e
  (
    cd "$WORKSPACE"
    export DRYCC_UID DRYCC_GID
    # HOME is not set here: prebuild execs gosu, which resets HOME to the
    # target user's passwd home (/home/drycc) regardless.
    /imagebuilder/prebuild "$@"
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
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

# ---------------------------------------------------------------------------
# Doubles protocol
#
# install_doubles writes command doubles into $DOUBLES (prepended to PATH by
# run_build). Doubles locate their state via $DOUBLES_STATE (=$STATE) and:
#   - append one space-joined argv line to $STATE/calls-<cmd>.log
#   - append one element per line to $STATE/calls-<cmd>.log.detail (debugging)
#   - exit with $STATE/rc-<cmd>-<sub> (then rc-<cmd>) content when present
#   - $STATE/proc-<name> presence makes `ps -C <name>` succeed
# ---------------------------------------------------------------------------

install_doubles() {
  mkdir -p "$DOUBLES"
  local podman_double="$DOUBLES/podman"
  cat > "$podman_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-podman.log"
printf '%s\n' "$@" >> "$state/calls-podman.log.detail"

rc_for() {
  if [ -f "$state/rc-podman-$1" ]; then cat "$state/rc-podman-$1"; return; fi
  if [ -f "$state/rc-podman" ]; then cat "$state/rc-podman"; return; fi
  echo 0
}

# The build script always invokes podman through an alias that prefixes the
# flags `--log-level <lvl> --cgroup-manager=cgroupfs --events-backend=file`
# (mixed space and equals forms, e.g. `--log-level error` but
# `--cgroup-manager=cgroupfs`); skip them to find the real subcommand.
# Direct calls without the prefix (variable-expansion invocations such as
# `$podman_build`) also work: the loop breaks immediately.
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    --log-level) i=$((i + 2)) ;;
    --log-level=*) i=$((i + 1)) ;;
    --cgroup-manager) i=$((i + 2)) ;;
    --cgroup-manager=*) i=$((i + 1)) ;;
    --events-backend) i=$((i + 2)) ;;
    --events-backend=*) i=$((i + 1)) ;;
    *) break ;;
  esac
done
sub=${args[$i]:-}

case "$sub" in
  version)
    count=0
    [ -f "$state/version-count" ] && count=$(cat "$state/version-count")
    count=$((count + 1))
    echo "$count" > "$state/version-count"
    if [ "$count" -eq 1 ]; then
      # build:97 reexec-fix path: the first call fails silently
      exit 1
    fi
    echo "podman version 99.0"
    ;;
  system)
    rc=$(rc_for service)
    if [ "$rc" != 0 ]; then exit "$rc"; fi
    : > "$state/proc-podman"
    ;;
  info)
    cat "$state/podman-socket" 2> /dev/null || echo "/run/podman/podman.sock"
    ;;
  login | build | push)
    exit "$(rc_for "$sub")"
    ;;
  images)
    name=${args[$((i + 2))]}
    safe=$(printf '%s' "$name" | tr '/:' '__')
    cat "$state/images/$safe" 2> /dev/null
    ;;
esac
exit 0
EOF
  chmod 0755 "$podman_double"

  local ps_double="$DOUBLES/ps"
  cat > "$ps_double" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-C" ] && [ -n "${DOUBLES_STATE:-}" ]; then
  [ -f "$DOUBLES_STATE/proc-$2" ] && exit 0
  exit 1
fi
exec /usr/bin/ps "$@"
EOF
  chmod 0755 "$ps_double"

  local pkill_double="$DOUBLES/pkill"
  cat > "$pkill_double" <<'EOF'
#!/usr/bin/env bash
# Mirrors REAL pkill semantics: 0 when a matching process exists, 1 when
# none does (the L1 double used to always exit 0, which hid the build
# script's EXIT-trap bug: `pkill -15 caddy` with no caddy running returns 1,
# and under set -e that overwrites a successful build's exit code).
state=${DOUBLES_STATE:-/dev/null}
name=${*: -1}
printf '%s\n' "$*" >> "$state/calls-pkill.log"
if [ -f "$state/proc-$name" ]; then
  exit 0
fi
exit 1
EOF
  chmod 0755 "$pkill_double"

  local sleep_double="$DOUBLES/sleep"
  cat > "$sleep_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:-/dev/null}
printf '%s\n' "$*" >> "$state/calls-sleep.log"
exec /usr/bin/sleep 0.2
EOF
  chmod 0755 "$sleep_double"

  local rclone_double="$DOUBLES/rclone"
  cat > "$rclone_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-rclone.log"
printf '%s\n' "$@" >> "$state/calls-rclone.log.detail"

rc_for() {
  if [ -f "$state/rc-rclone-$1" ]; then cat "$state/rc-rclone-$1"; return; fi
  echo 0
}

case "$1" in
  config)
    exit 0
    ;;
  lsd)
    exit "$(rc_for lsd)"
    ;;
  copyto)
    # rclone copyto <src> <dst>: materialize the fixture tgz at dst
    if [ -n "${RCLONE_FIXTURE_TGZ:-}" ] && [ -f "$RCLONE_FIXTURE_TGZ" ]; then
      cp "$RCLONE_FIXTURE_TGZ" "$3"
    fi
    exit 0
    ;;
esac
exit 0
EOF
  chmod 0755 "$rclone_double"

  local caddy_double="$DOUBLES/caddy"
  cat > "$caddy_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-caddy.log"
printf '%s\n' "$@" >> "$state/calls-caddy.log.detail"

if [ "$1" = "reverse-proxy" ]; then
  if [ -f "$state/rc-caddy" ]; then
    exit "$(cat "$state/rc-caddy")"
  fi
  # Print the startup line BEFORE the markers so a scenario that waits for
  # the marker can safely read the log afterwards.
  echo "caddy double listening"
  : > "$state/proc-caddy"
  : > "$state/caddy-printed"
  exec /usr/bin/sleep 30
fi
exit 0
EOF
  chmod 0755 "$caddy_double"

  local pack_double="$DOUBLES/pack"
  cat > "$pack_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-pack.log"
{
  printf '%s\n' "$@" >> "$state/calls-pack.log.detail"
  printf 'PACK_VOLUME_KEY=%s\n' "${PACK_VOLUME_KEY:-}"
  printf 'DOCKER_HOST=%s\n' "${DOCKER_HOST:-}"
  prev=
  for arg in "$@"; do
    if [ "$prev" = "--env-file" ]; then
      printf -- '--env-file %s content:\n' "$arg"
      cat "$arg" 2> /dev/null || true
    fi
    prev=$arg
  done
} >> "$state/calls-pack.log.detail" 2>/dev/null

if [ -f "$state/rc-pack" ]; then
  exit "$(cat "$state/rc-pack")"
fi
exit 0
EOF
  chmod 0755 "$pack_double"
}

# run_get_object [KEY=VALUE...]
#
# Invokes the real get_object directly (as uid 1001 via gosu, like the build
# pipeline does) with the doubles on PATH and the standard storage env.
run_get_object() {
  local out="$E2E_TMP/${SCEN}.out"
  BUILD_RC=0
  set +e
  # shellcheck disable=SC2030,SC2031  # env is intentionally scoped to this subshell
  (
    cd "$WORKSPACE"
    export DRYCC_UID DRYCC_GID
    export DOUBLES_STATE="$STATE"
    export PATH="$DOUBLES:$PATH"
    export DRYCC_STORAGE_ACCESSKEY=key
    export DRYCC_STORAGE_SECRETKEY=secret
    export DRYCC_STORAGE_ENDPOINT=http://s3.example.com
    export DRYCC_STORAGE_PATH_STYLE=true
    export DRYCC_STORAGE_BUCKET=bucket
    export TAR_PATH=apps/app.tgz
    local kv
    for kv in "$@"; do
      # shellcheck disable=SC2163  # dynamic KEY=VALUE export; bash accepts `export "K=V"`
      export "$kv"
    done
    exec gosu "${DRYCC_UID}" /usr/local/bin/get_object
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
}

# pack_fixture_tgz <src-dir>: packs the fixture directory into a tarball the
# rclone copyto double serves; echoes the tarball path.
pack_fixture_tgz() {
  local src=$1 tgz
  tgz="$E2E_TMP/${SCEN}-fixture.tgz"
  tar -C "$src" -czf "$tgz" .
  printf '%s' "$tgz"
}

# ---------------------------------------------------------------------------
# L2 real-run integration helpers (host side, used by imagebuilder-e2e.sh)
#
# These functions are plain definitions; the L1 suite never calls them, so
# they stay inert inside the functional-test container.
# ---------------------------------------------------------------------------

# free_port: prints a TCP port on 127.0.0.1 that nothing is listening on.
free_port() {
  local port
  while :; do
    port=$((20000 + RANDOM % 20000))
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2> /dev/null; then
      echo "$port"
      return 0
    fi
  done
}

REG_HOST=""
REGISTRY_NAME="imagebuilder-e2e-registry"

# start_local_registry: runs registry:2 on a free host port (host network),
# exports REG_HOST (127.0.0.1:<port>) and seeds busybox as
# $REG_HOST/library/busybox:latest.
start_local_registry() {
  local port
  port=$(free_port)
  REG_HOST="127.0.0.1:${port}"
  podman rm -f "$REGISTRY_NAME" > /dev/null 2>&1 || true
  podman run -d --name "$REGISTRY_NAME" --network host \
    -e "REGISTRY_HTTP_ADDR=:${port}" \
    -e "REGISTRY_STORAGE_DELETE_ENABLED=true" \
    docker.io/library/registry:2 > /dev/null
  if ! wait_for 30 curl -fsS "http://${REG_HOST}/v2/" > /dev/null 2>&1; then
    fail "local registry did not become ready at ${REG_HOST}"
  fi
  podman image exists docker.io/library/busybox:latest \
    || podman pull docker.io/library/busybox:latest > /dev/null
  podman tag docker.io/library/busybox:latest "${REG_HOST}/library/busybox:latest"
  podman push --tls-verify=false "${REG_HOST}/library/busybox:latest" > /dev/null
  log "local registry ready at ${REG_HOST} (busybox seeded)"
}

stop_local_registry() {
  podman rm -f "$REGISTRY_NAME" > /dev/null 2>&1 || true
}

# start_s3_fixture: serves $E2E_TMP/s3 over the rclone S3 server on a free
# port; exports S3_PORT/S3_URL/S3_KEY/S3_SECRET.
start_s3_fixture() {
  local port bin
  mkdir -p "$E2E_TMP/s3" "$E2E_TMP/bin"
  bin=
  # feature probe: old rclone (pre-1.63) prints help and exits 0 for unknown
  # `serve s3`, so check the serve subcommand list instead
  if command -v rclone > /dev/null 2>&1 && rclone serve --help 2>&1 | grep -qw s3; then
    bin=rclone
  else
    bin="$E2E_TMP/bin/rclone"
    if [ ! -x "$bin" ] || ! "$bin" serve s3 --help > /dev/null 2>&1; then
      local zip="$E2E_TMP/rclone.zip"
      curl -fsSL --retry 3 -o "$zip" \
        "https://downloads.rclone.org/rclone-current-linux-amd64.zip" \
        || fail "cannot download rclone for the S3 fixture"
      command -v unzip > /dev/null 2>&1 \
        || fail "unzip is required to unpack the rclone S3 fixture server"
      unzip -o -j "$zip" '*/rclone' -d "$E2E_TMP/bin" > /dev/null \
        || fail "cannot unpack rclone"
      chmod +x "$bin"
    fi
  fi
  port=$(free_port)
  S3_PORT=$port
  S3_URL="http://127.0.0.1:${port}"
  S3_KEY=e2e-user
  S3_SECRET=e2e-secret
  "$bin" serve s3 "$E2E_TMP/s3" --addr "127.0.0.1:${port}" \
    --auth-key "${S3_KEY},${S3_SECRET}" > "$E2E_TMP/s3-server.log" 2>&1 &
  S3_PID=$!
  # The server requires SigV4 auth, so unauthenticated probes get 403/400;
  # readiness means ANY HTTP response (code != 000).
  local code=000
  for _ in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$S3_URL/" 2>/dev/null || echo 000)
    [ "$code" != "000" ] && break
    sleep 1
  done
  if [ "$code" = "000" ]; then
    fail "rclone s3 fixture did not become ready at $S3_URL (log: $E2E_TMP/s3-server.log)"
  fi
  log "s3 fixture ready at $S3_URL (bucket dir $E2E_TMP/s3, server: $bin)"
}

stop_s3_fixture() {
  if [ -n "${S3_PID:-}" ]; then
    kill "$S3_PID" 2> /dev/null || true
    S3_PID=
  fi
}

# assert_manifest <reg-host> <repo> <tag>: the registry serves the tag.
assert_manifest() {
  local reg=$1 repo=$2 tag=$3 code
  code=$(curl -s -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "http://${reg}/v2/${repo}/manifests/${tag}")
  if [ "$code" != "200" ]; then
    printf 'assert_manifest FAILED: http %s for %s/%s:%s\n' "$code" "$reg" "$repo" "$tag" >&2
    return 1
  fi
}

# assert_manifest_absent <reg-host> <repo> <tag>: the tag is NOT served.
assert_manifest_absent() {
  local reg=$1 repo=$2 tag=$3 code
  code=$(curl -s -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "http://${reg}/v2/${repo}/manifests/${tag}")
  if [ "$code" = "200" ]; then
    printf 'assert_manifest_absent FAILED: manifest exists for %s/%s:%s\n' "$reg" "$repo" "$tag" >&2
    return 1
  fi
}

# new_e2e_scenario <name>: fresh workspace/home/etc dirs + output globals.
new_e2e_scenario() {
  E2E_SCEN=$1
  local base="$E2E_TMP/$1"
  rm -rf "$base"
  mkdir -p "$base/workspace" "$base/home" "$base/etc"
  # The home volume is mounted over the image's /home/drycc, whose baked
  # ownership (1001) the mount replaces; the build script (uid 1001) must be
  # able to create ~/.config there. On rootful agents container uid 1001 maps
  # to host uid 1001, so the host-side chown is authoritative. On rootless
  # dev machines world-writable is the only option (inner builds will fail
  # there anyway; this only enables wiring debugging).
  if [ "$(id -u)" = 0 ]; then
    chown 1001:1001 "$base/home"
  else
    chmod 0777 "$base/home"
  fi
  E2E_WS="$base/workspace"
  E2E_HOME="$base/home"
  E2E_ETC="$base/etc"
  E2E_OUT="$base/run.out"
  E2E_RC=0
}

# prepare_etc: writes the standard /etc/imagebuilder fixture content for the
# current scenario (buildpacks, registries.conf, auths.json). The buildpacks
# entry mirrors the platform builder baked into the image at build time,
# ${DEV_REGISTRY}/drycc/buildpacks:${CODENAME} — both are Woodpecker-injected
# and required; the e2e orchestrator guards and exports them. The e2e
# registry is plain HTTP, so registries.conf marks it insecure — the inner
# podman pulls (busybox base, CNB builder) and the login/push path depend
# on it.
prepare_etc() {
  printf '%s/drycc/buildpacks:%s\n' "$DEV_REGISTRY" "$CODENAME" > "$E2E_ETC/buildpacks"
  {
    printf 'unqualified-search-registries = ["%s"]\n' "$REG_HOST"
    printf '\n[[registry]]\n'
    printf 'prefix = "%s"\n' "$REG_HOST"
    printf 'location = "%s"\n' "$REG_HOST"
    printf 'insecure = true\n'
  } > "$E2E_ETC/registries.conf"
  printf '{\n    "auths": {\n        "%s": {\n            "auth": "ZWUyZS11c2VyOmUyZS1wYXNz"\n        }\n    }\n}\n' \
    "$REG_HOST" > "$E2E_ETC/auths.json"
}

# run_imagebuilder [KEY=VALUE...]: runs the production image's real
# entrypoint chain against the scenario mounts; output to $E2E_OUT, exit
# code in $E2E_RC.
run_imagebuilder() {
  # DRYCC_UID/DRYCC_GID are deliberately NOT passed: the image bakes them
  # as ENV, and Builder-created Jobs run with no explicit values. Passing
  # them here would hide a regression of that image-level default.
  local args=(
    --privileged --network host
    -e HOME=/home/drycc
    -v "$E2E_WS:/workspace"
    -v "$E2E_ETC:/etc/imagebuilder:ro"
    -v "$E2E_HOME:/home/drycc"
  )
  if [ -e /dev/fuse ]; then
    args+=(--device /dev/fuse)
  fi
  local kv
  for kv in "$@"; do
    args+=(-e "$kv")
  done
  args+=("$IMAGE")
  E2E_RC=0
  set +e
  podman run --rm "${args[@]}" > "$E2E_OUT" 2>&1
  E2E_RC=$?
  set -e
}

# check_rootful: the suite requires a rootful podman agent (nested inner
# builds map the image's subuid range 200000-201000; rootless outer
# containers cannot provide it — newuidmap fails with EPERM).
check_rootful() {
  if [ "$(id -u)" != 0 ]; then
    cat >&2 <<EOF
FAIL: this suite must run as root on a rootful podman agent.
The production image's inner podman builds map subuid range 200000-201000
(newuidmap), which a rootless outer container cannot delegate; every inner
build fails with "newuidmap: write to uid_map failed: Operation not
permitted". CI runs this on the e2e agent pool (type: e2e).
EOF
    exit 2
  fi
}

# run_build [KEY=VALUE...]
#
# Invokes the real build pipeline (prebuild -> gosu -> build, or gosu -> build
# in the degraded SKIP_PREBUILD mode) with the doubles on PATH, the standard
# scenario environment, and any KEY=VALUE overrides applied last.
run_build() {
  local out="$E2E_TMP/${SCEN}.out"
  BUILD_RC=0
  set +e
  # shellcheck disable=SC2030,SC2031  # env is intentionally scoped to this subshell
  (
    cd /workspace
    export DRYCC_UID DRYCC_GID
    export DOUBLES_STATE="$STATE"
    export PATH="$DOUBLES:$PATH"
    # HOME is not set here: both invocation paths go through gosu, which
    # resets HOME to the target user's passwd home (/home/drycc).
    export DRYCC_STACK=container
    export DRYCC_REGISTRY_LOCATION=off-cluster
    export DRYCC_REGISTRY_USERNAME=e2e-user
    export DRYCC_REGISTRY_PASSWORD=e2e-pass
    export DRYCC_REGISTRY_HOST=registry.example.com:5000
    export IMAGE_NAME=registry.example.com:5000/drycc/testapp:git-abc123
    local kv
    for kv in "$@"; do
      # shellcheck disable=SC2163  # dynamic KEY=VALUE export; bash accepts `export "K=V"`
      export "$kv"
    done
    if [ "${SKIP_PREBUILD:-0}" = "1" ]; then
      chown -R "${DRYCC_UID}:${DRYCC_GID}" /workspace
      exec gosu "${DRYCC_UID}" /imagebuilder/build
    fi
    exec /imagebuilder/prebuild /imagebuilder/build
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
}
