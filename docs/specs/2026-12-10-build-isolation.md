# Imagebuilder Build Isolation and Credential Devaluation

Status: the imagebuilder image now provides three entrypoint roles:
`fetch-source`, a foreground `registry` gateway, and build-only `build`.
Source owns storage credentials and prepares `/workspace`; the gateway owns
real registry credentials and restricts both reads and writes to the current
app repository; build receives only the prepared workspace and per-Job
`GATEWAY_*` values. On-cluster registry access is certificate-verified HTTPS
at `https://drycc-registry:5000` with `/etc/imagebuilder/tls/ca.crt`, with no
HTTP fallback. Off-cluster Basic/Bearer and scheme detection remain supported.
Trust selection (Section 5), the env -i whitelist (Section 8), and nested
gVisor execution (Section 12 item 5) are preserved. `prebuild` retains its
chown/gosu behavior but no longer makes the root mount rshared; the outer
build container remains privileged.
Builder Job rendering and the integrated Kubernetes acceptance are complete;
see `../plans/2026-12-12-imagebuilder-credential-isolation-results.md`.
Pending outside this role split: Dockerfile `/opt/drycc` hardening
(Section 9) and the Job `seccompProfile` (Section 12).

## 1. Goal

Make `imagebuilder` safe to run **fully untrusted build inputs** — arbitrary
application source, arbitrary `project.toml`, arbitrary `.build-arg`, and
user-supplied custom builders and lifecycles — without exposing any credential
or cluster-internal capability to the code being built.

The design keeps pack's native trust model: trusted builders use the single
container creator flow, and everything else falls back to the untrusted
five-phase flow with a platform-supplied lifecycle. `project.toml` and
builder/lifecycle selection are not restricted. Isolation is achieved by
controlling what a compromised build can reach, not by filtering what the build
is allowed to declare.

## 2. Threat Model

The attacker controls everything that reaches the build:

- Application source code (executed by buildpacks / Dockerfiles during build).
- `project.toml` (all schema versions: `build.buildpacks`, `io.buildpacks.group`,
  `pre`/`post` groups, inline `script.inline`, `build.env`).
- `.build-arg` (passed to `pack build --env-file` / `podman build --build-arg`).
- A user-supplied builder image and its embedded lifecycle (custom builder mode).

The attacker wants to:

1. Steal the registry push credential and overwrite **other tenants'** images
   (supply-chain attack at deploy time).
2. Steal the object-storage credential and read **all tenants'** source
   tarballs from the shared `builder` bucket.
3. Escape the build container into the imagebuilder Pod, then to the node.
4. Reach cluster-internal services (Kubernetes API, other components).

Out of scope for this document: the runtime isolation of the produced app
image (owned by the app runtime / kata), and cluster-internal actors who can
already read Kubernetes objects (a separate threat model).

## 3. Trust Boundaries

```
source init container (one imagebuilder image)
  └─ storage credential ──► fetch-source/get_object ONLY
                              ├─ private archive + rclone config removed
                              └─ extracted source ──► shared /workspace

foreground gateway native sidecar (same image, PID 1 Caddy)
  ├─ real registry credential ──► Caddy private environment ONLY
  ├─ public CA ONLY ──► verified built-in registry HTTPS upstream
  └─ loopback listener ──► current-repository read/write policy

build-only main container (same image, uid 1001, privileged outer container)
  ├─ prepared /workspace + random per-Job GATEWAY_* credential ONLY
  ├─ pack/podman keychain contains no real registry credential
  ├─ pack process: env -i whitelist
  └─ nested phase containers (untrusted code)
        ├─ trusted creator / untrusted lifecycle selection preserved
        ├─ registry access limited to the current app repository
        └─ network: pod egress only (NetworkPolicy)
```

The roles do not share HOME, `/tmp`, rclone configuration, Caddy
configuration, or credential volumes. Only source and build share the
workspace; the gateway never mounts it.

