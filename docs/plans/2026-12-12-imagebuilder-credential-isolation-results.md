# Imagebuilder Credential Isolation — Integrated Acceptance Results

Status: **PASS for the Task 4 acceptance contract**. The authoritative run completed all 24 matrix rows and EXIT cleanup with exit 0. No required container or buildpack scenario is inferred from unit tests, earlier spikes, or partial attempts.

Authoritative evidence directory: `/tmp/opencode/imagebuilder-credential-isolation-task4/run18/`
Final namespace: `imagebuilder-credential-isolation-4084160` (deleted)
Authoritative matrix: `/tmp/opencode/imagebuilder-credential-isolation-task4/run18/matrix.tsv`

## Reviewed inputs

| Component | Commit | Image / chart evidence |
|---|---|---|
| Registry | `7e1b2282f742054f25cc29cc434caa366b44fc90` | `registry.drycc.cc/drycc/registry:canary`, image ID `5fcfdddd15a71dd96ba2b4a954b227c73237f671bb338188509601aafef850c0`; reviewed `charts/registry` |
| Imagebuilder | Production source `acca1902d3defeef9dcf79fc7d415bd03d3a7507`; acceptance worktree `1d876a14a69c7edef6bbdd29a74001b3f00c823c` | `registry.drycc.cc/drycc/imagebuilder:git-e7ccd5a`, image ID `5cc78ddbf9cf29ba2ba5ab602f670f7859044ba56bf5f395d77a2865c59ae02b`; this is the full production artifact recorded by Task 2's production-build log, not the lightweight L1 `.test` image |
| Builder | `43a0fcb93e66c00d7b88ce2bcfd1acde2618572e` | reviewed `charts/builder/files/job.yaml`, loaded and constructed through `loadImagebuilderJobTemplate` / `newImagebuilderJob`; strengthened Task 4 harness |

The source and image copies of `build`, `registry`, `fetch-source`, `prebuild`, `start-proxy`, and `registry.conf.tpl` have matching SHA-256 hashes. The image IDs, cluster version, production-tool preflight, and hashes are preserved in:

- `inputs.log`
- `imagebuilder-tool-preflight.log`
- `imagebuilder-image-content.log`
- `registry-image-content.log`

## Environment and isolation

- Kubernetes context/profile: `lvm-mn`; server `v1.34.3`, containerd `2.3.4`, two Ready nodes. The kubectl client is `v1.36.1` and reports its upstream version-skew warning.
- Every run used a new temporary namespace, new registry/storage/gateway credentials, and a chart-generated disposable CA/server keypair. No existing platform Secret was read and no existing workload was changed.
- Images were loaded from local Podman archives with run-unique tags. Test output was pushed only to the temporary in-cluster registry through a local port-forward with CA/hostname verification. No test image was published externally.
- Job YAML came from the reviewed builder chart and the real Go constructor. Execution-only changes were `imagePullPolicy: IfNotPresent` for preloaded images, a short deadline/probe threshold and log-preserving wrapper for the intentional wrong-CA case, the isolated wrong-CA Secret name, and the gateway probe's main-container command. The release image references remained `127.0.0.1:5555/acceptance/<repo>:git-acca190`, with the normal `-worker` suffix for multi-ptype.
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
IMAGEBUILDER_IMAGE=registry.drycc.cc/drycc/imagebuilder:git-e7ccd5a \
ACCEPTANCE_RESULTS="/tmp/opencode/imagebuilder-credential-isolation-task4/run-$(date +%Y%m%d-%H%M%S)-$$" \
KUBE_CONTEXT=lvm-mn MINIKUBE_PROFILE=lvm-mn \
  testdata/bin/test-imagebuilder-credential-isolation --run
```

The timestamp-and-PID expansion selects a new absent results directory on each invocation, satisfying the harness requirement that `ACCEPTANCE_RESULTS` be empty or absent. Do not reuse an existing nonempty `run*` directory.

Supplemental verification:

```bash
# imagebuilder
SKIP_PREBUILD=1 CODENAME=trixie DEV_REGISTRY=registry.drycc.cc make test-functional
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

Logs: `/tmp/opencode/imagebuilder-credential-isolation-task4/review1-imagebuilder-l1.log`, `review1-registry-focused-tests.log`, `review1-builder-focused-go.log`, and `review1-final-builder-self-check.log`.

