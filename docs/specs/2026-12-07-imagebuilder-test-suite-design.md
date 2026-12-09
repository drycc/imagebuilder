# Imagebuilder Test Suite Design

**Date:** 2026-12-07
**Status:** Implemented

## 1. Purpose

Give the imagebuilder component its first real test coverage: a functional
suite that verifies the build scripts' logic with command doubles, and a
real-run integration suite that exercises the actual image against real
podman, pack, caddy, rclone, and a real registry. The framework and process
mirror the drycc/controller `_tests` conventions (orchestrator script with
`--list`/`--only`, shared lib, Make targets, Woodpecker exec pipelines).

## 2. Why this suite exists

The component is three bash scripts and has effectively zero tests:

- `rootfs/imagebuilder/prebuild` — 7 lines: rshared mount, workspace chown,
  privilege drop via gosu.
- `rootfs/imagebuilder/build` — 205 lines: the entire build orchestration
  (podman service, registry login incl. caddy proxy branch, tarball fetch,
  container-mode multi-ptype builds, buildpack-mode pack invocation).
- `rootfs/usr/local/bin/get_object` — 18 lines: rclone S3 fetch with
  readiness retry.

`make test-functional` prints "Implement functional tests in _tests
directory". Only shellcheck runs today.

The component's own history shows where the risk lives. Recent fixes are all
runtime-integration bugs that shellcheck and doubles cannot catch:

- `fix: failed to reexec: Permission denied` (build, podman version retry)
- `fix(pack): PACK_VOLUME_KEY is unset` (build, buildpack mode)
- `fix(shell): check storage ready` (get_object, rclone retry)

And the changelog is dominated by toolchain bumps (pack 0.40.10, podman
5.7.0 → 6.1.4, rclone, caddy, yq) — upgrades whose breakage surface is
almost entirely runtime.

Organization-wide, nobody else covers this: the controller E2E design
(`docs/specs/2026-12-05-controller-e2e-design.md`) explicitly lists
"builder/imagebuilder" as a non-goal. If this repo does not verify its real
runtime, the git-push build path has no automated coverage anywhere.

## 3. Goals

- `make test` (style + functional) becomes real and stays fast enough to be
  the PR gate, running in the existing `test-linux` pipeline — which gains
  `pull_request` so PRs get the light gate (the same resolution controller
  adopted; confirmed by the owner 2026-12-07).
- `make test-e2e` builds the production image and runs the real entrypoint
  chain (`init-stack prebuild build`) in a privileged container against a
  real local registry, real inner podman builds, and a real S3 fetch.
- Both registry login branches are covered: `off-cluster` (direct) and the
  on-cluster caddy reverse-proxy branch.
- Every functional assertion is made through the scripts' real boundaries:
  argv recorded by doubles, files the scripts write, exit codes, and (L2)
  the registry's HTTP API and image store.
- Failures leave artifacts (build container logs, workspace listing,
  config dumps, registry catalog) so debugging does not require a local
  reproduction.
- The suite is self-contained in `_tests/` and runs on the same Woodpecker
  exec pool as controller's e2e (podman required; no kind, no kubectl).

## 4. Non-goals

- kind/Kubernetes e2e. The chart contains only a ConfigMap and a
  NetworkPolicy — no workload templates; the Job spec that invokes
  imagebuilder is owned by the controller/builder side. A kind cluster
  would add nested-container cost while testing, at most, a guessed Job
  manifest. Chart realism is covered cheaper by rendering the chart with
  `helm template` and feeding the ConfigMap output into a real run
  (scenario `chart-config`).
- The full `git push` user journey (builder → passport → controller →
  imagebuilder). That is a separate suite with different owners.
- Performance, HA, or upgrade-matrix testing.
- Proving pack/CNB itself or the CNB builder images; the suite proves
  imagebuilder's wiring of them.
- Go-style unit tests or rewriting the scripts into a library. The scripts
  stay as they are.

## 5. Anti-goals

- A suite that only re-asserts shellcheck findings.
- Offline template rendering presented as end-to-end coverage.
- A slow, flaky PR gate: the PR profile must stay in the low minutes.
- Product-script changes made only to make testing convenient (the chosen
  approach needs none).
- Coupling this repo's PR pipeline to unrelated component releases.

## 6. Constraints

Facts of the product that shape the design:

1. **Hardcoded container paths.** `build` reads
   `/etc/imagebuilder/{buildpacks,auths.json,registries.conf}` (chart
   ConfigMap mount) and copies `/opt/drycc/podman/etc/containers/*`. These
   are not writable on a non-root host, so the functional suite runs inside
   a container (the "test image"), not on the host.