The trust anchors are: the platform builder, pack's built-in known-trusted
builder list, and the platform-supplied lifecycle image used for untrusted
builders.

## 4. Design Principles

1. **Untrusted code never holds a long-lived credential.** Every build flow
   receives only the random per-Job gateway credential; the real registry and
   storage values remain in their respective sidecar/init roles.
2. **Use pack's native trust model instead of inventing one.** The platform
   builder is trusted explicitly, pack's built-in known-trusted builders are
   trusted automatically, and everything else is untrusted by default.
3. **Whitelist process environments.** Every external command that runs with
   untrusted input gets a scrubbed environment, so future secret injections are
   denied by default.
4. **Mandatory gateway devaluation.** A foreground loopback gateway with a
   random per-Job credential removes long-lived registry credentials from the
   build role and enforces repository-scoped reads and writes (Section 7).

## 5. Builder, Lifecycle and Trust Selection

### 5.1 Builder source

The user declares a custom builder in `project.toml` (the `.pack-builder`
override file is not restored):

- schema 0.1: `[build] builder = "<image>"`.
- schema 0.2/0.3: `[io.buildpacks] builder = "<image>"`.

pack only honors the descriptor's builder when `--builder` is not explicitly
passed, so the build script reads the descriptor field itself and overrides the
platform default:

```bash
pack_builder=$(< /etc/imagebuilder/buildpacks tr -d '[:space:]')  # platform default
if [[ -f project.toml ]]; then
    custom_builder=$(yq -p=toml '.build.builder // .io.buildpacks.builder // ""' project.toml)
    [[ -n "${custom_builder}" ]] && pack_builder="${custom_builder}"
fi
```

### 5.2 Trust decision

```bash
if [[ "${pack_builder}" == "${PLATFORM_BUILDER}" ]]; then
    trust_args="--trust-builder"                       # platform builder: creator
else
    trust_args="--lifecycle-image ${DRYCC_LIFECYCLE}"  # fallback lifecycle
fi
```

The non-platform branch relies on pack's own resolution:

| Builder | pack behavior | Lifecycle used |
|---|---|---|
| Platform builder | `--trust-builder` → creator | embedded in builder |
| pack known-trusted builder | trusted automatically (`IsKnownTrustedBuilder`) | embedded in builder (`--lifecycle-image` ignored with a warning) |
| Any other custom builder | untrusted five-phase | **drycc lifecycle** |

pack's known-trusted list is compiled into the binary and requires no flag or
configuration from imagebuilder. Untrusted custom builders always run the
privileged phases (analyze/restore/export) with the drycc lifecycle image, so
their buildpacks and embedded detect/build lifecycle stay in unprivileged
containers.

### 5.3 Lifecycle binding

`project.toml` has no lifecycle field in any schema version. The lifecycle is
either the one embedded in a trusted builder or the platform lifecycle supplied
via `--lifecycle-image` for untrusted builders. Lifecycle and buildpacks share a
Buildpack/Platform API version contract and are versioned with the builder,
which is why the descriptor never selects them independently.

## 6. Credential Handling

Every build — trusted or untrusted builder, on-cluster or off-cluster registry —
routes registry access through the external authenticating gateway. The gateway
holds the real registry credential; pack/podman authenticate with the random
per-Job credential, so `CNB_REGISTRY_AUTH` and the keychain contain no
long-lived value.

The builder Job uses these exact role commands (after `init-stack`):

| Role | Command | Required env and mounts |
|---|---|---|
| source init | `/imagebuilder/prebuild /imagebuilder/fetch-source` | `TAR_PATH`, `DRYCC_STORAGE_*`; writable `/workspace`; no registry env |
| gateway sidecar | `/imagebuilder/prebuild /imagebuilder/registry` | `GATEWAY_HOST` (`127.0.0.1:<port>`), `GATEWAY_USER`, `GATEWAY_PASS`, `IMAGE_NAME`, `DRYCC_REGISTRY_LOCATION`, real `DRYCC_REGISTRY_*`; on-cluster mounts only `/etc/imagebuilder/tls/ca.crt`; no workspace |
| build main | `/imagebuilder/prebuild /imagebuilder/build` | prepared `/workspace`, the same three `GATEWAY_*` values, `IMAGE_NAME`, stack and public build config; no storage or real registry secrets |

