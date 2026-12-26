# Imagebuilder Credential Isolation — Integrated Acceptance Results

Status: **PASS for the Task 4 acceptance contract and final whole-branch review fixes**. The authoritative run completed all 27 matrix rows, including the real post-main-start gateway exit, and EXIT cleanup with exit 0. No required container, buildpack, gateway-lifecycle, or artifact-hash scenario is inferred from unit tests, earlier spikes, or partial attempts.

Authoritative evidence directory: `/tmp/opencode/imagebuilder-credential-isolation-task4/run20/`
Final namespace: `imagebuilder-credential-isolation-642160` (deleted)
Authoritative matrix: `/tmp/opencode/imagebuilder-credential-isolation-task4/run20/matrix.tsv`

## Reviewed inputs

| Component | Commit | Image / chart evidence |
|---|---|---|
| Registry | `7e1b2282f742054f25cc29cc434caa366b44fc90` | `registry.drycc.dev/drycc/registry:canary`, image ID `5fcfdddd15a71dd96ba2b4a954b227c73237f671bb338188509601aafef850c0`; reviewed `charts/registry` |
| Imagebuilder | Production source `acca1902d3defeef9dcf79fc7d415bd03d3a7507`; acceptance worktree `bc30380ccbc9de97d2418e86ca0bf669bfb37abf` | `registry.drycc.dev/drycc/imagebuilder:git-e7ccd5a`, image ID `5cc78ddbf9cf29ba2ba5ab602f670f7859044ba56bf5f395d77a2865c59ae02b`; this is the full production artifact recorded by Task 2's production-build log, not the lightweight L1 `.test` image |
| Builder | `9b800fff669229da15928791e7fd460252cec131` | reviewed `charts/builder/files/job.yaml`, loaded and constructed through `loadImagebuilderJobTemplate` / `newImagebuilderJob`; final validation and Task 4 harness |

The repeatable harness freshly generated and verified the source/image SHA-256 evidence in run 20; these files were not copied from run 16. The source and image copies of `build`, `registry`, `fetch-source`, `prebuild`, `start-proxy`, and `registry.conf.tpl` have matching hashes, and the hash assertion rejects mismatched, missing, reordered, or malformed lines. The image IDs, cluster version, production-tool preflight, and hashes are preserved in:

- `inputs.log`
- `imagebuilder-tool-preflight.log`
- `imagebuilder-image-content.log`
- `registry-image-content.log`

## Environment and isolation

- Kubernetes context/profile: `lvm-mn`; server `v1.34.3`, containerd `2.3.4`, two Ready nodes. The kubectl client is `v1.36.1` and reports its upstream version-skew warning.
- Every run used a new temporary namespace, new registry/storage/gateway credentials, and a chart-generated disposable CA/server keypair. No existing platform Secret was read and no existing workload was changed.
- Images were loaded from local Podman archives with run-unique tags. Test output was pushed only to the temporary in-cluster registry through a local port-forward with CA/hostname verification. No test image was published externally.
- Job YAML came from the reviewed builder chart and the real Go constructor. Execution-only changes were `imagePullPolicy: IfNotPresent` for preloaded images, a short deadline/probe threshold and log-preserving wrapper for the intentional wrong-CA case, the isolated wrong-CA Secret name, and the gateway probe's main-container command. The mid-run case additionally used a main-container recovery probe and gateway-only `LOG_LEVEL=debug`; the harness observed main's started marker and sent Caddy SIGTERM with `kubectl exec` inside the gateway container, never with a shared process namespace. The release image references remained `127.0.0.1:5555/acceptance/<repo>:git-acca190`, with the normal `-worker` suffix for multi-ptype.
- The custom CNB builder/stack lived in the same real Task 1 registry but was read through its unauthenticated read-only node proxy, mirroring the production chart's separate public builder/lifecycle path. Application output went only through the scoped loopback gateway. No second Distribution registry was created.
- Namespace, Jobs, Pods, Services, port-forwards, temporary containers, loaded test images, local fixture tags, node-side Minikube cache archives, auth files, and private keys were covered by EXIT cleanup. Preserved Job/Pod JSON redacts per-Job gateway values and omits last-applied annotations.

## Repeatable commands

Chart-side assertion (no rootful E2E on the chart runner):

```bash
cd /home/duanhongyi/.local/share/opencode/worktree/f0e5bf/builder-credential-isolation
REGISTRY_CHART_DIR=/home/duanhongyi/.local/share/opencode/worktree/5a9324/registry-mandatory-tls/charts/registry \
  testdata/bin/test-imagebuilder-credential-isolation --self-check
```

