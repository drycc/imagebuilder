# Imagebuilder Credential Isolation and Mandatory Registry TLS Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Isolate long-lived storage/registry credentials from the build container and require certificate-verified HTTPS for the built-in registry without changing runtime image names or buildpack cache behavior.

**Architecture:** A source init downloads and extracts source into a workspace volume, a foreground Caddy native sidecar owns the real registry credential and proxies to the built-in registry over HTTPS, and the build container receives only a random repository-scoped gateway credential. The registry serves HTTPS on its existing `drycc-registry:5000` endpoint; the node registry-proxy keeps its HTTP listener and verifies the registry with the same public CA. Helm generates a ten-year internal CA and serving certificate once and reuses them across upgrades.

**Tech Stack:** Bash, Podman/Buildah, pack/CNB lifecycle, Caddy, Go, Kubernetes batch/v1 and core/v1, Helm, Nginx, existing shell and Go test suites.

**Spec:** `docs/specs/2026-12-10-build-isolation.md`; builder behavior is also bounded by `/home/duanhongyi/Sources/builder/docs/specs/2026-12-09-job-template-design.md`.

## Global Constraints

- Keep `privileged: true`; only remove `mount --make-rshared /` from `prebuild`. The 2026-12-12 real K8s spike passed container and buildpack builds without rshared, but non-privileged builds failed.
- The built-in registry is HTTPS-only on `drycc-registry:5000`; there is no `tls.enabled` switch and no new Service or port.
- The registry and registry-proxy keep their existing listeners and image names. Kubelet still pulls through `http://127.0.0.1:5555`; on-cluster release names remain `127.0.0.1:5555/<app>/<app>:git-<sha>`.
- Use Helm `genCA`/`genSignedCert` with validity `3650` days and `common.secrets.lookup` for every persisted field. Ordinary upgrades must preserve `ca.key`, `ca.crt`, `tls.key`, and `tls.crt` byte-for-byte. Full rotation is an explicit maintenance-window deletion of the whole `drycc-registry-tls` Secret followed by upgrade and coordinated restart.
- CA and serving private keys must never enter the build container. The registry mounts only `tls.crt`/`tls.key`; registry-proxy and the Caddy gateway mount only `ca.crt`.
- Caddy and registry-proxy must verify the CA. On-cluster Caddy must use `https://drycc-registry:5000` and must never fall back to HTTP. Off-cluster behavior remains unchanged.
- The buildpack `--publish`, `--previous-image`, `latest/cache`, container multi-ptype, Podman, pack, and runsc behavior remains supported.
- Source receives only storage credentials; gateway receives only real registry credentials and the public CA; build receives neither. Do not share HOME, `/tmp`, rclone configuration, Caddy configuration, or credential volumes.
- The gateway limits both reads and writes to the current app repository, rejects `_catalog` and traversal/cross-repository requests, keeps admin disabled, and listens only on the Job Pod loopback address.
- No cert-manager, temporary Distribution registry, three-image split, build/publish pipeline rewrite, or non-privileged migration is in scope.

## Review Focus

- Secret routing: no real storage/registry value or private key may appear in build env, mounted files, logs, or its writable shared volumes; test the complete rendered Job.
- Job lifecycle: source failure, gateway startup failure/mid-run exit, and build success/failure must produce a terminal Job without a permanently running sidecar; logs must select the build container.
- Cache and image correctness: buildpack `latest/cache`, previous-image, multi-ptype, and non-empty RUN layers must survive the new gateway path; include fresh-pull content verification in integration coverage.
- TLS upgrade invariants: ordinary Helm upgrades reuse all four certificate fields; missing/untrusted CA and plaintext HTTP fail closed; no template path silently regenerates certificates.
- Gateway authorization: restricting writes alone is insufficient; tests must reject cross-repository reads, `_catalog`, encoded traversal, and dot-dot while allowing the current repository's cache/latest/version tags.

---

### Task 1: Generate persistent TLS material and enforce HTTPS in registry and registry-proxy

**Files:**
- Create: `registry/charts/registry/templates/registry-tls-secret.yaml`
- Modify: `registry/charts/registry/values.yaml`
- Modify: `registry/charts/registry/templates/registry-deployment.yaml`
- Modify: `registry/charts/registry/templates/_helper.tpl`
- Modify: `registry/charts/registry/templates/registry-proxy-daemonset.yaml`
- Modify: `registry/rootfs/bin/start-proxy`
- Modify: `registry/rootfs/opt/drycc/nginx/conf/registry.conf.tpl`
- Test: `registry/_tests/test_e2e_lib.sh`
- Test: `registry/_tests/registry-e2e.sh`
- Modify: `registry/docs/specs/2026-12-06-registry-e2e-design.md` only if its described contract changes

**Interfaces:**
- Produces: Secret `drycc-registry-tls` with persistent `ca.key`, `ca.crt`, `tls.key`, `tls.crt`; HTTPS `drycc-registry:5000`; `ca.crt` consumable by builder-created gateway Jobs.
- Consumes: Existing registry Service, registry credentials, Nginx proxy, and Helm common library. Do not add a TLS feature flag.

- [ ] Add failing render/e2e assertions for mandatory HTTPS, SANs `drycc-registry`, `drycc-registry.<namespace>`, `drycc-registry.<namespace>.svc`, ten-year defaults, proxy CA trust, and byte-identical cert fields across ordinary upgrades. Run the focused tests and record the expected failures.
- [ ] Implement the lookup-backed Secret, registry TLS listener on the existing port, probe changes, and proxy HTTPS upstream with CA verification. Keep the HTTP proxy listener and read-only behavior unchanged.
- [ ] Verify focused tests, chart rendering/lint, and the existing registry suite. Exercise a real HTTPS pull where the runner permits. Document the one-time HTTP-to-HTTPS maintenance-window requirement and full-secret rotation procedure.