Build needs only `buildpacks`, `lifecycle`, and `registries.conf` from the
existing config. It must not mount the real `auths.json`; `podman-setup` treats
that file as optional and `podman login` creates the gateway-only keychain. A
sanitized `{"auths":{}}` file is also valid for harnesses that require a file.
Gateway mounts the public CA, never the CA or serving private keys.

`fetch-source` passes a private temporary destination to `get_object`, extracts
into `/workspace`, and removes the archive and rclone configuration on every
exit. Build rejects `TAR_PATH` rather than downloading source. It neither
starts nor stops Caddy. The gateway emits no shell assignments: it `exec`s
Caddy in the foreground so Caddy remains PID 1 and its exit controls the
sidecar lifecycle.

The gateway detects the upstream's authentication scheme from its `/v2/`
challenge and adapts:

- **Basic** (the in-cluster registry): gateway requests use the random
  credential; the real Basic credential is injected upstream.
- **Bearer** (external registries): the challenge realm is rewritten to the
  gateway; the token endpoint is proxied with the real Basic credential and the
  token scope is forced to the current app's repository.

The gateway is hardened so a build container on the shared network namespace
cannot abuse it: the Caddy admin API is disabled (`admin off`), persistent
config is disabled, only a loopback `GATEWAY_HOST` is accepted, and Caddy runs
with a minimal placeholder environment rather than the Job secrets.

## 7. Proxy Devaluation (implemented for both registry modes)

A foreground authenticating proxy holds the real registry credential while
pack/podman use a per-Job random credential. This physically removes the real
credential from the build role.

- The proxy listens only on the builder-supplied loopback `GATEWAY_HOST`,
  injects the real Basic `Authorization` header where applicable, and scopes
  **both reads and writes** to `/v2/<current-app-repo>/`.
- Read methods (`GET HEAD OPTIONS`) are allowed only for that repository and
  the `/v2/` authentication ping. All other reads, `_catalog`, cross-repository
  paths, encoded traversal, dot-dot, and non-current-repository writes are
  denied with 403.
- pack/podman log in with the random credential, so `CNB_REGISTRY_AUTH` and
  `~/.docker/config.json` hold no long-lived value. Current-repository
  version/latest/cache tags and previous-image pulls use the same allowed
  paths.

Implemented with Caddy v2 configuration: `basic_auth` (bcrypt hash from
`caddy hash-password`, passed via `{env.GATEWAY_HASH}`), `reverse_proxy`,
path/method matchers and ordered `handle` routes. The role executes
`caddy run --config <file> --adapter caddyfile` directly in the foreground.

On-cluster upstream is exactly `https://drycc-registry:5000`. Both the startup
probe and Caddy verify `/etc/imagebuilder/tls/ca.crt`; Caddy uses
`tls_trust_pool file` for that public CA. Missing/untrusted certificates fail
closed and no plaintext HTTP request is attempted. Off-cluster behavior is
unchanged: HTTPS is tried before HTTP, only a clean 200/401 selects a scheme,
and Basic/Bearer adaptation follows the challenge rather than the scheme.

## 8. Process Environment Whitelist (`env -i`) — required

Every external command that runs against untrusted input is executed with a
scrubbed environment. This closes the `--env-file` / `--build-arg` bare-name
harvesting channel (`os.Getenv` on the parent process) and stops proxy
variables from leaking into phase containers. This is required regardless of
the trust flow, because env harvesting targets the pack/podman process
environment, not the container credential path.

Whitelist (exactly these, nothing else):

