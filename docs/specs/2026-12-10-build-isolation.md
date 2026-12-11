# Imagebuilder Build Isolation and Credential Devaluation

Status: partially implemented. The authenticating gateway (Section 7) is
implemented in `rootfs/imagebuilder/registry` for both on-cluster and
off-cluster registries, trust selection (Section 5) and the env -i whitelist
(Section 8) are implemented in `rootfs/imagebuilder/build`. Covered by the
functional suite (`registry-oncluster-proxy`, `registry-gateway-bearer`,
`buildpack-custom-builder`) and the e2e suite (`container-build-bearer`).
Nested build containers additionally run under gVisor (runsc) — see Section
12 item 5.
Pending: the Dockerfile `/opt/drycc` hardening (Section 9) and the Job
`seccompProfile` (Section 12).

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
builder Job env (platform secrets)
  │
  ├─ real registry credential ──► pack keychain (~/.docker/config.json)
  │                                 │
  │                                 ├─ trusted builder: creator container
  │                                 │     (platform / pack-known builder)
  │                                 │
  │                                 └─ untrusted builder: drycc lifecycle
  │                                       container ONLY (analyze/restore/export)
  │
  └─ storage credential ────────► get_object ONLY (erased after use)

imagebuilder Pod (uid 1001, rootless podman)
  │
  ├─ pack process: env -i whitelist (no secrets in its environment)
  │
  └─ nested phase containers (untrusted code)
        ├─ trusted creator: real credential present but unreadable from
        │   buildpack/app code (root process env + lifecycle env filter)
        ├─ untrusted detect/build: NO credential at all
        └─ network: pod egress only (NetworkPolicy)
```

The trust anchors are: the platform builder, pack's built-in known-trusted
builder list, and the platform-supplied lifecycle image used for untrusted
builders.

## 4. Design Principles

1. **Untrusted code never holds a usable credential.** Trusted builders keep
   credentials behind lifecycle env filtering and uid separation; custom
   builders are forced onto the untrusted flow where credentials only exist in
   the platform lifecycle container.
2. **Use pack's native trust model instead of inventing one.** The platform
   builder is trusted explicitly, pack's built-in known-trusted builders are
   trusted automatically, and everything else is untrusted by default.
3. **Whitelist process environments.** Every external command that runs with
   untrusted input gets a scrubbed environment, so future secret injections are
   denied by default.
4. **Optional proxy devaluation.** A local authenticating proxy with a random
   per-build credential can additionally remove the real credential from every
   build container, as defense in depth (Section 7).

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
routes registry access through a local authenticating gateway
(`/imagebuilder/registry`). The gateway process holds the real registry
credential; pack/podman authenticate with a random per-build credential, so a
stolen build credential is worthless, and `CNB_REGISTRY_AUTH` / the keychain
file contain only that random value. The real credential never enters pack or
any build container.

The gateway detects the upstream's authentication scheme from its `/v2/`
challenge and adapts:

- **Basic** (the in-cluster registry): every gateway request requires the
  random credential; the real Basic credential is injected upstream.
- **Bearer** (external registries): the challenge realm is rewritten to the
  gateway; the token endpoint is proxied with the real Basic credential and the
  token scope is forced to the current app's repository, so a stolen token is
  powerless outside that repository even against the upstream directly.

The gateway is hardened so a build container on the shared network namespace
cannot abuse it: the caddy admin API is disabled (`admin off`), the gateway
process runs with a minimal environment (only the `GATEWAY_*` placeholders, not
the job secrets), and the readiness probe requires a real HTTP answer.

## 7. Proxy Devaluation (implemented for both registry modes)

A local authenticating proxy holds the real registry credential while
pack/podman use a per-build random credential. This upgrades Section 6's
software-correctness boundary into physical removal of the real credential from
every build container.

- proxy listens on `127.0.0.1:5555` (or the injected on-cluster proxy port),
  injects the real `Authorization` header upstream, and scopes writes to
  `/v2/<current-app-repo>/`.
- pack/podman log in with the random credential, so `CNB_REGISTRY_AUTH` and
  `~/.docker/config.json` hold only a worthless value.
- a stolen build credential then permits pushing to the current app's repo
  only, during this Job's lifetime.

Implemented with caddy v2, configuration only: `basic_auth` (bcrypt hash from
`caddy hash-password`, passed via the `{env.GATEWAY_HASH}` placeholder) +
`reverse_proxy` `header_up`/`header_down` + path/method matchers, started via
`caddy run --config <file> --adapter caddyfile`.

The upstream scheme (HTTPS first, then HTTP) is probed, not inferred from the
auth mode; only a clean registry answer (200/401) selects a scheme and anything
else fails closed, so the real credential is never silently downgraded to
plaintext HTTP.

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
- `unset DRYCC_STORAGE_ACCESSKEY DRYCC_STORAGE_SECRETKEY` and remove
  `~/.config/rclone/rclone.conf` after `get_object` completes.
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
   the Pod→node step. Whether the imagebuilder Job itself runs under kata
   (given the `mount --make-rshared /` privilege requirement) must be verified
   and recorded as an explicit assumption.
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
even then, the credential file it can read is scoped by the trust flow
(Section 6), and is worthless if the optional proxy devaluation (Section 7) is
enabled.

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

Phase 3 — proxy devaluation (imagebuilder, on-cluster done):

7. Add the caddy authenticating gateway with per-build random credentials and
   repo-scoped writes (Section 7). Done for on-cluster; the
   `registry-oncluster-proxy` scenario asserts the generated gateway config and
   the random-credential login.

Phase 4 — tests and docs:

8. Flip/extend functional scenarios for trust selection and `env -i`; update
   e2e assertions and README to state the rules.

Each phase ships independently and is testable on its own.

## 14. Verification Checklist

- [ ] No `project.toml` builder → platform builder used with `--trust-builder`.
- [ ] `project.toml` with a custom builder → untrusted flow with the drycc
      lifecycle image; privileged phases run the drycc lifecycle.
- [ ] A `project.toml` builder containing whitespace or extra flags is rejected
      (no argv injection into pack).
- [ ] A `.drycc` `build.docker` containing whitespace or a leading-dash path is
      rejected (no argv injection into podman build).
- [ ] A pack known-trusted builder → creator flow without an explicit
      `--trust-builder` flag (pack resolves it automatically).
- [ ] `.build-arg` containing a bare `DRYCC_REGISTRY_PASSWORD` line yields an
      empty value in the build environment (env -i), not the secret.
- [ ] A compromised build cannot read the real registry credential from any
      container it can reach.
- [ ] The caddy admin API (`localhost:2019`) is unreachable from a build
      container; loading a config that prints `GATEWAY_AUTH` fails.
- [ ] A stolen build credential is rejected by the real registry and scoped to
      the current app repo (Basic and Bearer).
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
- **Read isolation is not enforced by the gateway.** Write requests are scoped
  to the current app's repository, but read requests (manifest/blob GET, and
  `_catalog`) are forwarded with the real credential, so a build that holds the
  random per-build credential can read other tenants' images. This matches the
  on-cluster registry's existing anonymous-pull model; if cross-tenant image
  confidentiality becomes a requirement, restrict reads to the current
  repository (and block `_catalog`) or scope the upstream credential.
