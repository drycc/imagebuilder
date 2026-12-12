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

assert_file_absent() {
  local file=$1 label=$2
  if [ -e "$file" ]; then
    printf 'assert_file_absent FAILED [%s]: %s exists\n' "$label" "$file" >&2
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
  # shellcheck disable=SC2030  # PATH is intentionally scoped to this invocation
  (
    cd "$WORKSPACE"
    export DRYCC_UID DRYCC_GID
    export PATH="$DOUBLES:$PATH"
    # HOME is not set here: prebuild execs gosu, which resets HOME to the
    # target user's passwd home (/home/drycc) regardless.
    /imagebuilder/prebuild "$@"
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
}

# Prebuild needs only chown/gosu now. SKIP_PREBUILD=1 remains a harness-only
# escape hatch for invoking build directly; no mount capability probe is needed.
resolve_privilege_mode() {
  SKIP_PREBUILD=${SKIP_PREBUILD:-0}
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

  # A forbidden rshared mount is both observable and fatal in the focused
  # prebuild scenario. Other mount invocations retain their real behavior.
  local mount_double="$DOUBLES/mount"
  cat > "$mount_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-mount.log"
if [ "$*" = "--make-rshared /" ]; then
  exit 1
fi
exec /usr/bin/mount "$@"
EOF
  chmod 0755 "$mount_double"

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
    # rclone copyto <src> <dst>: materialize the fixture tgz at dst and expose
    # the destination so cleanup assertions can check the exact private file.
    printf '%s' "$3" > "$state/copy-destination"
    if [ -n "${RCLONE_FIXTURE_TGZ:-}" ] && [ -f "$RCLONE_FIXTURE_TGZ" ]; then
      cp "$RCLONE_FIXTURE_TGZ" "$3"
    fi
    exit 0
    ;;
esac
exit 0
EOF
  chmod 0755 "$rclone_double"

  local curl_double="$DOUBLES/curl"
  cat > "$curl_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-curl.log"
printf '%s\n' "$@" >> "$state/calls-curl.log.detail"

# The gateway probes GET /v2/ in two shapes: a status probe and a header
# probe. Off-cluster fixtures remain HTTPS-000/HTTP-200-or-401 by default.
# On-cluster scenarios opt into an HTTPS answer and may require the exact
# public CA argument; HTTP remains available so accidental fallback is visible.
if printf '%s' "$*" | grep -q "/v2/"; then
  if printf '%s' "$*" | grep -qE "127\.0\.0\.1:[0-9]+/v2/"; then
    if [ "$1" = "-s" ] && [ -f "$state/proc-caddy" ]; then
      echo 401
    fi
    exit 0
  fi
  https_probe=false
  if printf '%s' "$*" | grep -q "https://"; then
    https_probe=true
  fi
  ca_ok=true
  if [ -f "$state/probe/require-ca" ] \
      && ! printf '%s' "$*" | grep -Fq -- '--cacert /etc/imagebuilder/tls/ca.crt'; then
    ca_ok=false
  fi
  if printf '%s' "$*" | grep -q "http_code"; then
    if [ "$https_probe" = "true" ]; then
      if [ "$ca_ok" = "true" ] && [ -f "$state/probe/https-code" ]; then
        cat "$state/probe/https-code"
      else
        echo 000
      fi
    elif [ -f "$state/probe/http-code" ]; then
      cat "$state/probe/http-code"
    elif [ -f "$state/probe/auth-header" ]; then
      echo 401
    else
      echo 200
    fi
    exit 0
  fi
  if [ "$1" = "-sI" ]; then
    if [ "$https_probe" = "true" ] && { [ "$ca_ok" != "true" ] || [ ! -f "$state/probe/https-code" ]; }; then
      exit 0
    fi
    if [ -f "$state/probe/auth-header" ]; then
      printf 'HTTP/1.1 401 Unauthorized\n'
      cat "$state/probe/auth-header"
      printf '\n'
    else
      printf 'HTTP/1.1 200 OK\n\n'
    fi
    exit 0
  fi
fi
exit 0
EOF
  chmod 0755 "$curl_double"

  local caddy_double="$DOUBLES/caddy"
  cat > "$caddy_double" <<'EOF'
#!/usr/bin/env bash
state=${DOUBLES_STATE:?DOUBLES_STATE required}
printf '%s\n' "$*" >> "$state/calls-caddy.log"
printf '%s\n' "$@" >> "$state/calls-caddy.log.detail"

case "$1" in
  hash-password)
    # deterministic stand-in for a bcrypt hash
    echo '$2a$14$fakehashfakehashfakehashfakehashfakehashfakehashfake00'
    exit 0
    ;;
  run)
    # Record the exec'd process id, generated Caddyfile and exported gateway
    # env. PID equality with the registry script proves foreground exec/PID 1.
    echo "$$" > "$state/caddy.pid"
    config=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "--config" ]; then config="$arg"; fi
      prev="$arg"
    done
    if [ -n "$config" ] && [ -f "$config" ]; then
      cp "$config" "$state/Caddyfile"
    fi
    {
      echo "GATEWAY_AUTH=${GATEWAY_AUTH:-}"
      echo "GATEWAY_HASH=${GATEWAY_HASH:-}"
      echo "GATEWAY_CHALLENGE=${GATEWAY_CHALLENGE:-}"
      echo "GATEWAY_TOKEN_QUERY=${GATEWAY_TOKEN_QUERY:-}"
    } >> "$state/gateway-env.log"
    echo "caddy double listening"
    if [ -f "$state/rc-caddy" ]; then
      exit "$(cat "$state/rc-caddy")"
    fi
    : > "$state/proc-caddy"
    : > "$state/caddy-printed"
    exec /usr/bin/sleep 30
    ;;
  reverse-proxy)
    if [ -f "$state/rc-caddy" ]; then
      exit "$(cat "$state/rc-caddy")"
    fi
    # Print the startup line BEFORE the markers so a scenario that waits for
    # the marker can safely read the log afterwards.
    echo "caddy double listening"
    : > "$state/proc-caddy"
    : > "$state/caddy-printed"
    exec /usr/bin/sleep 30
    ;;
