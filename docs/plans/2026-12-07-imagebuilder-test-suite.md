# Imagebuilder Test Suite Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give imagebuilder its first real test coverage: an in-container functional suite with command doubles (L1, wired into `make test`) and a real-run privileged integration suite (L2, new `make test-e2e` + Woodpecker pipeline).

**Architecture:** L1 runs `_tests/functional-test.sh` inside a lightweight `Dockerfile.test` image (base + jq/yq/gosu/procps/psmisc), invoking the real `prebuild`/`build`/`get_object` scripts with PATH doubles for every external command (podman, pack, caddy, rclone, ps, pkill, sleep). L2 runs the production image via `podman run --privileged --network host` against a real `registry:2`, a real `rclone serve s3` fixture, and real inner podman builds. Both orchestrators follow the controller `_tests` conventions (`--list`/`--only`, shared `lib.sh` without `set -e`, `E2E_KEEP`).

**Tech Stack:** bash (shellcheck-clean), podman (rootful on e2e agents), registry:2, rclone, pack/CNB (extended only), helm (chart-config only), Woodpecker exec pipelines.

**Spec:** `docs/specs/2026-12-07-imagebuilder-test-suite-design.md` — the plan argues from the spec; executors read both.

## Global Constraints

- **Zero changes** to `rootfs/imagebuilder/prebuild`, `rootfs/imagebuilder/build`, `rootfs/usr/local/bin/get_object`. Read them before each task that asserts on their behavior.
- Controller conventions: orchestrators own `set -Eeuo pipefail`; `lib.sh` never enables `set -e`; CLI supports `--list` / `--only <name>`; env vars `PROFILE`, `E2E_ONLY`, `E2E_KEEP`; colored `log`/`warn`/`fail`.
- Test image: `FROM registry.drycc.dev/drycc/base:${CODENAME}`, adds only `install-packages procps psmisc` and `install-stack` of jq `1.8.2`, yq `4.54.1`, gosu `1.20` (versions copied from prod `rootfs/Dockerfile`). Creates `drycc` user uid/gid 1001 with subuid/subgid `200000-201000`.
- The build script reads `/etc/imagebuilder/buildpacks` **unconditionally** (build:107) and copies `/opt/drycc/podman/etc/containers/*` (build:81, glob must match). Every test environment provides both: the test image bakes defaults; L2 mounts fixtures; scenarios may overwrite as root.
- `build` runs as uid 1001 via gosu; gosu does not reset `HOME`, so the harness sets `HOME` per scenario to a dir owned by 1001. `DRYCC_UID=1001` and `DRYCC_GID=1001` are set except in `prebuild-image-default`, which deliberately relies on the image's ENV defaults.
- The podman alias (build:11) prefixes every double invocation with `--log-level error --cgroup-manager=cgroupfs --events-backend file`.
- All `_tests/*.sh` must pass `shellcheck` (they join `SHELL_SCRIPTS`).
- Commit style follows repo history: conventional commits with scope, e.g. `test(functional): add buildpack scenarios`.
- `CODENAME` and `DEV_REGISTRY` are Woodpecker-injected secrets and are required; the Makefile declares no default for either, so a missing value fails the build instead of silently selecting a base image or registry.
- Local verification baseline: this machine has rootless podman, jq, rclone, bash; yq/pack/caddy are absent — that is fine, L1 needs none of them on the host and L2 tasks may be verified on the CI-shaped runner when a local prerequisite is missing.

## Review Focus

The "software" here is the test suite itself. Failure modes most likely to bite a person relying on it, each pinned to a test in the owning task:

1. **False-pass scenarios** — a scenario that asserts nothing meaningful turns the suite green while the product regresses. Every scenario asserts the build exit code AND at least one positive fact (a specific line in a calls log / a file's content). Task 6 proves assertions bite by flipping one and requiring the suite to fail.
2. **Doubles drift from real CLIs** — L1 accepts an argv the real CLI rejects. Every double path (podman login/build/push, caddy proxy, rclone copyto, pack) has an L2 scenario exercising the real CLI on the same script path; the mapping table lives in `_tests/README.md` (Task 10).
3. **Non-privileged runner turns PRs red** — Task 1 includes a forced `SKIP_PREBUILD=1` run proving all scenarios pass with the three privilege-dependent prebuild scenarios skipped, never failed.
4. **Host port collisions in L2** (`--network host`, caddy binds host ports, registry on 127.0.0.1) — the harness allocates free ports with a probe; Task 8 runs multiple host-network scenarios back-to-back in the core profile, proving port hygiene.
5. **Background-process/assert races** — caddy and the podman service run as background jobs while the harness reads logs. The sleep double sleeps 0.2 s for real; the caddy double writes a marker file after printing; scenario `debug-log-level` (Task 4) waits for the marker before reading the log and is run three times to prove stability.

---

### Task 1: Test image, L1 harness skeleton, prebuild scenarios

**Files:**
- Create: `rootfs/Dockerfile.test`
- Create: `_tests/lib.sh`
- Create: `_tests/functional-test.sh`
- Modify: `Makefile`
- Modify: `.gitignore`

**Interfaces:**
- Produces: `make podman-build-test` (builds `${IMAGE}.test`), `make test-functional` (privileged run of the suite), `check-podman` target.
- Produces (lib.sh, used by every later task): `log`, `warn`, `fail`, `wait_for <timeout> <cmd...>`, `assert_eq <expected> <actual> <label>`, `assert_contains <needle> <file> <label>`, `assert_not_contains <needle> <file> <label>`, `assert_file_contains` (same as assert_contains), `assert_exit_zero <label>` style helpers, plus globals `E2E_TMP`, `SCEN`, `WORKSPACE`, `SCEN_HOME`, `STATE`, `DOUBLES`, `DOUBLES_STATE`.
- Produces (functional-test.sh): scenario registry `SCENARIOS=(...)`, `scenario_<name>` functions run in subshells by `run_scenario <name>`, `--list` / `--only` CLI, exit code = number of failed scenarios, `SKIP` outcome distinct from `PASS`/`FAIL`.

- [ ] **Step 1: Write `rootfs/Dockerfile.test`**

Model on prod `rootfs/Dockerfile` but without podman/pack/caddy/rclone. Key requirements: `ARG CODENAME`, base `registry.drycc.dev/drycc/base:${CODENAME}`; `install-packages procps psmisc`; `install-stack` jq/yq/gosu at the pinned versions; `groupadd`/`useradd` drycc uid/gid 1001; `usermod --add-subuids 200000-201000 --add-subgids 200000-201000 drycc`; create `/etc/imagebuilder/` containing a default `buildpacks` file (content: `registry.drycc.dev/drycc/buildpacks:trixie`) and `/opt/drycc/podman/etc/containers/registries.conf` (content: `unqualified-search-registries = ["registry.drycc.dev"]`); `chown -R 1001:1001 /home/drycc`; prod's cleanup block (rm /usr/share/doc etc. + `mkdir -p /usr/share/man/man{1..8}`); `ADD . /`; `WORKDIR /workspace`. Note: `rootfs/.dockerignore` excludes `Dockerfile.*` from the context — that is fine, the test Dockerfile does not need to exist inside the image.

- [ ] **Step 2: Write `_tests/lib.sh`**

Helpers listed in Interfaces, controller style (no `set -e`, colored output, `fail` prints then `exit 1`). `assert_eq`/`assert_contains` print expected vs actual on mismatch. L1-only helpers for this task: `new_scenario_env <name>` — creates `$E2E_TMP/<name>/{workspace,home,state}` (workspace+home `chown 1001:1001`, state dir mode 0777), copies nothing (fixtures are a later concern), and exports nothing (returns via the globals `WORKSPACE`, `SCEN_HOME`, `STATE`). `run_prebuild <command...>` — runs `/imagebuilder/prebuild "$@"` as root with `HOME`, `DRYCC_UID`, `DRYCC_GID` set, output captured to `$E2E_TMP/$SCEN.out`, rc captured in `BUILD_RC`. Privilege probe `can_mount_rshared` — returns 0 if `mount --make-rshared /` succeeds as root (leave it shared; harmless in a disposable container), non-zero otherwise; result cached in `SKIP_PREBUILD` (env override honored: `SKIP_PREBUILD=1` forces the degraded path).

- [ ] **Step 3: Write `_tests/functional-test.sh`**

Orchestrator: `set -Eeuo pipefail`; source `lib.sh`; `SCENARIOS=(prebuild-drops-privileges prebuild-image-default prebuild-mount-rshared prebuild-requires-drycc-uid)`; `--list` prints one name per line; `--only <name>` selects; each scenario runs in a subshell, failures counted; summary line `N passed, M skipped, K failed`; exit with K. Also: PATH assembly for the in-container run — source every `/opt/drycc/*/profile.d/*.sh` found (mimics `init-stack`), then prepend `$DOUBLES` (empty for now; Task 2 installs doubles there). `scenario_prebuild_drops_privileges`: `run_prebuild id` → assert `BUILD_RC` 0 and `$SCEN.out` contains `uid=1001`; SKIP (not FAIL) when `SKIP_PREBUILD=1` (mount would fail first). `scenario_prebuild_image_default`: do not export the UID/GID from the harness and prove the image defaults still produce uid/gid 1001. `scenario_prebuild_mount_rshared`: SKIP when probe fails; otherwise `run_prebuild true` → assert `BUILD_RC` 0. `scenario_prebuild_requires_drycc_uid`: independently unset each variable and assert a specific fail-fast error before the mount. Print SKIP reasons with `warn`.

- [ ] **Step 4: Wire the Makefile**

Provide no `CODENAME` or `DEV_REGISTRY` default in the Makefile: both are Woodpecker-injected secrets and required. Add `check-podman` (copy controller's shape); add `podman-build-test: check-podman` building `-t ${IMAGE}.test -f rootfs/Dockerfile.test rootfs` with `--build-arg CODENAME` and `--build-arg DEV_REGISTRY`; replace the `test-functional` placeholder body with the privileged run `podman run --privileged --rm -e DEV_REGISTRY -e CODENAME -v ${CURDIR}:/test -w /test ${IMAGE}.test bash /test/_tests/functional-test.sh` (the in-container suite derives its expected platform builder from those two variables), declaring `test-functional: podman-build-test`; append `$(wildcard _tests/*.sh)` to `SHELL_SCRIPTS`; add `test-e2e`/`test-e2e-extended` targets (referenced in Task 7's verification): `PROFILE=core bash _tests/imagebuilder-e2e.sh` / `PROFILE=extended ...`; update `.PHONY`.

- [ ] **Step 5: Update `.gitignore`**

Add `_tests/.artifacts/` (L1 writes per-scenario logs and copies of state there on failure; host-visible because the repo is mounted at `/test`).

- [ ] **Step 6: Build and run, verify both paths**

Run: `DEV_REGISTRY=registry.drycc.dev make podman-build-test` — expect a successful build (first build pulls the base and stacks; several minutes).
Run: `make test-functional` — expect: on this rootless-podman machine either full PASS or the three privilege-dependent prebuild scenarios SKIP via the probe (mount denied under rootless), exit 0, summary line printed.
Run: `SKIP_PREBUILD=1 make test-functional` — expect the SKIP path taken deterministically: 0 failed, 3 skipped (proves Review Focus #3).
Run: `make test-style` — shellcheck passes including the two new `_tests/*.sh` (needs `DEV_REGISTRY` for the go-dev image).
Run: `_tests/functional-test.sh --list` directly on the host — prints all four scenario names (smoke of the CLI; the script must be runnable far enough to list without the container).

- [ ] **Step 7: Commit**

```bash
git add rootfs/Dockerfile.test _tests/lib.sh _tests/functional-test.sh Makefile .gitignore
git commit -m "test(functional): add test image and L1 harness skeleton"
```

### Task 2: Core doubles protocol + container-mode core scenarios

**Files:**
- Modify: `_tests/lib.sh` (doubles factory)
- Modify: `_tests/functional-test.sh` (scenarios, registry)
- Create: `_tests/fixtures/apps/container-default/Dockerfile`
- Create: `_tests/fixtures/etc/registries.conf`, `_tests/fixtures/etc/auths.json`

**Interfaces:**
- Consumes: Task 1's orchestrator, globals, `new_scenario_env`, `run_prebuild`.
- Produces: `install_doubles` — writes executables into `$DOUBLES` and expects `$STATE` (0777); doubles locate state via `$DOUBLES_STATE` (harness exports `DOUBLES_STATE=$STATE` when invoking the scripts). State/log conventions every later task relies on:
  - `$STATE/calls-<cmd>.log` — one argv element per line, appended by every double (`podman`, `pack`, `caddy`, `rclone`, `pkill`, `sleep`).
  - `$STATE/proc-<name>` — presence means `ps -C <name>` succeeds.
  - `$STATE/rc-<cmd>-<sub>` — when present, the double for `<cmd>`'s subcommand `<sub>` exits with that code instead of 0 (e.g. `rc-podman-build`, `rc-podman-push`, `rc-pack`, `rc-caddy`, `rc-rclone-lsd`).
  - `$STATE/images/<name-with-/-and-:-replaced-by-__>` — content echoed by the `podman images -q <name>` double; absent → empty output.
  - `$STATE/version-count` — incremented by each `podman version` double call; the **first** call exits 1 silently, later calls exit 0 printing `podman version 99.0` (build:97's reexec-fix path).
  - `$STATE/podman-socket` — path echoed by the `podman info -f ...` double (default content `/run/podman/podman.sock`).
- Produces: `run_build` — the standard scenario entry: `new_scenario_env`, copy given fixture dir into `$WORKSPACE`, `install_doubles`, export the full scenario env (`HOME`, `DRYCC_UID/1001`, `DRYCC_GID/1001`, `PATH` with `$DOUBLES` first, `DOUBLES_STATE`, `DRYCC_STACK=container`, `DRYCC_REGISTRY_LOCATION=off-cluster`, `DRYCC_REGISTRY_USERNAME=e2e-user`, `DRYCC_REGISTRY_PASSWORD=e2e-pass`, `DRYCC_REGISTRY_HOST=registry.example.com:5000`, `IMAGE_NAME=registry.example.com:5000/drycc/testapp:git-abc123`), then invoke `/imagebuilder/prebuild /imagebuilder/build` (or `gosu 1001 /imagebuilder/build` directly when `SKIP_PREBUILD=1`, after the harness chowns the workspace itself), capture output to `$E2E_TMP/$SCEN.out` and rc in `BUILD_RC`.
- Produces: doubles `podman`, `ps`, `pkill`, `sleep`. `ps -C <comm>` succeeds iff `$STATE/proc-<comm>` exists (the double must also handle `ps` invocations without `-C` by execing the real `/usr/bin/ps`; only the `-C` form is intercepted). `pkill <args>` logs and exits 0. `sleep` logs its argument then runs real `/usr/bin/sleep 0.2` (never the requested duration; 0.2 s removes background-start races, Review Focus #5).
- `podman` double subcommands: `version` (counter behavior above), `system service --time 0` (writes `$STATE/proc-podman`, exits 0), `info` (prints socket), `login`/`build`/`push` (log; rc from `rc-podman-<sub>` if present), `images -q <name>` (state file echo). Every double writes **two** logs: `calls-<cmd>.log` — one line per invocation, argv space-joined (this is what scenarios assert against; strip the fixed alias prefix `--log-level <lvl> --cgroup-manager=cgroupfs --events-backend=file` with a `sed` in the assert helper) — and `calls-<cmd>.log.detail` — one argv element per line (for debugging only).

- [ ] **Step 1: Write the fixtures**

`_tests/fixtures/apps/container-default/Dockerfile`: `FROM registry.example.com:5000/library/busybox` + `RUN touch /ok` + `CMD ["/bin/true"]` (never executed; the double only logs). `registries.conf`: `unqualified-search-registries = ["registry.example.com:5000"]`. `auths.json`: minimal `{"auths": {"registry.example.com:5000": {"auth": "ZWUyZS11c2VyOmUyZS1wYXNz"}}}` (base64 of `e2e-user:e2e-pass`).

- [ ] **Step 2: Implement `install_doubles` and `run_build` in lib.sh; register scenarios in functional-test.sh**

Scenarios to add (assertions on `$STATE/calls-podman.log`, `$SCEN.out`, `BUILD_RC`, `$SCEN_HOME`):

- `build-container-default` (fixture container-default): rc 0; call order — `version`, `version`, `system service --time 0`, `login --username e2e-user --password e2e-pass registry.example.com:5000 --tls-verify=false`, `build . -f Dockerfile --tag $IMAGE_NAME --network host`, `push $IMAGE_NAME --tls-verify=false`; `$SCEN.out` contains `podman version 99.0` (the visible retry); `$SCEN.out` does NOT contain `failed`.
- `build-container-failure`: same fixture plus `$STATE/rc-podman-build=1` → `BUILD_RC` nonzero; log contains the `build` call and does NOT contain `push`.
- `build-container-skip-existing`: fixture plus `$STATE/images/registry.example.com__5000_drycc_testapp` containing `sha256-abc` → rc 0; log contains `login` and `images -q`; no `build` call.
- `podman-service-wait`: remove the `proc-podman` write (add `$STATE/rc-podman-service=1` so the service double exits without writing state) → `BUILD_RC` nonzero; `$SCEN.out` contains `Process podman failed`; no `login`.
- `registries-config`: copy `_tests/fixtures/etc/{registries.conf,auths.json}` over `/etc/imagebuilder/` as root before running → rc 0; `$SCEN_HOME/.config/containers/registries.conf` content equals the fixture; `$SCEN_HOME/.docker/config.json` content equals the fixture.
- `exit-trap-cleanup`: default fixture → rc 0 and `$STATE/calls-pkill.log` contains `caddy` and `podman` lines; a second run with `rc-podman-build=1` → rc nonzero and the same two pkill lines.

- [ ] **Step 3: Run and verify**

Run: `make test-functional` — expect all scenarios PASS (or prebuild SKIP path still consistent: scenarios run build via gosu directly), exit 0.
Run: `bash -c 'sed -i s/registry.example.com:5000/WRONGHOST/ _tests/fixtures/etc/registries.conf && make test-functional; git checkout _tests/fixtures/etc/registries.conf'` — expect `registries-config` to FAIL (proves the assertion reads the real file, not a constant).

- [ ] **Step 4: Commit**

```bash
git add _tests/lib.sh _tests/functional-test.sh _tests/fixtures
git commit -m "test(functional): add doubles protocol and container-mode core scenarios"
```

### Task 3: rclone double + build-arg / ptype / tar scenarios

**Files:**
- Modify: `_tests/lib.sh` (rclone double)
- Modify: `_tests/functional-test.sh`
- Create: `_tests/fixtures/apps/container-buildarg/.build-arg` and Dockerfile (reuse container-default Dockerfile)
- Create: `_tests/fixtures/apps/container-multiptype/` (`.drycc/web.yaml`, `.drycc/worker.yaml`, `dockerfiles/web/Dockerfile`, `dockerfiles/worker/Dockerfile`, no root Dockerfile)
- Create: `_tests/fixtures/apps/tarball-src/` (Dockerfile + a marker file, packed at runtime)

**Interfaces:**
- Consumes: Task 2's `run_build`, state conventions, `calls-<cmd>.log`.
- Produces: `rclone` double: `config create ... --no-output` (log argv; relevant env `DRYCC_STORAGE_*` not needed here — they arrive as argv), `lsd storage:` (rc from `$STATE/rc-rclone-lsd`, default 0), `copyto <src> <dst>` (log argv; copy `$RCLONE_FIXTURE_TGZ` to `<dst>` when that env var is set). New lib helper `pack_fixture_tgz <src-dir>` → tgz path set as `RCLONE_FIXTURE_TGZ` in the scenario env.
- Produces: fixture yaml shapes (used again by L2 Task 8): `web.yaml` = `ptype: web` + `build: {docker: dockerfiles/web, arg: {PTYPE_ARG: "1"}}`; `worker.yaml` = `ptype: worker` + `build: {docker: dockerfiles/worker}`.

- [ ] **Step 1: Add scenarios**

- `get-object-success`: run `/usr/local/bin/get_object` directly (not via build) with `DRYCC_STORAGE_ACCESSKEY=key` `DRYCC_STORAGE_SECRETKEY=secret` `DRYCC_STORAGE_ENDPOINT=http://s3.example.com` `DRYCC_STORAGE_PATH_STYLE=true` `DRYCC_STORAGE_BUCKET=bucket` `TAR_PATH=apps/app.tgz` `HOME=$SCEN_HOME` `PATH=$DOUBLES:...` → rc 0; `calls-rclone.log` has `config`, `create`, `storage`, `s3`, `provider=Other`, `access_key_id=key`, `secret_access_key=secret`, `endpoint=http://s3.example.com`, `force_path_style=true`, and `copyto storage:bucket/apps/app.tgz /tmp/app.tgz`; `$SCEN.out` does NOT contain `waiting for object storage`.
- `get-object-waits-for-storage`: `$STATE/rc-rclone-lsd=1` → `$SCEN.out` contains `waiting for object storage to become ready...`; `calls-sleep.log` contains `9s`; `copyto` still called; rc 0.
- `build-container-build-arg`: `.build-arg` containing `FOO=bar` and `BAZ=qux` → the `build` call line contains `--build-arg FOO=bar --build-arg BAZ=qux` (order follows file order).
- `build-container-multi-ptype`: two `build` calls with `--tag $IMAGE_NAME --network host -f dockerfiles/web --build-arg PTYPE_ARG=1` and `--tag $IMAGE_NAME-worker --network host -f dockerfiles/worker`; `$SCEN_HOME/.config/build-arg-web` content is `PTYPE_ARG=1`; no third `build` call (no root Dockerfile); rc 0.
- `build-container-dockerfile-key`: single-ptype fixture variant (`.drycc/web.yaml` with `build.docker: dockerfiles/custom`) → `build` call uses `-f dockerfiles/custom`.
- `tar-fetch-extract`: run_build on an empty workspace (no fixture dir) with `TAR_PATH=apps/app.tgz` + storage env from `get-object-success` + `RCLONE_FIXTURE_TGZ` from `pack_fixture_tgz _tests/fixtures/apps/tarball-src` → rc 0; extracted marker file exists in `$WORKSPACE`; `calls-rclone.log` has the `copyto`; run once more without `TAR_PATH` → no rclone call at all.

- [ ] **Step 2: Run and verify**

Run: `make test-functional` — all PASS, exit 0. If `tar -xzf` fails, check the fixture tgz layout (it must extract to paths directly, no leading `./` problems — build extracts into `/workspace` with `-C`).

- [ ] **Step 3: Commit**

```bash
git add _tests
git commit -m "test(functional): add rclone double, build-arg, ptype and tar scenarios"
```

### Task 4: caddy double + registry branch scenarios

**Files:**
- Modify: `_tests/lib.sh` (caddy double)
- Modify: `_tests/functional-test.sh`

**Interfaces:**
- Consumes: Task 2/3 conventions.
- Produces: `caddy` double: any argv logged; on `reverse-proxy` it prints the line `caddy double listening` to stdout **before** anything else, writes `$STATE/proc-caddy` and a marker `$STATE/caddy-printed`, then sleeps (real `/usr/bin/sleep 30`); rc from `$STATE/rc-caddy` if present, in which case it writes no proc/marker. Scenarios needing the script to terminate leave it to the `pkill` double (kill does not really happen; the container dies with the run — acceptable because `functional-test.sh` runs scenarios sequentially and doubles are per-scenario).

- [ ] **Step 1: Add scenarios**

- `registry-oncluster-proxy`: `run_build` with `DRYCC_REGISTRY_LOCATION=on-cluster`, `DRYCC_REGISTRY_PROXY_HOST=127.0.0.1:5555`, `DRYCC_REGISTRY_HOST=registry.internal:5000`, `IMAGE_NAME=127.0.0.1:5555/drycc/testapp:git-abc123` → rc 0; `calls-caddy.log` line contains `reverse-proxy --from :5555 --to registry.internal:5000`; `calls-podman.log` has `login ... 127.0.0.1:5555 ... --tls-verify=false`; the `build`/`push` use the proxy `IMAGE_NAME`.
- `registry-proxy-required`: on-cluster without `DRYCC_REGISTRY_PROXY_HOST` → `BUILD_RC` nonzero; `$SCEN.out` contains `DRYCC_REGISTRY_PROXY_HOST env required`; no `login`, no caddy call.
- `caddy-start-failure`: on-cluster with `rc-caddy=1` → `BUILD_RC` nonzero; `$SCEN.out` contains `Process caddy failed`; no `login`.
- `debug-log-level`: run twice via `run_build` with caddy env from the on-cluster case — once with `DRYCC_DEBUG=1` and once without; wait for `$STATE/caddy-printed` (or its absence after a bounded `wait_for`) before reading `$SCEN.out`; with debug the output contains `caddy double listening`, without debug it does not; both rc 0. Repeat the whole scenario three times to prove stability (Review Focus #5).

- [ ] **Step 2: Run and verify**

Run: `make test-functional` — all PASS, exit 0. Watch total runtime: with the 0.2 s sleep double the full suite should stay well under 2 minutes; if any scenario waits multiple seconds, the sleep double is not being hit (PATH ordering bug).

- [ ] **Step 3: Commit**

```bash
git add _tests
git commit -m "test(functional): add caddy double and registry branch scenarios"
```

### Task 5: pack double + buildpack scenarios

**Files:**
- Modify: `_tests/lib.sh` (pack double)
- Modify: `_tests/functional-test.sh`
- Create: `_tests/fixtures/apps/buildpack/` (`.build-arg` with `FOO=bar`, optionally `.pack-builder`, `.clear-cache` variants created by scenarios)

**Interfaces:**
- Consumes: Task 2 conventions; `run_build` gains a `DRYCC_STACK` parameter (default `container`; buildpack scenarios pass `buildpack`) and `IMAGE_NAME=registry.example.com:5000/drycc/testapp:git-abc123` stays.
- Produces: `pack` double: logs argv (one element per line in `calls-pack.log` detail, one line per invocation in the summary log, same prefix-strip approach as podman but pack has no alias prefix); additionally dumps `PACK_VOLUME_KEY=$PACK_VOLUME_KEY`, `DOCKER_HOST=$DOCKER_HOST`, and the content of the `--env-file` argument (the file path is in argv; double cats it) into the log; rc from `$STATE/rc-pack` if present.

- [ ] **Step 1: Add scenarios**

- `pack-builder-config`: the platform builder uses trusted creator mode — `calls-pack.log` contains `--builder registry.drycc.dev/drycc/buildpacks:trixie --trust-builder` and never `--lifecycle-image`; a workspace `.pack-builder` containing `registry.example.com/custom/builder:1` is ignored and never replaces the platform builder.
- `buildpack-command`: full invocation line equals (token order per build): `pack build $IMAGE_NAME --builder <builder> --trust-builder --env DRYCC_APP=testapp --docker-host unix:///run/podman/podman.sock --previous-image registry.example.com:5000/drycc/testapp:latest --publish --cache-image registry.example.com:5000/drycc/testapp:cache --tag registry.example.com:5000/drycc/testapp:latest --default-process web --env-file <home>/.config/build-arg --network host`; log contains `PACK_VOLUME_KEY=testapp` and `DOCKER_HOST=unix:///run/podman/podman.sock` (proves the `podman info` double fed `DOCKER_HOST`); env-file dump contains `FOO=bar`; rc 0.
- `buildpack-project-buildpacks-rejected`: a non-empty `build.buildpacks` list in `project.toml` fails before pack with `external buildpacks in project.toml are not supported`; an empty list retains the trusted creator path.
- `buildpack-clear-cache`: workspace with `.clear-cache` → invocation line ends with `--clear-cache`.
- `buildpack-verbose`: `DRYCC_DEBUG=1` → line ends with `--verbose`; without it, absent.
- `buildpack-failure`: `rc-pack=1` → `BUILD_RC` nonzero; rc-pack absent in the sibling run → 0.

- [ ] **Step 2: Run and verify**

Run: `make test-functional` — all 26 scenarios (design §8.2 table) present and PASS; `_tests/functional-test.sh --list | wc -l` prints `26`. Cross-check the list against the design's scenario table — every row must appear.

- [ ] **Step 3: Commit**

```bash
git add _tests
git commit -m "test(functional): add pack double and buildpack scenarios"
```

### Task 6: L1 suite self-check + README

**Files:**
- Create: `_tests/README.md`
- Modify: `_tests/functional-test.sh` (self-check mode)
- Modify: `_tests/lib.sh` (artifact dump on failure)

**Interfaces:**
- Consumes: all L1 scenarios.
- Produces: `functional-test.sh --self-check` — runs the suite once normally (must pass), then injects a deliberately wrong expectation (e.g. via env `SELF_CHECK_BREAK=1` flipping one `assert_eq` operand in `build-container-default`) and requires the suite to FAIL (Review Focus #1). Also failure artifacts: on any FAIL, `dump_scenario_artifacts` copies `$SCEN.out`, `$STATE`, and a `find $WORKSPACE` listing into `_tests/.artifacts/$SCEN/` and prints the path.

- [ ] **Step 1: Implement self-check + artifacts**

As described in Interfaces. The self-check must restore the flipped operand (env-var-gated, not a file edit).

- [ ] **Step 2: Write `_tests/README.md` (L1 sections)**

Controller `_tests/README.md` style: Usage (`make test-functional`, `--list`, `--only`, `SKIP_PREBUILD=1`), the 26-scenario table grouped as in the design, the doubles protocol and state-file conventions (a maintained contract for future scenarios), the known limitation about whitespace in build-arg values, and the L1↔L2 coverage mapping stub (to be completed in Task 10).

- [ ] **Step 3: Verify**

Run: `make test-functional` — PASS. Run: `bash _tests/functional-test.sh --self-check` — first phase PASS, second phase FAILs as designed, self-check itself exits 0 (it expects the failure). Run: `make test-style` — clean.

- [ ] **Step 4: Commit**

```bash
git add _tests
git commit -m "test(functional): add suite self-check, artifacts and L1 README"
```

### Task 7: L2 harness skeleton + off-cluster real build

**Files:**
- Create: `_tests/imagebuilder-e2e.sh`
- Modify: `_tests/lib.sh` (host-side helpers, guarded so they stay inert inside L1's container)

**Interfaces:**
- Consumes: `make podman-build` (prod image), `_tests/fixtures/etc/*`, `_tests/fixtures/apps/*`.
- Produces (used by Tasks 8–10): env defaults `PROFILE=core`, `E2E_ONLY`, `E2E_KEEP=0`, `DEV_REGISTRY=registry.drycc.dev`, `CODENAME=trixie`, `VERSION=git-<sha>`; `E2E_TMP` artifacts dir; scenario runner retries a failed scenario once before counting it failed (design §12 flakiness mitigation, logged with `warn`); functions `start_local_registry` (runs `registry:2` on a free 127.0.0.1 port, echoes `REG_HOST` like `127.0.0.1:34567`, pushes busybox into it as `$REG_HOST/library/busybox`), `start_s3_fixture` (`rclone serve s3` on a free port over `$E2E_TMP/s3` with `--auth-key e2e-user,e2e-pass`, echoing `S3_URL`/creds; installs rclone to `$E2E_TMP/bin` if missing — controller's kind-install precedent), `free_port` (probe-based), `run_imagebuilder <workspace> <etc-dir> <env-map...>` (the `podman run --privileged --network host [--device /dev/fuse when present] -e HOME=/home/drycc -e DRYCC_UID=1001 -e DRYCC_GID=1001 -v <ws>:/workspace -v <etc>:/etc/imagebuilder:ro -v <home>:/home/drycc --rm $IMAGE` wrapper, capturing output + rc), `assert_manifest <REG_HOST> <repo> <tag>` (HEAD/GET on `/v2/<repo>/manifests/<tag>` returns 200), scenario registry `CORE_SCENARIOS`/`EXTENDED_SCENARIOS` with `scenario_<name>` functions, `--list`/`--only`, rootful capability check (fail fast with a clear diagnostic — design §8.3).
- Rootful check: `[ "$(id -u)" = 0 ] || fail` plus a probe `podman run --rm --privileged <built-image> mount --make-rshared /`.

- [ ] **Step 1: Write the harness + first scenario**

`scenario_container_build_offcluster`: workspace with a generated `Dockerfile` (`FROM $REG_HOST/library/busybox`, `RUN touch /ok`), etc-dir = copy of `_tests/fixtures/etc` with `registries.conf` rewritten to reference `$REG_HOST`; env `DRYCC_STACK=container`, `DRYCC_REGISTRY_LOCATION=off-cluster`, `DRYCC_REGISTRY_HOST=$REG_HOST`, `IMAGE_NAME=$REG_HOST/drycc/e2e-app:$VERSION`; assert rc 0, output contains no `failed`, and `assert_manifest $REG_HOST drycc/e2e-app $VERSION`.

- [ ] **Step 2: Verify locally where possible**

Run: `DEV_REGISTRY=registry.drycc.dev make test-e2e` — expect: prod image builds, registry + s3 fixtures start, the inner podman build runs for real (first inner build pulls busybox from the local registry through the container's host network). If the local machine is rootless-podman, the rootful check fails fast with the diagnostic — that is the designed behavior; in that case verify on a rootful runner (or `sudo podman`) and note it in the task report. The manifest assertion must be observed passing at least once before this task is done.

- [ ] **Step 3: Commit**

```bash
git add _tests/imagebuilder-e2e.sh _tests/lib.sh
git commit -m "test(e2e): add L2 harness and off-cluster real build scenario"
```

### Task 8: L2 remaining core scenarios

**Files:**
- Modify: `_tests/imagebuilder-e2e.sh`

**Interfaces:**
- Consumes: Task 7's `run_imagebuilder`, `start_local_registry`, `assert_manifest`, fixture helpers.
- Produces: `CORE_SCENARIOS=(container-build-offcluster container-build-oncluster container-multi-ptype tar-fetch-build container-build-failure chart-config)`.

- [ ] **Step 1: Add scenarios**

- `container-build-oncluster`: `DRYCC_REGISTRY_LOCATION=on-cluster`, `DRYCC_REGISTRY_PROXY_HOST=127.0.0.1:<free_port>`, `DRYCC_REGISTRY_HOST=$REG_HOST`, `IMAGE_NAME=127.0.0.1:<proxy_port>/drycc/e2e-app:$VERSION` — caddy (real, inside the image) proxies to the registry; assert rc 0 and manifest reachable via `$REG_HOST` directly (push went through the proxy). Back-to-back with the off-cluster scenario this proves port hygiene (Review Focus #4).
- `container-multi-ptype`: reuse `_tests/fixtures/apps/container-multiptype` with dockerfiles generated to `FROM $REG_HOST/library/busybox` → two manifests: `drycc/e2e-app:$VERSION` and `drycc/e2e-app-worker:$VERSION`.
- `tar-fetch-build`: storage env pointing at the s3 fixture (`DRYCC_STORAGE_ENDPOINT=http://127.0.0.1:<s3_port>`, `DRYCC_STORAGE_ACCESSKEY=e2e-user`, `DRYCC_STORAGE_SECRETKEY=e2e-pass`, `DRYCC_STORAGE_PATH_STYLE=true`, `DRYCC_STORAGE_BUCKET=apps`), `TAR_PATH=app.tgz`, workspace initially empty; fixture tgz generated from `_tests/fixtures/apps/tarball-src` with the registry-pinned Dockerfile → assert rc 0, marker extracted into the workspace volume, manifest pushed. (If rclone-serve-s3 bucket mapping does not match this layout, adjust the fixture layout empirically and record the working shape in `_tests/README.md`.)
- `container-build-failure`: Dockerfile with `RUN /bin/false` → rc nonzero; `assert_manifest` fails to find the tag (assert its absence).
- `chart-config`: render `helm template charts/imagebuilder`, extract the ConfigMap's `buildpacks`, `registries.conf`, `auths.json` values (awk over the literal blocks — the keys are known), write them into the etc-dir, run the off-cluster build → assert rc 0 and `$E2E_TMP/<scen>/home/.config/containers/registries.conf` equals the chart-rendered content (the home volume makes this observable).

- [ ] **Step 2: Verify**

Run: `DEV_REGISTRY=registry.drycc.dev PROFILE=core bash _tests/imagebuilder-e2e.sh` — all six core scenarios PASS (on a rootful runner; local rootless machines fail fast by design). Run one repeat of the full core profile to smoke stability.

- [ ] **Step 3: Commit**

```bash
git add _tests/imagebuilder-e2e.sh
git commit -m "test(e2e): add remaining core scenarios incl. chart-config"
```

### Task 9: L2 extended buildpack scenarios

**Files:**
- Modify: `_tests/imagebuilder-e2e.sh`
- Create: `_tests/fixtures/cnb/` (builder.toml, no-op buildpack: `buildpack.toml` + `bin/detect` + `bin/build`)

**Interfaces:**
- Consumes: Task 7 harness, inner real podman socket path via build's own `DOCKER_HOST` derivation.
- Produces: `EXTENDED_SCENARIOS=(buildpack-build buildpack-clear-cache)`; `make_builder <REG_HOST>` — builds a minimal CNB builder into the inner podman: stack run/build images `FROM $REG_HOST/library/busybox` plus `/cnb` layout and `CNB_STACK_ID` env; `builder.toml` referencing the no-op buildpack (uri `../cnb`-style local path) and the stack images; `pack builder create` with the local pack binary run **on the host**... note: host may lack pack — run `pack` via a container (`podman run --rm -v ...:... registry.drycc.dev/drycc/base:trixie`? no — pack comes from the imagebuilder image itself: `podman run --rm --network host -v <ctx>:/ctx --entrypoint pack $IMAGE builder create ...` — pack is installed in the prod image) — prefer this self-hosted form so no pack is needed on the host/agent.

- [ ] **Step 1: Implement `make_builder` and the scenarios**

`scenario_buildpack_build`: etc-dir's `buildpacks` file points at the local builder reference; `DRYCC_STACK=buildpack`, `IMAGE_NAME=$REG_HOST/drycc/e2e-app:$VERSION` → assert rc 0, and manifests exist for `$VERSION`, `:cache`, and `:latest` (build:183-194 pushes tag/cache/latest via `--publish`). `scenario_buildpack_clear_cache`: rerun with a `.clear-cache` file in the workspace → rc 0.

- [ ] **Step 2: Iterate against real pack**

This is the empirically hardest task (design §10 leaves the exact recipe to the builder). Acceptance: both scenarios pass on a rootful runner. If a minimal builder cannot be made to work with reasonable effort, stop and report back with the specific pack/lifecycle failure — do not ship a silently-skipped scenario.

- [ ] **Step 3: Commit**

```bash
git add _tests/imagebuilder-e2e.sh _tests/fixtures/cnb
git commit -m "test(e2e): add buildpack extended scenarios with minimal local CNB builder"
```

### Task 10: CI wiring + final docs

**Files:**
- Create: `.woodpecker/e2e-linux.yml`
- Modify: `.woodpecker/test-linux.yml`
- Modify: `_tests/README.md`
- Modify: `docs/specs/2026-12-07-imagebuilder-test-suite-design.md` (Status → Implemented)

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Write `.woodpecker/e2e-linux.yml`**

Mirror controller's `.woodpecker/e2e-linux.yml` shape: `labels: type: e2e` (dedicated agent; must not share with build-linux/chart); step `e2e-smoke` runs `PROFILE=core bash _tests/imagebuilder-e2e.sh` on `pull_request, push, tag, cron`; step `e2e-extended` runs `PROFILE=extended` on `push, tag, cron`; both with `CODENAME`/`DEV_REGISTRY` from secrets; `depends_on: [test-linux]`.

- [ ] **Step 2: Add `pull_request` to `.woodpecker/test-linux.yml`**

Add `pull_request` to the `when.event` list (controller parity, owner-approved 2026-12-07).

- [ ] **Step 3: Finish `_tests/README.md`**

Add L2 usage (profiles, `E2E_ONLY`, `E2E_KEEP`, env table: `PROFILE`, `E2E_ONLY`, `E2E_KEEP`, `DEV_REGISTRY`, `CODENAME`, `VERSION`), runner requirements (rootful podman confirmed, cgroup v2, ≥4 vCPU / 8 GiB / 20 GiB SSD, no kind/kubectl), failure-artifacts description, and the L1↔L2 coverage mapping table (double path → real-CLI scenario) completing Review Focus #2.

- [ ] **Step 4: Final verification sweep**

Run: `make test-style && make test-functional` — clean, exit 0. Run: `_tests/functional-test.sh --list | wc -l` → `26`. Run: `bash _tests/functional-test.sh --self-check` → both phases behave. Validate YAML: `python3 -c "import yaml,sys; yaml.safe_load(open('.woodpecker/e2e-linux.yml')); yaml.safe_load(open('.woodpecker/test-linux.yml'))"` (or any available YAML parser). Set the design doc's Status line to `Implemented`.

- [ ] **Step 5: Commit**

```bash
git add .woodpecker _tests/README.md docs/specs/2026-12-07-imagebuilder-test-suite-design.md
git commit -m "test(ci): wire e2e pipeline and PR trigger into woodpecker"
```