2. **Privilege chain.** The entrypoint is
   `init-stack /imagebuilder/prebuild /imagebuilder/build`; `prebuild`
   performs `mount --make-rshared /`, chowns `/workspace`, then
   `exec gosu ${DRYCC_UID} build`. `build` therefore runs as uid 1001.
   The mount needs a privileged container; the rest does not.
3. **`ps -C <name>` process checks.** `waiting_process` polls
   `ps -C podman`/`ps -C caddy`. Since `ps -C` matches the process
   comm name (the interpreter for script doubles), `ps` itself must be a
   double whose answer comes from a state file that doubles for podman and
   caddy write.
4. **Exit trap.** `clean_before_exit` runs real `pkill -15` on caddy and
   podman plus `sleep 3`. In tests these must be doubles (pkill would kill
   developer processes; sleep would add ~seconds per scenario).
5. **HOME assumption.** `build` writes `~/.config/containers`,
   `~/.docker/config.json`, `~/.config/build-arg`. The harness must set
   `HOME` to the drycc home (`/home/drycc`) before invoking `prebuild`,
   and pre-create that directory owned by uid 1001, because the test
   container starts as root.
6. **Environment surface.** `DRYCC_STACK` (container|buildpack),
   `DRYCC_REGISTRY_LOCATION` (off-cluster or not), `DRYCC_REGISTRY_PROXY_HOST`,
   `IMAGE_NAME`, `TAR_PATH`, `DRYCC_DEBUG`, `DRYCC_STORAGE_*` (S3 creds,
   bucket, endpoint) are the entire control surface.