Authoritative real Kubernetes acceptance:

```bash
cd /home/duanhongyi/.local/share/opencode/worktree/f0e5bf/builder-credential-isolation
REGISTRY_REPO=/home/duanhongyi/.local/share/opencode/worktree/5a9324/registry-mandatory-tls \
IMAGEBUILDER_REPO=/home/duanhongyi/.local/share/opencode/worktree/10bda9/imagebuilder-credential-isolation \
IMAGEBUILDER_IMAGE=registry.drycc.dev/drycc/imagebuilder:git-e7ccd5a \
ACCEPTANCE_RESULTS="/tmp/opencode/imagebuilder-credential-isolation-task4/run-$(date +%Y%m%d-%H%M%S)-$$" \
KUBE_CONTEXT=lvm-mn MINIKUBE_PROFILE=lvm-mn \
  testdata/bin/test-imagebuilder-credential-isolation --run
```

The timestamp-and-PID expansion selects a new absent results directory on each invocation, satisfying the harness requirement that `ACCEPTANCE_RESULTS` be empty or absent. Do not reuse an existing nonempty `run*` directory. The authoritative invocation used this same command with `ACCEPTANCE_RESULTS=/tmp/opencode/imagebuilder-credential-isolation-task4/run20`; its driver output is `/tmp/opencode/imagebuilder-credential-isolation-final-fix/run20-driver.log`.

Supplemental verification:

```bash
# imagebuilder
SKIP_PREBUILD=1 CODENAME=trixie DEV_REGISTRY=registry.drycc.dev make test-functional
# 39 scenarios: 39 passed, 0 skipped, 0 failed

# registry
make test-chart
_tests/test_e2e_lib.sh
# chart checks PASS; 110 passed, 0 failed

# builder
testdata/bin/test-job-template
testdata/bin/test-imagebuilder-credential-isolation --self-check
shellcheck -x testdata/bin/test-imagebuilder-credential-isolation
# all PASS / no diagnostics
```

Final-fix builder logs are under `/tmp/opencode/imagebuilder-credential-isolation-final-fix/`: `green-focused-go.log`, `final-go.log`, `final-chart.log`, `final-self-check.log`, and `final-shellcheck.log`. The focused Job/build/validation tests passed; `go test ./... -skip '^(TestRun|TestCreatePreReceiveHook)$' -count=1` passed every relevant package; the chart contract and complete acceptance self-check/mutations passed; ShellCheck emitted no diagnostics. The earlier review-round-1 imagebuilder **39/39 PASS** and registry **110/110 PASS** logs remain historical supplemental evidence (`review1-imagebuilder-l1.log` and `review1-registry-focused-tests.log` under the Task 4 evidence parent); Task 1/2 production behavior was not changed by this fix wave. The only excluded Go tests remain the two documented environment failures, `TestRun` and `TestCreatePreReceiveHook`.

## Expected RED against the old contracts

The old revisions were exported with `git archive`; the reviewed worktrees were not moved or modified.

- Builder `d172819cb422fcc41e229a444e87f538ead752e0`: exit 1 because `drycc-imagebuilder-source` is absent (`red-old-builder.log`).
- Registry `4de003761d26476d5950ebb8fd982eab1373255e`: exit 1 because `drycc-registry-tls` is absent (`red-old-registry.log`).
- Current focused assertion: PASS (`self-check-green.log`). These logs are under `/tmp/opencode/imagebuilder-credential-isolation-task4/`.

### Review-round-1 strengthened assertion RED/GREEN

Before implementing the strengthened assertions, the new self-check controls and mutations were run from the builder worktree:

```bash
testdata/bin/test-imagebuilder-credential-isolation --self-check
```

Expected and actual RED: exit 1 with `FAIL: 8 strengthened-assertion self-checks failed`. The HTTPS-only, previous-image, and auditable-cleanup controls failed because the new assertions were absent; the HTTP-fallback, missing-SBOM, missing-reuse, weak-cleanup, and nonzero-cleanup mutations were not yet rejected through assertions. The fixture-integrity checks also demonstrate that the HTTP-fallback and missing-SBOM/reuse inputs satisfy the old weak checks. Evidence: `review1-assertions-red.log`.