esac
exit 0
EOF
  chmod 0755 "$caddy_double"

  local openssl_double="$DOUBLES/openssl"
  cat > "$openssl_double" <<'EOF'
#!/usr/bin/env bash
# deterministic stand-in for `openssl rand` so gateway credentials are stable
if [ "$1" = "rand" ]; then
  case "$2" in
    -hex) echo "deadbeefcafe1234" ;;
    -base64) echo "cmFuZG9tLXNlY3JldC1wYXNz" ;;
    *) echo "deadbeef" ;;
  esac
fi
exit 0
EOF
  chmod 0755 "$openssl_double"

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
    exec gosu "${DRYCC_UID}" /usr/local/bin/get_object /tmp/custom-source.tgz
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
}

# run_fetch_source [KEY=VALUE...]: invoke the real source-only role with its
# storage credentials. The shared workspace is the only output that survives.
run_fetch_source() {
  local out="$E2E_TMP/${SCEN}.out"
  BUILD_RC=0
  set +e
  # shellcheck disable=SC2030,SC2031  # role environment is intentionally scoped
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
      # shellcheck disable=SC2163
      export "$kv"
    done
    if [ "${SKIP_PREBUILD:-0}" = "1" ]; then
      chown -R "${DRYCC_UID}:${DRYCC_GID}" /workspace
      exec gosu "${DRYCC_UID}" /imagebuilder/fetch-source
    fi
    exec /imagebuilder/prebuild /imagebuilder/fetch-source
  ) > "$out" 2>&1
  BUILD_RC=$?
  set -e
}