7. **Runner pool.** Woodpecker exec pool with podman (same pool family as
   controller's e2e agents). Nested podman builds are CPU/disk-IO
   sensitive: e2e must not share an agent with `build-linux`/`chart`.

## 7. Approaches

**A. Doubles on the host (no container).** Rejected: constraint 1 —
`/etc/imagebuilder` and `/opt/drycc/podman/...` are not constructable on a
non-root host, and the host lacks yq. It would also not exercise the gosu
privilege drop.

**B. Doubles inside a lightweight test image (chosen for the functional
layer).** `rootfs/Dockerfile.test` builds a test image from the same base
with jq/yq/gosu/procps/psmisc — a fraction of the prod image (no
podman/pack/caddy/rclone). The suite runs inside it, privileged when
available. Zero product-script changes, real yq/jq/tar/gosu/mount, and
`make test-functional` becomes real.

**C. Refactor scripts into a lib + main guard for direct function-level
testing.** Rejected for now: moving ~120 lines of production shell with no
safety net is the egg-before-chicken problem; B gives the safety net first.

**kind-based e2e (rejected for the integration layer).** See non-goals: the
chart has no workload templates and the Job contract lives in another repo.
A privileged `podman run` reproduces everything kind would provide here
(rshared mount, gosu, subuid ranges, real tools) at a fraction of the cost.

**Integration layer (chosen): privileged real run.** L2 runs the built
production image with `podman run --privileged --network host`, a real
local registry container, real inner `podman build`/`push`, real caddy
proxy, and a real S3 fetch. This is the layer that would have caught all
three historical bugs listed in §2.

## 8. Design

### 8.1 File layout

```
_tests/
  README.md                 usage, scenarios, env table (controller style)
  lib.sh                    shared helpers: log/warn/fail, wait_for, doubles factory
  functional-test.sh        L1 orchestrator: scenarios, runs inside test image
  imagebuilder-e2e.sh       L2 orchestrator: --list/--only, PROFILE core|extended
  fixtures/
    apps/                   tiny Dockerfile apps (default, multi-ptype, broken, tarball)
    etc/                    /etc/imagebuilder fixture set (buildpacks, auths.json,
                            registries.conf) rendered from chart values
rootfs/Dockerfile.test      L1 test image (base + jq/yq/gosu/procps/psmisc + drycc user)
.woodpecker/e2e-linux.yml   L2 pipeline (separate e2e agent label)
```

`lib.sh` intentionally does not enable `set -e`; the orchestrators own shell
options, mirroring controller's `e2e_lib.sh`.

### 8.2 Layer 1 — functional suite (doubles, in-container)

**Test image** (`rootfs/Dockerfile.test`): same base and codename; installs
jq, yq, gosu, procps, psmisc; creates the `drycc` user/group with the same
uid/gid and subuid ranges as prod; creates `/etc/imagebuilder/` (empty;
fixtures written per scenario by the harness running as root) and
`/opt/drycc/podman/etc/containers/` with one fixture file so the
`cp -rf .../containers/*` glob succeeds.

**Invocation:** `podman run --privileged --rm -v $REPO:/test -w /test
${IMAGE}.test bash /test/_tests/functional-test.sh`. If `mount
--make-rshared /` fails at runtime (runner without privileged support), the
harness sets `SKIP_PREBUILD=1`: the three privilege-dependent prebuild
scenarios report SKIP and `build` is invoked directly through `gosu` with
`HOME` preset. The pipeline
never goes red for a capability the runner lacks; privileged-capable
runners get full coverage.

**Doubles protocol.** The harness creates `$E2E_TMP/doubles/` (mode 0777,
writable by uid 1001) and `$E2E_TMP/state/` (0777), prepends the doubles
dir to `PATH`, and runs `prebuild build` with the scenario's env and
workspace. Doubles:

| Double | Behavior |
|---|---|
| `podman` | Appends full argv to `calls.log`. `version` fails on first invocation, succeeds after (reexec-fix path). `system service --time 0` writes `state/proc-podman`. `info -f ...` prints a socket path. `images -q` prints `state/images-<name>` content if present, else empty. `build`/`push`/`login` exit with `state/rc-podman-*` if set, else 0. |
| `pack` | Appends argv; dumps `PACK_VOLUME_KEY` and `--env-file` contents into the log; rc configurable. |
| `caddy` | `reverse-proxy --from :PORT --to HOST` writes `state/proc-caddy`, prints a startup line (visible only when the script's non-debug redirect does not swallow it); rc configurable. |
| `rclone` | `config create` records env-derived config args; `lsd` rc configurable (storage not ready); `copyto` writes the fixture tgz to the destination so the real `tar -xzf` extracts it. |
| `ps` | `ps -C <comm>` succeeds iff `state/proc-<comm>` exists. |
| `pkill` | Records signal + name; exit 0. |
| `sleep` | Records duration; returns instantly. |

Real tools inside the container: bash, yq, jq, gosu, mount, tar, awk, find,
grep, install. `get_object` runs as the real script against the rclone
double.

**Scenarios (L1, 26):**

| # | Scenario | Asserts |
|---|---|---|
| 1 | `prebuild-drops-privileges` | `prebuild id` → uid/gid 1001 through gosu |
| 2 | `prebuild-image-default` | image-provided `DRYCC_UID`/`DRYCC_GID` defaults drop to uid/gid 1001 without harness env |
| 3 | `prebuild-mount-rshared` | `mount --make-rshared /` succeeded (privileged runner) |
| 4 | `prebuild-requires-drycc-uid` | missing `DRYCC_UID` or `DRYCC_GID` fails before mounting with a specific error |
| 5 | `build-container-default` | off-cluster login (creds, host, `--tls-verify=false`); `podman build . -f Dockerfile --tag $IMAGE_NAME --network host`; push; `system service` started |
| 6 | `build-container-failure` | build rc≠0 → script exits nonzero; push never called |
| 7 | `build-container-skip-existing` | `images -q` non-empty, no `.drycc` → no build at all |
| 8 | `podman-service-wait` | `system service --time 0` invoked; podman proc state present → proceeds; absent → exit 1 |
| 9 | `registries-config` | `registries.conf` installed to `~/.config/containers/`; `auths.json` → `~/.docker/config.json` (`REGISTRY_AUTH_FILE` exported); containers dir copied |
| 10 | `exit-trap-cleanup` | normal and failing exits both `pkill -15 caddy` + `pkill -15 podman` |
| 11 | `build-container-buildarg` | `.build-arg` lines become `--build-arg k=v` on the build |
| 12 | `build-container-multiptype` | `.drycc` with web+worker → images `$IMAGE_NAME` and `$IMAGE_NAME-worker`; ptype build args parsed from yaml `build.arg`; default build skipped |
| 13 | `build-container-dockerfile-key` | yaml `build.docker` → `-f <custom>` |
| 14 | `get-object-success` | rclone config from `DRYCC_STORAGE_*` env; no retry; `copyto` with bucket/TAR_PATH |
| 15 | `get-object-waits-for-storage` | `lsd` fails → waiting message + `sleep 9` + copyto still runs |
| 16 | `tar-fetch-extract` | `TAR_PATH` → copyto fetched fixture; real tar extracted into `/workspace`; `TAR_PATH` unset → no fetch |
| 17 | `registry-oncluster-proxy` | caddy started `--from :PORT --to HOST`; login to proxy host:port |
| 18 | `registry-proxy-required` | on-cluster without `DRYCC_REGISTRY_PROXY_HOST` → immediate error exit |
| 19 | `caddy-start-failure` | no `proc-caddy` state → exit 1 (fast via sleep double) |
| 20 | `debug-log-level` | with `DRYCC_DEBUG`, caddy double's stdout is visible in the build log (not redirected); without, absent; three rounds |
| 21 | `pack-builder-config` | platform builder from `/etc/imagebuilder/buildpacks` uses `--trust-builder` without `--lifecycle-image`; workspace `.pack-builder` is ignored |
| 22 | `buildpack-command` | full pack argv: `--builder`, `--trust-builder`, `--publish`, `--cache-image <base>:cache`, `--tag <base>:latest`, `--env DRYCC_APP=<app>`, `--docker-host $DOCKER_HOST` (from `podman info`), `--env-file` with `.build-arg` contents, `--network host`, `--default-process web`, `--previous-image :latest`; `PACK_VOLUME_KEY=<app>` exported |
| 23 | `buildpack-project-buildpacks-rejected` | non-empty `build.buildpacks` in `project.toml` fails before pack; an empty list is allowed |
| 24 | `buildpack-clear-cache` | `.clear-cache` → `--clear-cache` |
| 25 | `buildpack-verbose` | `DRYCC_DEBUG` set → `--verbose` |
| 26 | `buildpack-failure` | pack rc≠0 → nonzero exit |

Known limitation (documented, not tested as supported): `build_arg` values
containing whitespace are word-split by the `for ... in $(< envfile)` loop;
the suite asserts the current behavior only.

**Make wiring:**

```make
SHELL_SCRIPTS = $(wildcard _scripts/*.sh) rootfs/usr/local/bin/* \
                rootfs/imagebuilder/* $(wildcard _tests/*.sh)

podman-build-test: check-podman
	podman build --build-arg CODENAME=${CODENAME} -t ${IMAGE}.test -f rootfs/Dockerfile.test rootfs

test-functional: podman-build-test
	podman run --privileged --rm -v ${CURDIR}:/test -w /test ${IMAGE}.test \
	  bash /test/_tests/functional-test.sh
```

`check-podman` is added (controller parity). `test: test-style
test-functional` stays as-is; `test-style` keeps the existing go-dev
shellcheck and gains `_tests/*.sh`. The existing `test-linux` pipeline runs
`make test` unchanged.

### 8.3 Layer 2 — real-run integration (privileged podman, no kind)

`_tests/imagebuilder-e2e.sh` mirrors controller-e2e.sh: `--list`, `--only`,
`PROFILE=core|extended`, `E2E_KEEP=1`, colored `log/warn/fail`,
`wait_for`, artifacts directory, and a scenarios registry.

**Environment per run:**

- Build the production image (`make podman-build`, tag
  `$DEV_REGISTRY/drycc/imagebuilder:$VERSION`).
- Start a disposable local registry container
  (`docker.io/library/registry:2`, random host port, `--network host`
  semantics via port publish) and pre-push a base image (busybox) into it.
  Inner `podman build` uses `FROM 127.0.0.1:<port>/library/busybox` —
  podman treats 127.0.0.0/8 registries as insecure, so no TLS config is
  needed; this also exercises the real `registries.conf` path.
- S3 fixture: `rclone serve s3` from the host over a fixture directory
  (rclone is a prod dependency; if the exec agent lacks the binary, the
  script installs it to `$E2E_TMP/bin`, as controller does for kind).
  Fallback: a MinIO container. Implementer's call, documented in
  `_tests/README.md`.
- Workspace: bind-mounted fixture app; `/etc/imagebuilder` bind-mounted
  from `_tests/fixtures/etc/` — for scenario `chart-config`, that content
  is produced by `helm template charts/imagebuilder` (ConfigMap keys
  `buildpacks`, `registries.conf`, `auths.json`), asserting the chart's
  render is actually consumable.
- Run the real entrypoint: `podman run --privileged --network host -e
  HOME=/home/drycc -e <scenario env> -v workspace:/workspace -v
  fixtures:/etc/imagebuilder:ro ${IMAGE}` (the image's ENTRYPOINT chain
  does the rest).
- Assertions via the registry's HTTP API (`/v2/<name>/manifests/<tag>`),
  exit codes, pushed tag lists, and files left in the workspace.

**Core scenarios (PR gate):**

| # | Scenario | Asserts |
|---|---|---|
| 1 | `container-build-offcluster` | real login, real inner build+push; manifest+tag present in local registry |
| 2 | `container-build-oncluster` | caddy proxy branch: login through `127.0.0.1:<proxy-port>`, push lands in registry behind proxy |
| 3 | `container-multi-ptype` | `.drycc` web+worker → two tags in registry |
| 4 | `tar-fetch-build` | real `get_object` against the S3 fixture, real tar extract, then a real build of the fetched app |
| 5 | `container-build-failure` | broken Dockerfile → nonzero exit; registry has no new tag |
| 6 | `chart-config` | `helm template`-rendered ConfigMap content consumed by a real run (registries.conf lands in `~/.config/containers`) |

**Extended scenarios (push/tag/cron):**

| # | Scenario | Asserts |
|---|---|---|
| 7 | `buildpack-build` | real `pack build --publish` with a minimal locally-created CNB builder; `$IMAGE`, `:cache`, `:latest` tags in registry |
| 8 | `buildpack-clear-cache` | rerun with `.clear-cache` succeeds |

The minimal CNB builder (lifecycle + one no-op buildpack, small stack
images) is built by the harness once per run and loaded into the inner
podman; it proves imagebuilder's pack wiring without pulling a ~1 GiB
public builder. Exact recipe is left to the implementer; the constraint is
"no dependency on public CNB builder images at runtime".

**Make targets:**

```make
test-e2e:
	PROFILE=core bash _tests/imagebuilder-e2e.sh
test-e2e-extended:
	PROFILE=extended bash _tests/imagebuilder-e2e.sh
```

### 8.4 CI wiring

New `.woodpecker/e2e-linux.yml`, modeled on controller's:

```yaml
labels:
  type: e2e          # dedicated e2e agent; do not share with build-linux/chart
steps:
- e2e-smoke:    bash _tests/imagebuilder-e2e.sh (PROFILE=core)
                when: pull_request, push, tag, cron
- e2e-extended: PROFILE=extended
                when: push, tag, cron
depends_on: [test-linux]
```

**Runner requirements:** **rootful podman** (agent process runs as root —
confirmed by the owner, 2026-12-07; `mount --make-rshared /` and the inner
subuid-mapped builds depend on it), cgroup v2, privileged containers,
curl, tar, bash, helm (for `chart-config`), ≥4 vCPU / 8 GiB / 20 GiB free
SSD. No kind, no kubectl.

**`test-linux` trigger addition:** `test-linux.yml` gains `pull_request`
(one line, in `when.event`), mirroring controller's implemented resolution.
This is the only change to an existing pipeline file; `make test` itself is
unchanged.

The L2 suite begins with a capability check (attempt the rshared mount) and
fails fast with a clear diagnostic if the agent turns out not to be
rootful — a misconfigured agent should produce a readable failure, not a
mysterious inner-build error.

### 8.5 Failure artifacts

On failure both layers dump into `$E2E_TMP`: the build container's full
log, workspace listing, `~/.config/containers`, `~/.docker/config.json`,
doubles call log, inner podman image list, and the registry catalog/tags.
`E2E_KEEP=1` preserves the directory; the failure message prints its path.
Controller's diagnostics-dump conventions are reused.

## 9. Product changes

None to `prebuild`, `build`, or `get_object`. Changes are additive only:
`rootfs/Dockerfile.test`, `_tests/` content, Makefile targets, one new
Woodpecker file (`e2e-linux.yml`), a one-line trigger addition to
`test-linux.yml` (`pull_request`, per the owner's decision), and
`_tests/README.md` documentation.

## 10. Left to the builder

- Exact double implementations and the state/rc file naming scheme.
- Fixture apps and the fixture tgz contents.
- `rclone serve s3` flag details (auth key configuration) vs MinIO choice.
- The minimal CNB builder recipe (lifecycle version pinned, stack images
  from the local registry, no-op buildpack).
- How `functional-test.sh` reports SKIP for prebuild scenarios on
  non-privileged runners.
- Registry readiness polling specifics and port allocation.

## 11. Validating the suite itself

- `_tests/functional-test.sh --list` smoke check (controller parity).
- A deliberately broken scenario (double expecting the wrong argv) must
  fail the suite — self-check that assertions bite.
- L2: `E2E_ONLY=container-build-offcluster` on a dev machine is the
  documented first-run smoke.

## 12. Risks

| Risk | Mitigation |
|---|---|
| Nested podman flakiness on shared agents | dedicated `type: e2e` label; agents confirmed rootful by the owner; fail-fast capability check names the misconfiguration; retry once per scenario |
| `test-linux` agents may not allow `--privileged` | functional suite degrades to SKIP for prebuild scenarios instead of failing |
| registry:2 / busybox pulls from docker.io on restricted agents | pre-pull and retag at harness start; single retry |
| Extended buildpack scenario weight | extended only on push/tag/cron; local minimal builder instead of public ones |
| Doubles drift from real CLI behavior | L2 runs the real CLIs on the same paths; doubles only cover what L2 also covers for real |