The same command after implementing the assertions produced exit 0: all three controls passed and all five mutations were rejected (`review1-assertions-green.log`). After wiring the assertions into the real harness, the full chart-side command with `REGISTRY_CHART_DIR=/home/duanhongyi/.local/share/opencode/worktree/5a9324/registry-mandatory-tls/charts/registry` also passed (`review1-final-builder-self-check.log`), as did `bash -n`, ShellCheck, and focused Job/build Go tests (`review1-builder-focused-go.log`).

### Final whole-branch review RED/GREEN

Before production validation changed, `go test ./pkg/gitreceive -run 'TestValidateImagebuilderJobTemplate' -count=1` exited 1. The old validator accepted a shared process namespace, all four build `valueFrom` kinds (including `STATIC_KEY` aliasing `registry-secret/password`), noncanonical startup/readiness probes, wrong-role and aliased Secret identities, swapped keys, and source/gateway `fieldRef`s. The supported internal/external Secret-ref control passed. The same command after implementation returned `ok`; evidence is `red-validation.log` and `green-validation.log` under `/tmp/opencode/imagebuilder-credential-isolation-final-fix/`.

Before the new acceptance assertions existed, the chart-side `--self-check` command exited 1 with `FAIL: 9 final-fix assertion self-checks failed`: matching-hash and mid-run controls had no implementation, and mismatch/missing-hash, no-main-start, no-restart, running-sidecar, missing-diagnostics, and failed-Job mutations were not rejected through assertions. After implementation, all controls and mutations passed (`red-acceptance-assertions.log`, `green-acceptance-assertions.log`).

Run 19 was a real-Kubernetes RED for diagnostic collection, not an acceptance PASS: main started before Caddy PID 20 received SIGTERM, main later reached the restarted gateway, and the Job succeeded, but requesting `--previous` only after final sidecar teardown returned `previous terminated container ... not found`; kubelet had also cleared final `lastState`. Run 19 is therefore excluded from the final matrix even though its independent cleanup passed. A fixture with that exact final `lastState: {}` shape reproduced the failure in `red-mid-run-final-last-state.log`. The harness now captures previous logs and prior termination while the restarted gateway is ready and main is still running, then independently checks final teardown; `green-mid-run-two-phase-assertions.log` and authoritative run 20 prove the corrected contract.

## Exact final result matrix

Every path below is relative to `/tmp/opencode/imagebuilder-credential-isolation-task4/run20/`.

