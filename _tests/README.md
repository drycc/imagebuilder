# Imagebuilder tests

Two layers, following the drycc/controller `_tests` conventions:

- **L1 functional suite** (`functional-test.sh`): runs INSIDE the test image
  (`rootfs/Dockerfile.test`, built by `make podman-build-test`) and invokes
  the real `prebuild`/`build`/`get_object` scripts with PATH doubles standing
  in for every external command (podman, pack, caddy, rclone, ps, pkill,
  sleep). jq, yq, gosu, mount and tar are the real binaries.
- **L2 real-run integration suite** (`imagebuilder-e2e.sh`): runs the
  production image via `podman run --privileged` against a real `registry:2`,
  real inner podman builds, real caddy proxy and a real S3 fixture. See the
  L2 section below.

The design lives in `docs/specs/2026-12-07-imagebuilder-test-suite-design.md`.

## L1 usage

```bash
make test-functional          # build the test image and run all scenarios
SKIP_PREBUILD=1 make test-functional   # force the degraded (no-mount) path

# inside the container the orchestrator also supports:
bash _tests/functional-test.sh --list
bash _tests/functional-test.sh --only <scenario>
bash _tests/functional-test.sh --self-check
```

`--self-check` proves the suite's assertions bite: it runs the suite once
(must pass), then flips one expectation via `SELF_CHECK_BREAK` (the suite
must go red). CI does not run it; it is a harness maintenance tool.

On unprivileged runners the two prebuild scenarios report **SKIP** (not
FAIL): `mount --make-rshared /` cannot succeed there, and a missing
capability must not redden the PR gate. On this suite's reference runner the
mount works and both scenarios run for real.

## L1 scenarios (23)

| Group | Scenario | Asserts |
|---|---|---|
| prebuild | `prebuild-drops-privileges` | prebuild drops to uid/gid 1001 via gosu |
| prebuild | `prebuild-mount-rshared` | `mount --make-rshared /` succeeds |
| container | `build-container-default` | call order version→service→login→build→push; argv of each; reexec retry visible |
| container | `build-container-failure` | build rc≠0 propagates; no push |
| container | `build-container-skip-existing` | `images -q` non-empty → no build |
| container | `podman-service-wait` | service down → "Process podman failed", no login |
| config | `registries-config` | registries.conf/auths.json land in `$HOME/.config/containers` and `$HOME/.docker/config.json` |
| trap | `exit-trap-cleanup` | pkills caddy+podman on success AND failure exits |
| build-arg | `build-container-buildarg` | `.build-arg` lines become `--build-arg k=v` in file order |
| ptype | `build-container-multiptype` | `.drycc` web+worker → two tagged builds, ptype arg files |
| ptype | `build-container-dockerfile-key` | yaml `build.docker` selects `-f` |
| storage | `get-object-success` | rclone config from `DRYCC_STORAGE_*`; copyto bucket/TAR_PATH |
| storage | `get-object-waits-for-storage` | `lsd` failure → waiting message + `sleep 9s` + copyto still runs |
| storage | `tar-fetch-extract` | TAR_PATH → fetch + real tar extraction into /workspace; no TAR_PATH → no fetch |
| registry | `registry-oncluster-proxy` | caddy `reverse-proxy --from :P --to HOST`; login/push through proxy |
| registry | `registry-proxy-required` | missing `DRYCC_REGISTRY_PROXY_HOST` → immediate error, no login |
| registry | `caddy-start-failure` | caddy down → "Process caddy failed", no login |
| logging | `debug-log-level` | DRYCC_DEBUG switches log level; both modes' caddy argv recorded (3 rounds for stability) |
| buildpack | `pack-builder-config` | default builder from `/etc/imagebuilder/buildpacks`; `.pack-builder` overrides |
| buildpack | `buildpack-command` | full pack argv incl. `--publish`, `:cache`, `:latest`, `DRYCC_APP`, `DOCKER_HOST`, env-file content, `PACK_VOLUME_KEY` |
| buildpack | `buildpack-clear-cache` | `.clear-cache` → `--clear-cache` appended last |
| buildpack | `buildpack-verbose` | `DRYCC_DEBUG` → `--verbose` |
| buildpack | `buildpack-failure` | pack rc≠0 propagates |

## Doubles protocol (contract for new scenarios)

`install_doubles` writes executables into `$DOUBLES` (prepended to PATH by
`run_build`/`run_get_object`). Doubles locate their state via
`$DOUBLES_STATE` (equals `$STATE`):

- `$STATE/calls-<cmd>.log` — one space-joined argv line per invocation.
  Podman lines carry the fixed alias prefix
  `--log-level <lvl> --cgroup-manager=cgroupfs --events-backend=file`
  (mixed space/equals forms; the assert helpers strip it).
- `$STATE/calls-<cmd>.log.detail` — one argv element per line (debugging;
  the pack double also dumps `PACK_VOLUME_KEY`, `DOCKER_HOST` and the
  `--env-file` content).
- `$STATE/rc-<cmd>-<sub>` / `$STATE/rc-<cmd>` — when present, the double
  exits with that code instead of 0.
- `$STATE/proc-<name>` — presence makes `ps -C <name>` succeed.
- `$STATE/images/<name-with-/-and-:-each-mapped-to-_>` — content echoed by
  `podman images -q <name>`.
