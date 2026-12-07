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
  L2 section below (added with the e2e suite).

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