| Variable | Consumer | Reason |
|---|---|---|
| `HOME` | pack keychain, `~/.pack/config.toml` | credential file location |
| `PATH` | all | binary resolution |
| `DOCKER_HOST` | pack | nested podman socket |
| `REGISTRY_AUTH_FILE` | podman | credential file path |
| `PACK_VOLUME_KEY` | pack | cache volume naming |

Notably absent: `DRYCC_REGISTRY_USERNAME/PASSWORD`, `DRYCC_STORAGE_*`, and any
app global config values. These never enter the build process environment.

Both build modes use the whitelist: the `pack_build` invocation (buildpack
mode) and the `podman_build` / `podman_push` invocations (container mode). The
command strings interpolate their variables at assignment time, so executing
them under `env -i` does not change their arguments.

## 9. Credential Hygiene (defense in depth, not a boundary)

One-line hygiene measures; not load-bearing for the threat model:

- `unset DRYCC_REGISTRY_USERNAME DRYCC_REGISTRY_PASSWORD` after the keychain
  file is written.
- Source credentials exist only in the short-lived source role. `get_object`
  removes `~/.config/rclone/rclone.conf` via an EXIT trap, and `fetch-source`
  removes its private archive via another EXIT trap; neither path is shared.
- Drop the blanket `chown -R ${DRYCC_UID} /opt/drycc` in `rootfs/Dockerfile` so
  the toolchain (podman/pack/jq/yq binaries) stays root-owned; only runtime
  state directories need to be writable by uid 1001. (Verify nothing writes to
  `/opt/drycc` at runtime before removing.)

## 10. Coverage of Both Build Modes

| Surface | buildpack mode | container mode |
|---|---|---|
| env harvesting via `.build-arg` bare name | `env -i` on pack | `env -i` on podman build |
| custom builder trust | Section 5 decision | n/a (Dockerfile path) |
| output image content | attacker-controlled (accepted) | attacker-controlled (accepted) |

The produced app image is untrusted content by design; its execution isolation
is owned by the app runtime (kata), not by imagebuilder.

## 11. Attack Surface Matrix

| Attacker goal | Channel | Control |
|---|---|---|
| Steal real registry credential via env | `.build-arg` bare-name harvest | `env -i` whitelist |
| Steal real registry credential (custom builder) | `CNB_REGISTRY_AUTH` in creator | custom builders forced to untrusted flow; credential only in drycc lifecycle |
| Steal real registry credential (trusted builder) | creator env | root env + lifecycle env filter + uid separation |
| Overwrite other tenants' images | push to other repos | untrusted code holds no usable credential |
| Read all tenants' source | storage credential | `env -i` + erased after use |
| Reach Kubernetes API | in-cluster network | NetworkPolicy private-range deny + no SA token |
| Read host/toolchain files | filesystem | no shared mounts into build containers |
| Control nested podman | podman socket | not mounted in publish mode |
| Escape to Pod / node | runtime / kernel CVE | rootless uid 1001 + seccomp + kata |

## 12. Residual Risk: Nested Container Escape

Container escape is a real, repeatedly-demonstrated risk class. Historical
precedents relevant to this architecture:

- runtime layer: runc `CVE-2019-5736`, `CVE-2024-21626` (Leaky Vessels),
  `CVE-2025-31133/52565/52881`; buildah `CVE-2024-1753`, `CVE-2024-11218`.
- kernel layer: `CVE-2022-0185` (userns → CAP_SYS_ADMIN → host root, used
  against hardened kCTF), `CVE-2022-0847` (DirtyPipe).
- VM layer: kata `CVE-2026-24834` (container→guest, host not reached),
  `GHSA-2gv2-cffp-j227` (guest→host via unsandboxed virtiofsd).

Mitigations already present or to add:

1. **rootless podman** maps phase-container root to Pod uid 1001. runc's own
   advisories state user namespaces block the most severe escape primitives;
   a successful escape yields an unprivileged Pod user, not node root.