| Result | Scenario | Evidence |
|---|---|---|
| PASS | `imagebuilder-source-image-sha256` — all four reviewed role entrypoint sources exactly match their actual production-image files | `imagebuilder-image-content.log` |
| PASS | `registry-source-image-sha256` — reviewed proxy source/config exactly match their actual registry-image files | `registry-image-content.log` |
| PASS | `registry-upgrade-certificate-reuse` — `ca.key`, `ca.crt`, `tls.key`, `tls.crt` byte-identical after ordinary Helm upgrade | `registry-upgrade.log`; private comparison files deleted |
| PASS | `registry-https-only` — authenticated CA-verified `/v2/` 200; plaintext HTTP rejected with 400 | `registry-endpoints.log` |
| PASS | `registry-proxy-coordination` — proxy catalog 200 and write 403 after upgrade | `registry-endpoints.log` |
| PASS | `real-source-archive-fixture` — disposable S3 source archives uploaded | `storage-objects.log` |
| PASS | `registry-current-and-other-repository-seeds` — seeded app, other-repository and public-builder manifests verified directly over authenticated HTTPS | `seed-probe.log`, `seed-buildpack-builder-manifest.json`, `manifests.log` |
| PASS | `task3-real-job-construction` — actual chart template plus `newImagebuilderJob`, role/Secret/mount validation | `constructor.log`, `jobs/` |
| PASS | `job-gateway-probe-success` — source 0, ready gateway, main 0, native-sidecar teardown, Pod Succeeded | `gateway-probe.lifecycle.log`, `jobs/gateway-probe.pods.json` |
| PASS | `runtime-role-secret-and-gateway-scope` — own read 200/write 202; cross-repository read/write, catalog, encoded and dot-dot traversal 403; stolen gateway credential at real registry 401; admin API 000; no role secrets in build env/filesystem/mounts | `gateway-probe.drycc-imagebuilder.log` |
| PASS | `job-gateway-mid-run-exit-success` — main started before Caddy SIGTERM; previous Caddy exit 0, restart count 1, authenticated main recovery, main exit 0, final native-sidecar exit 0, Pod Succeeded, Job succeeded=1/failed=0; previous/current diagnostics preserved | `gateway-mid-run-exit.evidence.log`, `gateway-mid-run-exit.gateway-termination.log`, `gateway-mid-run-exit.main-before-kill.log`, `gateway-mid-run-exit.drycc-imagebuilder.log`, `gateway-mid-run-exit.drycc-imagebuilder-registry-previous.log`, `gateway-mid-run-exit.drycc-imagebuilder-registry.log`, `jobs/gateway-mid-run-exit.mid-run-pods.json`, `jobs/gateway-mid-run-exit.pods.json` |
| PASS | `job-container-success` — real source extraction and container Job/native-sidecar completion | `container.lifecycle.log`, `jobs/container.pods.json` |
| PASS | `container-build-runsc-and-release-name` — Dockerfile RUN under `4.19.0-gvisor`, bare secret build args empty, expected `127.0.0.1:5555/acceptance/container:git-acca190` push | `container.drycc-imagebuilder.log`, `container-manifest.json` |
| PASS | `fresh-pull-run-content` — fresh vfs storage, verified pull, six layers, expected RUN marker and exactly 65536-byte payload | `fresh-pull.log` |
| PASS | `job-multiptype-success` — web/worker build completion and native-sidecar teardown | `multiptype.lifecycle.log` |
| PASS | `multiptype-release-naming` — web and worker gVisor evidence; original and `-worker` manifests 200 | `multiptype.drycc-imagebuilder.log`, `manifests.log` |
| PASS | `job-buildpack-success` — real trusted pack/CNB build and Job/native-sidecar completion | `buildpack.lifecycle.log`, `jobs/buildpack.pods.json` |
| PASS | `buildpack-latest-cache-runsc` — noop buildpack and gVisor evidence; version/latest/cache manifests 200 | `buildpack.drycc-imagebuilder.log`, `manifests.log` |
| PASS | `job-buildpack-second-success` — second build using the same repository completed | `buildpack-second.lifecycle.log` |
| PASS | `buildpack-previous-image-second-build` — previous-image SBOM restore and app-layer reuse; version/latest/cache still 200 | `buildpack-second.drycc-imagebuilder.log`, `manifests.log` |
| PASS | `job-container-failure-failure` — intentional Dockerfile failure gave a terminally Failed Job and stopped the native sidecar | `container-failure.lifecycle.log`, `jobs/container-failure.pods.json` |
| PASS | `job-source-failure-failure` — missing source archive gave a terminally Failed Job | `source-failure.lifecycle.log`, `jobs/source-failure.pods.json` |
| PASS | `job-wrong-ca-failure` — wrong CA prevented readiness and the Job ended with `DeadlineExceeded` | `wrong-ca.lifecycle.log`, `jobs/wrong-ca.early-pods.json` |
| PASS | `wrong-ca-no-http-fallback` — certificate-verified upstream unreachable (`https=000`), real gateway exit 1, build never started; positive HTTP canary detected and separate wrong-CA window has zero HTTP-to-HTTPS attempts | `wrong-ca.evidence.log`, `wrong-ca.gateway-current.log`, `registry-http-canary.log`, `wrong-ca.registry-protocol.log` |
| PASS | `failed-build-log-selection` — selected main-container log contains the intentional failure; output manifest absent with 404 | `container-failure.drycc-imagebuilder.log`, `manifests.log` |
| PASS | `source-failure-diagnostics` — rclone reports `CRITICAL: Source doesn't exist...` | `source-failure.drycc-imagebuilder-source.log` |
| PASS | `evidence-credential-redaction` — no disposable registry, storage, or per-Job gateway value in preserved evidence | `evidence-scan.log`, `independent-json-redaction.log` |

The mid-run evidence is a **restart-and-recover success**, not an inferred terminal-failure contract. `gateway-mid-run-exit.gateway-termination.log` records main started first, Caddy PID 19, SIGTERM sent, and kill rc 0. The previous log ends with `shutdown complete` / `exit_code:0`; the restarted gateway was ready with main still running and `restartCount=1`; main logged `ACCEPTANCE_MID_RUN_GATEWAY_RECOVERED=1` and exited 0. The final current-generation log also records SIGTERM shutdown with exit 0 during native-sidecar teardown. Final Job/Pod JSON records succeeded=1, failed=0, Pod Succeeded, main exit 0, and sidecar terminated. Previous/current diagnostic sizes are 2270/2266 bytes in `gateway-mid-run-exit.evidence.log`.

There are **27 PASS, 0 FAIL, 0 BLOCKED** rows in the authoritative required matrix.

## Cleanup verification

`cleanup.log` records:

- `CLEANUP_NAMESPACE_REMOVED=imagebuilder-credential-isolation-642160`
- `CLEANUP_PORT_FORWARDS=0`
- `CLEANUP_TEMP_CONTAINERS=0`
- all four run-specific Minikube archive cache files removed from every node
- `cleanup complete (exit=0)`

`independent-cleanup.log` separately queries and confirms no run namespace, test container, local/loaded run-unique image, run port-forward, temporary work directory, or new cache archive remains. For every class it preserves the exact query commands, return codes, raw outputs or explicit empty markers, per-item match counts, and aggregate `INDEPENDENT_*_MATCHES=0` results before `INDEPENDENT_CLEANUP_CHECK=PASS`. The older unrelated `imagebuilder-no-rshared-7cefe9c` port-forward remains visible in the raw process query but is outside the run-namespace match; it and the pre-existing `image.tar` cache were not touched.

Private TLS comparison files, the wrong-CA private key, registry auth file, raw constructed Jobs, and raw gateway credential lists were confined to the deleted temporary work directory. `evidence-scan.log` and `independent-json-redaction.log` found no preserved credential, unredacted per-Job gateway value, or last-applied annotation leak.

## Harness debugging history (not alternative acceptance)

Runs 1–14 were setup/assertion/debug attempts and are not concatenated into the final matrix. They exposed and corrected harness issues including image loading, Helm context selection, lightweight-vs-production image selection, manifest Accept/repository paths, fast-crash log capture, Minikube archive-cache growth, and port-forward PID ownership. Run 15 passed the matrix but failed the independent port-forward check; its two Task 4 forwards were killed by exact PID/namespace match. Run 16 was the initial authoritative complete run. Run 17 was invalidated before the matrix when the outer tool's 120-second timeout sent SIGKILL during registry rollout; its confirmed run-unique images, work directory, namespace, and cache artifacts were explicitly cleaned and it is not acceptance evidence. Run 18 was the prior strengthened-harness authoritative run. Run 19 was the final-fix real mid-run diagnostic-collection RED described above and is not acceptance evidence. Run 20 is the only authoritative complete run of the final validation/probe fixes, fresh artifact hashing, and two-phase mid-run diagnostics. The detailed chronology is in `.superpowers/sdd/2026-12-12-imagebuilder-credential-isolation/task-4-report.md`.

The final review fixed Task 3 custom-template validation and probe enforcement. Task 1/2 production behavior and the registry repository were not modified.

## Unexecuted coverage and residual risk

The following were **not executed** and are not claimed as passing. They are outside the completed Task 4 required matrix and remain follow-up coverage:

| Status | Coverage | Reason / remaining risk |
|---|---|---|
| BLOCKED — not executed | Destructive full-CA rotation | Explicitly prohibited by Task 4. Only ordinary upgrade reuse was tested. Rotation remains a coordinated maintenance-window procedure. |
| BLOCKED — not executed | Rootful off-cluster Basic/Bearer registry builds | This run exercised the on-cluster Basic HTTPS path. Task 2's rootless real-gateway Bearer evidence is not promoted to a rootful build claim. |
| BLOCKED — not executed | Untrusted custom builder/lifecycle and pack known-trusted third-party builder variants | The real buildpack runs used the minimal trusted local CNB builder. Custom lifecycle trust selection remains covered only by L1 here. |
| BLOCKED — not executed | Real buildpack `--clear-cache` and production platform builder/buildpack stack | `latest`, `cache`, previous-image restore and layer reuse passed with the minimal builder; clear-cache and the production builder stack remain unexecuted at L2. |
| BLOCKED — not executed | Full builder service/git-receive deployment | The real Go constructor and actual Kubernetes Jobs/logs were exercised; no platform builder Deployment or existing workload was installed or modified. |
| BLOCKED — not executed | Kata, `RuntimeDefault` seccomp migration, NetworkPolicy/private-egress enforcement, non-privileged outer builds | The reviewed privileged outer build posture was preserved. No seccomp/Kata/non-privileged migration is claimed. |
| BLOCKED — not executed | Other Kubernetes/containerd versions, rootful agents, architectures, AppArmor/SELinux, storage filesystems, concurrency and long-lived cache operation | Evidence is limited to `lvm-mn` v1.34.3/containerd 2.3.4 on linux/amd64 with fresh per-run storage. |

The existing imagebuilder rootful E2E pipeline remains the appropriate place for the remaining rootful scenarios; no incompatible rootful step was added to builder's chart runner, and no separate imagebuilder pipeline was needed.