# Registry-role helpers. Async runs stop through the scenario EXIT trap after
# assertions; sync runs are reserved for configurations that must fail.
# shellcheck disable=SC2030,SC2031  # exports are consumed inside the role subshell
_registry_exports() {
  cd "$WORKSPACE"
  export DRYCC_UID DRYCC_GID
  export DOUBLES_STATE="$STATE"
  export PATH="$DOUBLES:$PATH"
  export DRYCC_REGISTRY_LOCATION=off-cluster
  export DRYCC_REGISTRY_HOST=registry.example.com:5000
  export DRYCC_REGISTRY_USERNAME=e2e-user
  export DRYCC_REGISTRY_PASSWORD=e2e-pass
  export DRYCC_REGISTRY_PROXY_HOST=127.0.0.1:5555
  export GATEWAY_HOST=127.0.0.1:5555
  export GATEWAY_USER=builder-user
  export GATEWAY_PASS=builder-pass
  export IMAGE_NAME=registry.example.com:5000/drycc/testapp:git-abc123
  local kv
  for kv in "$@"; do
    # shellcheck disable=SC2163
    export "$kv"
  done
}

stop_registry() {
  local pidfile pid
  for pidfile in "$STATE/registry.pid" "$STATE/caddy.pid"; do
    if [ -f "$pidfile" ]; then
      pid=$(cat "$pidfile")
      kill "$pid" > /dev/null 2>&1 || true
    fi
  done
  if [ -n "${REGISTRY_PID:-}" ]; then
    wait "$REGISTRY_PID" > /dev/null 2>&1 || true
  fi
}

_run_registry() {
  local mode=$1 out="$E2E_TMP/${SCEN}.out"
  shift
  BUILD_RC=0
  REGISTRY_PID=
  trap stop_registry EXIT
  if [ "$mode" = "sync" ]; then
    set +e
    (
      _registry_exports "$@"
      exec /imagebuilder/registry
    ) > "$out" 2>&1
    BUILD_RC=$?
    set -e
    return 0
  fi
  set +e
  (
    _registry_exports "$@"
    exec /imagebuilder/registry
  ) > "$out" 2>&1 &
  REGISTRY_PID=$!
  set -e
  printf '%s' "$REGISTRY_PID" > "$STATE/registry.pid"
  local _
  for _ in {1..50}; do
    if [ -s "$STATE/Caddyfile" ] && [ -s "$STATE/caddy.pid" ]; then
      break
    fi
    if ! kill -0 "$REGISTRY_PID" > /dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
  if [ ! -s "$STATE/Caddyfile" ] || [ ! -s "$STATE/caddy.pid" ]; then
    set +e
    wait "$REGISTRY_PID"
    BUILD_RC=$?
    set -e
  fi
}

run_registry() {
  _run_registry async "$@"
}