### Task 2: Split imagebuilder into source, gateway, and build-only roles

**Files:**
- Modify: `imagebuilder/rootfs/imagebuilder/prebuild`
- Create: `imagebuilder/rootfs/imagebuilder/fetch-source`
- Modify: `imagebuilder/rootfs/usr/local/bin/get_object`
- Modify: `imagebuilder/rootfs/imagebuilder/registry`
- Modify: `imagebuilder/rootfs/imagebuilder/build`
- Modify: `imagebuilder/charts/imagebuilder/templates/imagebuilder-networkpolicy.yaml` only if required by the unchanged registry endpoint
- Test: `imagebuilder/_tests/lib.sh`
- Test: `imagebuilder/_tests/functional-test.sh`
- Test: `imagebuilder/_tests/imagebuilder-e2e.sh`
- Modify: `imagebuilder/docs/specs/2026-12-10-build-isolation.md`

**Interfaces:**
- Consumes: Task 1 HTTPS endpoint and public `ca.crt`; the existing single imagebuilder image and `/etc/imagebuilder` configuration.
- Produces: `fetch-source`; a foreground gateway accepting builder-generated `GATEWAY_HOST/GATEWAY_USER/GATEWAY_PASS`, real registry env, and CA path `/etc/imagebuilder/tls/ca.crt`; build-only mode using an external gateway. `TAR_PATH` belongs only to source; `IMAGE_NAME` belongs to gateway/build.

- [ ] Write failing functional scenarios for source fetch/extract/cleanup, no-rshared prebuild, foreground gateway, mandatory CA-verified on-cluster HTTPS with no HTTP fallback, current-repository read/write authorization, and build-only external gateway behavior. Run them before implementation and record RED evidence.
- [ ] Implement the three role entrypoints with minimal changes to existing Podman/pack/runsc logic. Preserve Basic/Bearer support, gateway image rewriting, buildpack cache, and multi-ptype behavior. Remove only the rshared line from prebuild.
- [ ] Run the complete L1 suite and relevant real L2 scenarios, including container and buildpack runsc plus fresh-pull image-content verification. Record any rootful-runner-only coverage separately.

### Task 3: Render and operate the three-container builder Job with role-scoped secrets

**Files:**
- Modify: `builder/charts/builder/files/job.yaml`
- Modify: `builder/charts/builder/templates/builder-configmap.yaml`
- Modify: `builder/charts/builder/templates/_helpers.tpl`
- Modify: `builder/charts/builder/values.yaml`
- Modify: `builder/pkg/gitreceive/job_template.go`
- Modify: `builder/pkg/gitreceive/build.go`
- Test: `builder/pkg/gitreceive/job_template_test.go`
- Test: `builder/pkg/gitreceive/k8s_util_test.go`
- Test: `builder/pkg/gitreceive/build_test.go`
- Test: `builder/testdata/bin/test-job-template`
- Modify: `builder/docs/specs/2026-12-09-job-template-design.md`

**Interfaces:**
- Consumes: Task 2 role entrypoints and Task 1 `drycc-registry-tls`/`ca.crt`; existing storage/registry Secrets and dynamically selected imagebuilder image.
- Produces: init `drycc-imagebuilder-source`, native sidecar `drycc-imagebuilder-registry`, main `drycc-imagebuilder`; a shared source `emptyDir`; gateway-only CA and real registry Secret; per-Job random gateway credentials shared only by gateway/build.

- [ ] Replace the old single-container expectations with failing tests for named-role validation, identical role images, workspace isolation, secretKeyRef preservation/routing, no long-lived secrets in build, gateway credential equality, build log selection, terminal status handling, and debug redaction. Run focused tests first and record RED evidence.
- [ ] Implement the default three-role template and dynamic construction. Source is a regular init; gateway is a native sidecar with startup/readiness handling; build is the only main container. Do not mount the source volume into gateway.
- [ ] Run Go tests and chart contract tests, including custom-template migration coverage. Verify no real secret appears in the rendered build container or debug Job output.

### Task 4: Perform integrated Kubernetes acceptance and finalize documentation

**Files:**
- Create: `builder/testdata/bin/test-imagebuilder-credential-isolation`
- Modify: `builder/.woodpecker/chart.yaml` only to add an appropriate chart-side assertion, not a rootful E2E on an incompatible runner
- Modify: `imagebuilder/.woodpecker/e2e-linux.yml` only if the existing rootful E2E needs no separate pipeline
- Modify: `imagebuilder/docs/specs/2026-12-10-build-isolation.md`
- Modify: `builder/docs/specs/2026-12-09-job-template-design.md`
- Create: `imagebuilder/docs/plans/2026-12-12-imagebuilder-credential-isolation-results.md`

**Interfaces:**
- Consumes: Tasks 1–3 images/charts and their tested contracts.
- Produces: Repeatable isolated-Kubernetes acceptance evidence and final implementation/remaining-risk documentation.

- [ ] Add a failing acceptance harness for isolated namespace setup, real source download, gateway startup, HTTPS registry, build completion, role-scoped Secret checks, and cleanup. Confirm it fails against the old single-container/HTTP behavior.
- [ ] Run real container and buildpack acceptance, including `latest/cache`, multi-ptype where practical, cross-repository read/write denial, wrong-CA/no-fallback, successful and failed Job lifecycle, and fresh-pull RUN content. Do not read existing platform Secrets or publish test images externally.
- [ ] Record the test matrix and unexecuted coverage honestly. Verify ordinary Helm upgrade certificate reuse and coordinated registry/proxy behavior. Clean up all temporary cluster resources and leave all three worktrees with only intentional reviewed changes.