- `$STATE/version-count` — first `podman version` call fails (reexec-fix
  path), later calls print `podman version 99.0`.
- `RCLONE_FIXTURE_TGZ` — tgz copied by the rclone `copyto` double to the
  destination path.

The `sleep` double sleeps 0.2 s regardless of its argument (kills the
waiting_process delays); the `pkill` double only logs. The caddy double
prints `caddy double listening`, writes `proc-caddy` + `caddy-printed`
markers, then sleeps 30 s.

## Known limitations

- `.build-arg` values containing whitespace are word-split by the build
  script's `for ... in $(< envfile)` loop; the suite asserts current
  behavior only (no values with spaces in fixtures).
- `run_scenario` must NOT capture status with `( ... ) || status=$?`: the
  conditional context disables errexit inside the subshell and failed
  assertions pass silently. Use the `set +e; ( ... ); status=$?; set -e`
  form (see the comment in `functional-test.sh`).
- The quiet-mode caddy `> /dev/null` in the build script is inert (variable
  expansion never re-parses it as a redirect); `debug-log-level`
  characterizes this instead of asserting the intended behavior.

## Failure artifacts

On failure each scenario copies its output, state directory and workspace
listing into `_tests/.artifacts/<scenario>/` (gitignored) and prints the
path.

## L2 usage

```bash
make test-e2e            # core profile (6 scenarios) — the PR gate
make test-e2e-extended   # core + buildpack scenarios

bash _tests/imagebuilder-e2e.sh --list
E2E_ONLY=container-build-offcluster bash _tests/imagebuilder-e2e.sh
E2E_KEEP=1 bash _tests/imagebuilder-e2e.sh     # keep registry + artifacts
```

The suite fails fast with a diagnostic when the runner is not rootful:
the inner podman builds map the image's subuid range 200000-201000 via
`newuidmap`, which a rootless outer container cannot delegate (host user
subuid ranges do not cover it). This is a capability requirement, not a
skip: a green run must mean the real builds happened.

### L2 scenarios

Core: `container-build-offcluster`, `container-build-oncluster` (real caddy
proxy), `container-multi-ptype`, `tar-fetch-build` (real rclone S3 fetch →
real build), `container-build-failure` (broken Dockerfile → no manifest),
`chart-config` (`helm template`-rendered ConfigMap consumed by a real run).

Extended: `buildpack-build`, `buildpack-clear-cache` — real `pack build
--publish` against a minimal locally-built CNB builder (busybox stack +
no-op buildpack; no public builder images). The builder recipe is
empirically validated against the pack/lifecycle versions shipped in the
production image.

### L2 environment

| Variable | Default | Purpose |
|---|---|---|
| `PROFILE` | `core` | `core` or `extended` |
| `E2E_ONLY` | unset | Run one scenario |
| `E2E_KEEP` | `0` | Keep the registry and artifacts |
| `DEV_REGISTRY` | `registry.drycc.cc` | Registry prefix for the built image |
| `CODENAME` | `trixie` | Base image codename |
| `VERSION` | `git-<short SHA>` | Production image tag |

### Runner requirements

- **Rootful podman** (agent runs as root), cgroup v2, privileged containers.
- curl, bash, tar, helm (chart-config), unzip (S3 fallback server only).
- ≥4 vCPU / 8 GiB RAM / 20 GiB free SSD. Do not share the agent with
  `build-linux`/`chart` (nested builds are CPU/disk-IO sensitive).
- No kind, no kubectl.
- The e2e registry is plain HTTP on a free loopback port; the fixture
  `registries.conf` marks it insecure for the inner podman.

### Failure artifacts (L2)

On failure the scenario's `run.out`, `harness.out` and the scenario
directory (workspace listing, config dumps) are kept under the printed
`E2E_TMP` path; `E2E_KEEP=1` always preserves them. The registry container
is removed on exit unless kept.

### L1 ↔ L2 coverage mapping (doubles stay honest)

Every doubled CLI path in L1 has an L2 scenario exercising the real CLI on
the same script path:

| Double (L1) | Real CLI (L2) |
|---|---|
| podman login (both branches) | `container-build-offcluster`, `container-build-oncluster` |
| podman build/push | `container-build-offcluster`, `container-multi-ptype`, `container-build-failure` |
| podman images -q | `container-build-failure` (absence asserted) |
| caddy reverse-proxy | `container-build-oncluster` (real caddy in-image) |
| rclone config/lsd/copyto | `tar-fetch-build` (real rclone S3 fetch) |
| pack build (full argv) | `buildpack-build`, `buildpack-clear-cache` |
| ps -C / pkill / sleep | exercised implicitly by every L2 scenario |
| get_object script | `tar-fetch-extract` (L1, real script) + `tar-fetch-build` (L2, real S3) |

### Product observations surfaced by the suite (not fixed here)

- `prebuild` silently proceeds as root when `DRYCC_UID` is unset (gosu ""
  falls through); the k8s Job always sets it.
- `build:126-128`: the quiet-mode `> /dev/null` appended to `caddy_command`
  is a string, never re-parsed as a redirect — caddy output reaches the
  build log in quiet mode too (real caddy tolerates the stray args, so it
  is log noise only).
- `PACK_VOLUME_KEY` (build:195) is genuinely required: real pack warns
  "PACK_VOLUME_KEY is unset" and loses its volume cache without it.