run_registry_sync() {
  _run_registry sync "$@"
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

# Mandatory on-cluster HTTPS fixture. Only the serving keypair is mounted into
# the registry; gateway containers receive the public CA alone.
ONCLUSTER_REGISTRY_NAME="imagebuilder-e2e-oncluster-registry"
ONCLUSTER_NETWORK=""
ONCLUSTER_HOST_PORT=""
ONCLUSTER_TMP=""
ONCLUSTER_CA=""
start_oncluster_registry() {
  ONCLUSTER_NETWORK="imagebuilder-e2e-oncluster-net-${RANDOM}"
  podman network create "$ONCLUSTER_NETWORK" > /dev/null
  ONCLUSTER_TMP=$(mktemp -d "${E2E_TMP}/oncluster-registry.XXXXXX")
  ONCLUSTER_CA="$ONCLUSTER_TMP/ca.crt"
  openssl genrsa -out "$ONCLUSTER_TMP/ca.key" 2048 > /dev/null 2>&1
  openssl req -new -x509 -key "$ONCLUSTER_TMP/ca.key" -out "$ONCLUSTER_CA" \
    -days 1 -subj "/CN=imagebuilder-e2e-ca" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" > /dev/null 2>&1
  openssl genrsa -out "$ONCLUSTER_TMP/tls.key" 2048 > /dev/null 2>&1
  openssl req -new -key "$ONCLUSTER_TMP/tls.key" -out "$ONCLUSTER_TMP/tls.csr" \
    -subj "/CN=drycc-registry" > /dev/null 2>&1
  cat > "$ONCLUSTER_TMP/tls.ext" <<'EOF'
subjectAltName=DNS:drycc-registry
extendedKeyUsage=serverAuth
keyUsage=digitalSignature,keyEncipherment
EOF
  openssl x509 -req -in "$ONCLUSTER_TMP/tls.csr" -CA "$ONCLUSTER_CA" \
    -CAkey "$ONCLUSTER_TMP/ca.key" -CAcreateserial -out "$ONCLUSTER_TMP/tls.crt" \
    -days 1 -extfile "$ONCLUSTER_TMP/tls.ext" > /dev/null 2>&1

  local password_hash
  password_hash=$(podman run --rm --entrypoint /bin/bash "$IMAGE" -c \
    'source /usr/bin/init-stack >/dev/null; caddy hash-password --plaintext e2e-pass' 2> /dev/null) \
    || fail "could not hash the disposable on-cluster credential"
  printf 'e2e-user:%s\n' "$password_hash" > "$ONCLUSTER_TMP/htpasswd"

  podman rm -f "$ONCLUSTER_REGISTRY_NAME" > /dev/null 2>&1 || true
  podman run -d --name "$ONCLUSTER_REGISTRY_NAME" \
    --network "$ONCLUSTER_NETWORK" --network-alias drycc-registry \
    -p 127.0.0.1::5000 \
    -e REGISTRY_HTTP_ADDR=:5000 \
    -e REGISTRY_STORAGE_DELETE_ENABLED=true \
    -e REGISTRY_AUTH=htpasswd \
    -e REGISTRY_AUTH_HTPASSWD_REALM=basic-realm \
    -e REGISTRY_AUTH_HTPASSWD_PATH=/htpasswd \
    -e REGISTRY_HTTP_TLS_CERTIFICATE=/tls/tls.crt \
    -e REGISTRY_HTTP_TLS_KEY=/tls/tls.key \
    -v "$ONCLUSTER_TMP/tls.crt:/tls/tls.crt:ro,Z" \
    -v "$ONCLUSTER_TMP/tls.key:/tls/tls.key:ro,Z" \
    -v "$ONCLUSTER_TMP/htpasswd:/htpasswd:ro,Z" \
    docker.io/library/registry:2 > /dev/null
  local mapping
  mapping=$(podman port "$ONCLUSTER_REGISTRY_NAME" 5000/tcp | head -n 1)
  ONCLUSTER_HOST_PORT=${mapping##*:}
  [ -n "$ONCLUSTER_HOST_PORT" ] || fail "could not determine the on-cluster fixture host port"
  local code=000
  local _
  for _ in {1..30}; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --cacert "$ONCLUSTER_CA" \
      --resolve "drycc-registry:${ONCLUSTER_HOST_PORT}:127.0.0.1" \
      "https://drycc-registry:${ONCLUSTER_HOST_PORT}/v2/" 2> /dev/null || echo 000)
    [ "$code" = "401" ] && break
    sleep 1
  done
  if [ "$code" != "401" ]; then
    podman logs "$ONCLUSTER_REGISTRY_NAME" >&2
    fail "verified on-cluster HTTPS registry did not become ready (HTTP $code)"
  fi
  log "on-cluster HTTPS registry ready at drycc-registry:5000"
}

stop_oncluster_registry() {
  podman rm -f "$ONCLUSTER_REGISTRY_NAME" > /dev/null 2>&1 || true
  if [ -n "$ONCLUSTER_NETWORK" ]; then
    podman network rm "$ONCLUSTER_NETWORK" > /dev/null 2>&1 || true
    ONCLUSTER_NETWORK=""
    ONCLUSTER_HOST_PORT=""
  fi
  if [ -n "$ONCLUSTER_TMP" ]; then
    rm -rf "$ONCLUSTER_TMP"
    ONCLUSTER_TMP=""
    ONCLUSTER_CA=""
  fi
}

# start_bearer_registry: a registry:2 with token authentication, backed by a
# minimal RS256 token server (fixtures/token/server.py). Exports
# BEARER_REG_HOST (the registry address). The registry challenges clients
# with a Bearer realm pointing at the token server, and validates issued
# tokens against the self-signed certificate's public key.
BEARER_REGISTRY_NAME="imagebuilder-e2e-bearer-registry"
BEARER_TOKEN_NAME="imagebuilder-e2e-token-server"
BEARER_TMP=""
start_bearer_registry() {
  local reg_port token_port reg_host token_host
  reg_port=$(free_port)
  token_port=$(free_port)
  reg_host="127.0.0.1:${reg_port}"
  token_host="127.0.0.1:${token_port}"
  BEARER_TMP=$(mktemp -d "${E2E_TMP}/bearer-registry.XXXXXX")
  BEARER_REG_HOST="$reg_host"

  # key pair + self-signed certificate; the registry verifies token
  # signatures against the certificate's public key.
  openssl genrsa -out "${BEARER_TMP}/token.key" 2048 > /dev/null 2>&1
  openssl req -new -x509 -key "${BEARER_TMP}/token.key" -out "${BEARER_TMP}/token.crt" \
    -days 1 -subj "/CN=e2e-token-service" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,digitalSignature,keyCertSign" > /dev/null 2>&1

  # token server (host network so the registry and clients reach it)
  podman rm -f "$BEARER_TOKEN_NAME" > /dev/null 2>&1 || true
  if ! podman run -d --name "$BEARER_TOKEN_NAME" --network host \
    -v "${BEARER_TMP}/token.key:/tmp/e2e-token.key:Z" \
    -v "${BEARER_TMP}/token.crt:/token.crt:Z" \
    -v "$SCRIPT_DIR/fixtures/token/server.py:/token/server.py:Z" \
    -e TOKEN_USER=e2e-user -e TOKEN_PASS=e2e-pass \
    -e TOKEN_PORT="${token_port}" -e TOKEN_ISSUER="e2e-token-service" \
    -e TOKEN_SERVICE="token-service" -e TOKEN_CERT=/token.crt \
    "${DEV_REGISTRY}/drycc/python-dev:latest" python3 /token/server.py; then
    fail "token server container failed to start (image pull / startup)"
  fi
  # The registry's /v2/ challenge is answered even when the token server is
  # down; verify the token server itself responds to a credential request.
  local code
  if ! wait_for 30 curl -fsS -u e2e-user:e2e-pass \
      "http://${token_host}/token?service=token-service" > /dev/null 2>&1; then
    podman logs "$BEARER_TOKEN_NAME" >&2
    fail "token server did not become ready at ${token_host}"
  fi

  # registry with token auth
  podman rm -f "$BEARER_REGISTRY_NAME" > /dev/null 2>&1 || true
  podman run -d --name "$BEARER_REGISTRY_NAME" --network host \
    -e "REGISTRY_HTTP_ADDR=:${reg_port}" \
    -e "REGISTRY_STORAGE_DELETE_ENABLED=true" \
    -e "REGISTRY_AUTH=token" \
    -e "REGISTRY_AUTH_TOKEN_REALM=http://${token_host}/token" \
    -e "REGISTRY_AUTH_TOKEN_SERVICE=token-service" \
    -e "REGISTRY_AUTH_TOKEN_ISSUER=e2e-token-service" \
    -e "REGISTRY_AUTH_TOKEN_ROOTCERTBUNDLE=/token.crt" \
    -v "${BEARER_TMP}/token.crt:/token.crt:Z" \
    docker.io/library/registry:2 > /dev/null

  # A 401 Bearer challenge on the anonymous /v2/ probe is the healthy state.
  local code
  wait_for 10 curl -s -o /dev/null "http://${reg_host}/v2/" > /dev/null 2>&1 || true
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://${reg_host}/v2/" || echo 000)
  [ "$code" = "401" ] || fail "bearer registry /v2/ must challenge anonymously (got ${code})"
  curl -sI "http://${reg_host}/v2/" 2>/dev/null | grep -qi '^www-authenticate: *bearer' \
    || fail "bearer registry challenge must advertise Bearer auth"
  log "bearer registry ready at ${reg_host} (token server ${token_host})"
}

stop_bearer_registry() {
  podman rm -f "$BEARER_REGISTRY_NAME" "$BEARER_TOKEN_NAME" > /dev/null 2>&1 || true
  if [ -n "$BEARER_TMP" ]; then
    rm -rf "$BEARER_TMP"
    BEARER_TMP=""
  fi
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

assert_manifest_oncluster() {
  local repo=$1 tag=$2 code
  code=$(curl -s -o /dev/null -w '%{http_code}' -u e2e-user:e2e-pass \
    --cacert "$ONCLUSTER_CA" \
    --resolve "drycc-registry:${ONCLUSTER_HOST_PORT}:127.0.0.1" \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://drycc-registry:${ONCLUSTER_HOST_PORT}/v2/${repo}/manifests/${tag}")
  if [ "$code" != "200" ]; then
    printf 'assert_manifest_oncluster FAILED: http %s for %s:%s\n' "$code" "$repo" "$tag" >&2
    return 1
  fi
}

# assert_manifest_bearer <reg-host> <repo> <tag>: assert a manifest exists on
# a token-authenticated registry, exchanging the e2e credentials for a token
# with the repository scope first.
assert_manifest_bearer() {
  local reg=$1 repo=$2 tag=$3 code
  # The bearer token server address comes from the registry's own challenge,
  # so the helper does not depend on harness globals.
  local realm token
  realm=$(curl -sI "http://${reg}/v2/" 2>/dev/null \
    | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
  token=$(curl -s -u e2e-user:e2e-pass "${realm}?service=token-service&scope=repository:${repo}:pull,push" \
    | python3 -c 'import sys,json; print(json.load(sys.stdin).get("token",""))')
  code=$(curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "http://${reg}/v2/${repo}/manifests/${tag}")
  if [ "$code" != "200" ]; then
    printf 'assert_manifest_bearer FAILED: http %s for %s/%s:%s\n' "$code" "$reg" "$repo" "$tag" >&2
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

# Pull into empty Podman storage and execute checks inside that pulled image;
# a manifest-only assertion cannot catch empty or missing RUN layers.
assert_fresh_image_content() {
  local ref=$1 fresh="$E2E_TMP/fresh-${E2E_SCEN}"
  rm -rf "$fresh"
  mkdir -p "$fresh/storage" "$fresh/run"
  podman --root "$fresh/storage" --runroot "$fresh/run" --storage-driver vfs \
    pull --tls-verify=false "$ref" >> "$E2E_OUT" 2>&1
  podman --root "$fresh/storage" --runroot "$fresh/run" --storage-driver vfs \
    run --rm --network none "$ref" sh -c \
    '[ "$(cat /probe.txt)" = "cross-step-persistence" ] && [ "$(wc -c < /payload.bin)" -eq 65536 ]' \
    >> "$E2E_OUT" 2>&1
}

# new_e2e_scenario <name>: fresh workspace/home/etc dirs + output globals.
new_e2e_scenario() {
  E2E_SCEN=$1
  local base="$E2E_TMP/$1"
  rm -rf "$base"
  mkdir -p "$base/workspace" "$base/home" "$base/etc" "$base/build-etc"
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
  E2E_BUILD_ETC="$base/build-etc"
  E2E_OUT="$base/run.out"
  E2E_RC=0
}

# prepare_etc: writes the original fixture config. The gateway may see its
# disposable registry auth; prepare_build_etc later copies only public build
# config and an empty auth file. The buildpacks entry mirrors the builder baked
# into the image at build time. The off-cluster registry is plain HTTP, so
# registries.conf marks it insecure for inner podman pulls.
prepare_etc() {
  printf '%s/drycc/buildpacks:%s\n' "$DEV_REGISTRY" "$CODENAME" > "$E2E_ETC/buildpacks"
  printf '%s/drycc/lifecycle:%s\n' "$DEV_REGISTRY" "$CODENAME" > "$E2E_ETC/lifecycle"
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

GATEWAY_CONTAINER=""
GATEWAY_HOST=""
GATEWAY_USER=""
GATEWAY_PASS=""

stop_gateway() {
  if [ -n "$GATEWAY_CONTAINER" ]; then
    if [ -n "${E2E_SCEN:-}" ] && [ -d "$E2E_TMP/$E2E_SCEN" ]; then
      podman logs "$GATEWAY_CONTAINER" > "$E2E_TMP/$E2E_SCEN/gateway.log" 2>&1 || true
    fi
    podman rm -f "$GATEWAY_CONTAINER" > /dev/null 2>&1 || true
    GATEWAY_CONTAINER=""
  fi
}

# start_gateway [KEY=VALUE...]: run the same image as a foreground native
# gateway container. Only registry env and the public CA are mounted/passed.
start_gateway() {
  stop_gateway
  local location=off-cluster image_name="" supplied_host="" proxy_host="" network=host kv
  for kv in "$@"; do
    case "$kv" in
      DRYCC_REGISTRY_LOCATION=*) location=${kv#*=} ;;
      IMAGE_NAME=*) image_name=${kv#*=} ;;
      GATEWAY_HOST=*) supplied_host=${kv#*=} ;;
      DRYCC_REGISTRY_PROXY_HOST=*) proxy_host=${kv#*=} ;;
    esac
  done
  [ -n "$image_name" ] || fail "start_gateway requires IMAGE_NAME"
  if [ -n "$supplied_host" ]; then
    GATEWAY_HOST="$supplied_host"
  elif [ -n "$proxy_host" ]; then
    GATEWAY_HOST="$proxy_host"
  else
    GATEWAY_HOST="127.0.0.1:$(free_port)"
  fi
  GATEWAY_USER="job-$(openssl rand -hex 8)"
  GATEWAY_PASS=$(openssl rand -base64 32)
  GATEWAY_CONTAINER="imagebuilder-e2e-gateway-${E2E_SCEN//[^A-Za-z0-9_-]/-}-${RANDOM}"
  if [ "$location" = "on-cluster" ]; then
    [ -n "$ONCLUSTER_NETWORK" ] || fail "on-cluster gateway requires its fixture network"
    network="$ONCLUSTER_NETWORK"
  fi

  local args=(run -d --name "$GATEWAY_CONTAINER" --network "$network"
    -v "$E2E_ETC:/etc/imagebuilder:ro"
    -e "DRYCC_REGISTRY_LOCATION=$location"
    -e "IMAGE_NAME=$image_name"
    -e "GATEWAY_HOST=$GATEWAY_HOST"
    -e "GATEWAY_USER=$GATEWAY_USER"
    -e "GATEWAY_PASS=$GATEWAY_PASS")
  for kv in "$@"; do
    case "$kv" in
      DRYCC_REGISTRY_HOST=*|DRYCC_REGISTRY_USERNAME=*|DRYCC_REGISTRY_PASSWORD=*|LOG_LEVEL=*)
        args+=(-e "$kv")
        ;;
    esac
  done
  args+=(--entrypoint /bin/bash "$IMAGE" -c
    'source /usr/bin/init-stack >/dev/null; exec /imagebuilder/prebuild /imagebuilder/registry')
  podman "${args[@]}" > /dev/null

  local code=000 ready=false
  local _
  for _ in {1..30}; do
    if [ "$location" = "on-cluster" ]; then
      code=$(podman exec "$GATEWAY_CONTAINER" /usr/bin/curl \
        -s -o /dev/null -w '%{http_code}' -u "$GATEWAY_USER:$GATEWAY_PASS" \
        "http://${GATEWAY_HOST}/v2/" 2> /dev/null || echo 000)
    else
      code=$(curl -s -o /dev/null -w '%{http_code}' -u "$GATEWAY_USER:$GATEWAY_PASS" \
        "http://${GATEWAY_HOST}/v2/" 2> /dev/null || echo 000)
    fi
    if [ "$code" = "200" ] || [ "$code" = "401" ]; then
      ready=true
      break
    fi
    sleep 1
  done
  if [ "$ready" != "true" ]; then
    podman logs "$GATEWAY_CONTAINER" >&2 || true
    stop_gateway
    fail "foreground gateway did not become ready at ${GATEWAY_HOST} (HTTP $code)"
  fi
}

run_source() {
  local args=(--rm --network host -v "$E2E_WS:/workspace" --entrypoint /bin/bash)
  local kv
  for kv in "$@"; do
    case "$kv" in
      DRYCC_STORAGE_*=*|TAR_PATH=*|RCLONE_*=*) args+=(-e "$kv") ;;
    esac
  done
  podman run "${args[@]}" "$IMAGE" -c \
    'source /usr/bin/init-stack >/dev/null; exec /imagebuilder/prebuild /imagebuilder/fetch-source' \
    >> "$E2E_OUT" 2>&1
}

prepare_build_etc() {
  rm -rf "$E2E_BUILD_ETC"
  mkdir -p "$E2E_BUILD_ETC"
  local file
  for file in buildpacks lifecycle registries.conf; do
    if [ -f "$E2E_ETC/$file" ]; then
      cp "$E2E_ETC/$file" "$E2E_BUILD_ETC/$file"
    fi
  done
  # The build authenticates only to the loopback gateway. No long-lived
  # registry auth or CA/private-key material is mounted into this role.
  printf '{\n  "auths": {}\n}\n' > "$E2E_BUILD_ETC/auths.json"
}

# run_imagebuilder [KEY=VALUE...]: source init (when TAR_PATH is present),
# foreground gateway sidecar, then build-only main container. The build gets a
# prepared workspace and random GATEWAY_* values, never source/registry secrets.
run_imagebuilder() {
  local tar_path="" location=off-cluster kv
  for kv in "$@"; do
    case "$kv" in
      TAR_PATH=*) tar_path=${kv#*=} ;;
      DRYCC_REGISTRY_LOCATION=*) location=${kv#*=} ;;
    esac
  done
  : > "$E2E_OUT"
  E2E_RC=0
  if [ -n "$tar_path" ]; then
    set +e
    run_source "$@"
    E2E_RC=$?
    set -e
    if [ "$E2E_RC" -ne 0 ]; then
      return 0
    fi
  fi
  start_gateway "$@"
  prepare_build_etc

  # DRYCC_UID/DRYCC_GID come from the image, matching builder-created Jobs.
  local network_args=(--network host)
  if [ "$location" = "on-cluster" ]; then
    network_args=(--network "container:${GATEWAY_CONTAINER}")
  fi
  local args=(
    --privileged "${network_args[@]}"
    -e HOME=/home/drycc
    -e "GATEWAY_HOST=$GATEWAY_HOST"
    -e "GATEWAY_USER=$GATEWAY_USER"
    -e "GATEWAY_PASS=$GATEWAY_PASS"
    -v "$E2E_WS:/workspace"
    -v "$E2E_BUILD_ETC:/etc/imagebuilder:ro"
    -v "$E2E_HOME:/home/drycc"
  )
  if [ -e /dev/fuse ]; then
    args+=(--device /dev/fuse)
  fi
  for kv in "$@"; do
    case "$kv" in
      DRYCC_REGISTRY_HOST=*|DRYCC_REGISTRY_USERNAME=*|DRYCC_REGISTRY_PASSWORD=*|DRYCC_REGISTRY_PROXY_HOST=*|DRYCC_STORAGE_*=*|TAR_PATH=*|GATEWAY_*=*|RCLONE_*=*)
        ;;
      *) args+=(-e "$kv") ;;
    esac
  done
  args+=("$IMAGE")
  set +e
  podman run --rm "${args[@]}" >> "$E2E_OUT" 2>&1
  E2E_RC=$?
  set -e
  stop_gateway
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
    export GATEWAY_HOST=127.0.0.1:5555
    export GATEWAY_USER=job-deadbeefcafe1234
    export GATEWAY_PASS=cmFuZG9tLXNlY3JldC1wYXNz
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