Fresh review-round-1 runs again produced imagebuilder **39/39 PASS** and registry **110/110 PASS**. Focused builder Job/build Go tests passed. All non-`gitreceive` Go packages passed with the legacy GOPATH layout required by `pkg/git` (`review1-builder-other-go-legacy-gopath.log`); running that package set with the shell's empty `GOPATH` also exposed the pre-existing `TestCreatePreReceiveHook` environment failure (`review1-builder-other-go.log`). Full `go test ./pkg/gitreceive -count=1` retains the documented environment-only `TestRun` panic because `KUBERNETES_SERVICE_HOST` and `KUBERNETES_SERVICE_PORT` are undefined (`review1-builder-gitreceive-full.log`). No unrelated production fix was attempted.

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

## Exact final result matrix

Every path below is relative to `/tmp/opencode/imagebuilder-credential-isolation-task4/run18/`.

| Result | Scenario | Evidence |
|---|---|---|
| PASS | `registry-upgrade-certificate-reuse` — `ca.key`, `ca.crt`, `tls.key`, `tls.crt` byte-identical after ordinary Helm upgrade | `registry-upgrade.log`; private comparison files deleted |
| PASS | `registry-https-only` — authenticated CA-verified `/v2/` 200; plaintext HTTP rejected with 400 | `registry-endpoints.log` |
| PASS | `registry-proxy-coordination` — proxy catalog 200 and write 403 after upgrade | `registry-endpoints.log` |
| PASS | `real-source-archive-fixture` — disposable S3 source archives uploaded | `storage-objects.log` |
| PASS | `registry-current-and-other-repository-seeds` — seeded app, other-repository and public-builder manifests verified directly over authenticated HTTPS | `seed-probe.log`, `seed-buildpack-builder-manifest.json`, `manifests.log` |
| PASS | `task3-real-job-construction` — actual chart template plus `newImagebuilderJob`, role/Secret/mount validation | `constructor.log`, `jobs/` |
| PASS | `job-gateway-probe-success` — source 0, ready gateway, main 0, native-sidecar teardown, Pod Succeeded | `gateway-probe.lifecycle.log`, `jobs/gateway-probe.pods.json` |
| PASS | `runtime-role-secret-and-gateway-scope` — own read 200/write 202; cross-repository read/write, catalog, encoded and dot-dot traversal 403; stolen gateway credential at real registry 401; admin API 000; no role secrets in build env/filesystem/mounts | `gateway-probe.drycc-imagebuilder.log` |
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
| PASS | `evidence-credential-redaction` — no disposable registry, storage, or per-Job gateway value in preserved evidence | `evidence-scan.log`; independent JSON annotation check |

There are **24 PASS, 0 FAIL, 0 BLOCKED** rows in the authoritative required matrix.

## Cleanup verification

`cleanup.log` records:

- `CLEANUP_NAMESPACE_REMOVED=imagebuilder-credential-isolation-4084160`
- `CLEANUP_PORT_FORWARDS=0`
- `CLEANUP_TEMP_CONTAINERS=0`
- all four run-specific Minikube archive cache files removed from every node
- `cleanup complete (exit=0)`

`independent-cleanup.log` separately queries and confirms no run namespace, test container, local/loaded run-unique image, run port-forward, temporary work directory, or new cache archive remains. For every class it preserves the exact query commands, return codes, raw outputs or explicit empty markers, per-item match counts, and aggregate `INDEPENDENT_*_MATCHES=0` results before `INDEPENDENT_CLEANUP_CHECK=PASS`. The older unrelated `imagebuilder-no-rshared-7cefe9c` port-forward remains visible in the raw process query but is outside the run-namespace match; it and the pre-existing `image.tar` cache were not touched.

Private TLS comparison files, the wrong-CA private key, registry auth file, raw constructed Jobs, and raw gateway credential lists were confined to the deleted temporary work directory. `evidence-scan.log` and the independent JSON check found no preserved credential or last-applied annotation leak.

## Harness debugging history (not alternative acceptance)

Runs 1–14 were setup/assertion/debug attempts and are not concatenated into the final matrix. They exposed and corrected harness issues including image loading, Helm context selection, lightweight-vs-production image selection, manifest Accept/repository paths, fast-crash log capture, Minikube archive-cache growth, and port-forward PID ownership. Run 15 passed the matrix but failed the independent port-forward check; its two Task 4 forwards were killed by exact PID/namespace match. Run 16 was the initial authoritative complete run. Run 17 was invalidated before the matrix when the outer tool's 120-second timeout sent SIGKILL during registry rollout; its confirmed run-unique images, work directory, namespace, and cache artifacts were explicitly cleaned and it is not acceptance evidence. Run 18 is the only authoritative complete run of the strengthened harness. The detailed chronology is in `.superpowers/sdd/2026-12-12-imagebuilder-credential-isolation/task-4-report.md`.

No Task 1–3 production defect was found or patched during Task 4.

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