2. **seccomp**: add `seccompProfile: RuntimeDefault` to the builder Job
   template (`../builder/charts/builder/files/job.yaml`). This blocks
   `unshare(CLONE_NEWUSER)`, cutting the userns-abuse chain used by
   `CVE-2022-0185`-class exploits.
3. **kata** (where the Job runs under it) adds an independent VM boundary for
   the Pod→node step. `prebuild` no longer requires rshared root propagation,
   but the build role remains privileged and kata compatibility still must be
   verified rather than assumed.
4. **NetworkPolicy** already denies private ranges, so a successful escape
   still cannot reach cluster-internal services. The IPv4 public-egress rule
   also excludes link-local (169.254.0.0/16), so build code cannot reach the
   cloud metadata service (169.254.169.254) and its node IAM credentials.
5. **gVisor (runsc)**: nested build containers run under runsc — podman build
   RUN steps via `--isolation=oci`, pack phase containers via the podman
   service — so untrusted build code reaches a userspace kernel (Sentry), not
   the host kernel. This severs the direct kernel-LPE path; a sandbox escape
   lands on the unprivileged Pod user and still needs a second, independent
   step to reach the node. The runsc wrapper pins `--overlay2=none` (buildah
   layer commits), `--ignore-cgroups` (rootless), and `--network=host`
   (netstack has no usable nested interface). Note `/tmp` inside a build step
   is an in-memory tmpfs that does not persist across RUN steps.

The socket in the main container is only reachable after a successful escape;
even then, its credential file contains only the per-Job gateway value, whose
read/write authority is limited to the current app repository (Section 7).

## 13. Implementation Plan

Phase 1 — trust selection and env hygiene (imagebuilder):

1. Add builder selection from `project.toml` and the trust decision
   (Section 5), including the `--lifecycle-image` fallback for non-platform
   builders. Done: `pack-builder-config` (platform builder stays trusted) and
   `buildpack-custom-builder` (descriptor builder runs the untrusted flow).
2. Add the `env -i` whitelist wrapper for pack and podman invocations
   (Section 8). Done: `run_scrubbed` in `rootfs/imagebuilder/build`.
3. Add the credential-hygiene unset/cleanup lines (Section 9).
4. Dockerfile: remove the blanket `/opt/drycc` chown after verifying runtime
   write needs.

Phase 2 — job hardening (builder):

5. Add `seccompProfile: RuntimeDefault` to the Job template.
6. (Optional, separate concern) move Job secrets to `secretKeyRef`.

Phase 3 — role-scoped credential devaluation (imagebuilder roles done):

7. Split source, foreground gateway and build-only entrypoints; use per-Job
   random credentials and repo-scoped reads/writes (Section 7). Covered by
   `fetch-source-extract-cleanup`, `registry-oncluster-tls`,
   `registry-oncluster-no-http-fallback`, `registry-foreground-pid1`, and
   `build-only-external-gateway`.

Phase 4 — tests and docs:

8. Flip/extend functional scenarios for trust selection and `env -i`; update
   e2e assertions and README to state the rules.

Each phase ships independently and is testable on its own.

## 14. Verification Checklist

- [x] `prebuild` never invokes `mount --make-rshared /`; chown/gosu and the
      privileged outer build behavior remain unchanged.
- [x] `fetch-source` downloads/extracts/cleans through a private destination;
      build-only mode rejects `TAR_PATH` and never starts Caddy.
- [x] The foreground gateway accepts only loopback `GATEWAY_HOST`, remains PID
      1, and denies cross-repository reads/writes, `_catalog`, and traversal.
- [x] On-cluster HTTPS uses `drycc-registry:5000` and the mounted CA with no
      HTTP fallback; off-cluster Basic/Bearer behavior remains supported.
- [x] No `project.toml` builder → platform builder used with `--trust-builder`.
- [ ] `project.toml` with a custom builder → untrusted flow with the drycc
      lifecycle image; privileged phases run the drycc lifecycle.
- [ ] A `project.toml` builder containing whitespace or extra flags is rejected
      (no argv injection into pack).
- [ ] A `.drycc` `build.docker` containing whitespace or a leading-dash path is
      rejected (no argv injection into podman build).
- [ ] A pack known-trusted builder → creator flow without an explicit
      `--trust-builder` flag (pack resolves it automatically).
- [x] `.build-arg` containing a bare `DRYCC_REGISTRY_PASSWORD` line yields an
      empty value in the build environment (env -i), not the secret.
- [x] A compromised build cannot read the real registry credential from any
      container it can reach (constructed-Job environment, files and mounts).
- [x] The caddy admin API (`localhost:2019`) is unreachable from a build
      container; loading a config that prints `GATEWAY_AUTH` fails.
- [x] A stolen build credential is rejected by the real registry and scoped to
      the current app repo in the integrated on-cluster Basic flow.
- [ ] A stolen build credential is rejected by the real registry and scoped to
      the current app repo in a rootful off-cluster Bearer build (only the
      rootless real-gateway Bearer check and L1 coverage are available).
- [ ] `seccompProfile: RuntimeDefault` does not break rootless podman builds.

## 15. Accepted Residual Risks

- Source exfiltration over the public internet is inherent (builds must fetch
  dependencies); mitigated by audit, not blocked.
- A compromised build controls the content of the app image it produces; this
  is accepted and handled by runtime isolation.
- Denial of service within the Job is bounded by the existing Job resource
  limits and `activeDeadlineSeconds`.
- A kernel/hypervisor zero-day chain remains theoretically possible; the
  layered defenses in Section 12 are the mitigation, not a guarantee.
- The per-Job gateway credential still grants read/write access to the current
  app repository until the Job terminates. It cannot read `_catalog`, traverse
  paths, or access another repository; the gateway and Job lifetimes bound its
  usefulness.

## 16. Integrated Kubernetes acceptance

The authoritative Task 4 run used the reviewed registry chart/image,
imagebuilder production image, and builder chart plus the real
`newImagebuilderJob` constructor in an isolated `lvm-mn` namespace. All 27
required rows passed, including real source fetch/extract, gateway readiness,
a deliberate post-main-start Caddy SIGTERM followed by restart/authenticated
recovery and native-sidecar teardown, ordinary-upgrade certificate reuse,
CA-verified HTTPS with wrong-CA/no-fallback failure,
current/cross-repository policy, container and trusted buildpack builds,
gVisor, multi-ptype, latest/cache and previous-image reuse, success and
failure native-sidecar lifecycles, build-log selection, role-scoped Secret
absence, unchanged release names, fresh source/image SHA-256 equality, and
fresh-pull archive inspection (expected RUN marker and exactly 65536 bytes).

No-fallback acceptance is protocol-sensitive: a deliberate plaintext HTTP
canary proves that the real registry emits an HTTP-to-HTTPS log marker, and a
separate wrong-CA-only registry log window must contain zero such attempts.
The second build must explicitly restore SBOM data from the previous image and
completely reuse its app layers before the previous-image row can pass. The
mid-run scenario captures the prior gateway termination and previous logs while
the restarted gateway is ready and main is still running, then separately
requires a successful terminal Job and final sidecar teardown. Source/image
hashes are generated and compared on every run rather than inherited from an
older evidence directory. EXIT cleanup is independently queried afterward;
preserved evidence includes the
exact commands, raw outputs, return codes, and zero/no-match counts for every
namespace, port-forward, temporary-container, local/loaded-image,
work-directory, and node-archive-cache class.

The full matrix, exact commands, fresh evidence paths, independently auditable
cleanup proof, and unexecuted coverage are in
`../plans/2026-12-12-imagebuilder-credential-isolation-results.md`.
Destructive CA rotation, rootful off-cluster Bearer builds, untrusted custom
lifecycle variants, clear-cache, the production builder stack, Kata/seccomp and
other runners are explicitly not claimed by that run.
