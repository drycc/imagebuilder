# Drycc Imagebuilder — Agent Instructions

> Component of the Drycc Workflow platform. `../workflow/AGENTS.md` defines
> the platform-wide rules — Language, commit format, design and test
> discipline, the Controller API contract, CI-injected build variables
> (DEV_REGISTRY/CODENAME), and the integration architecture — and they
> apply in full here. This file adds only the rules specific to this
> repository; update it in the same commit that changes them.

## Project

Builds application images for the platform: the v3 builder unifies the
building model around CNCF buildpacks and also supports Dockerfile-format
builds, selected with `DRYCC_STACK` (`container` or `buildpack`). Build
steps execute in a gVisor sandbox with a scrubbed environment.

## Build and Test

- `make test` — `test-style` plus the containerized functional suite
- `make test-e2e`, `make test-e2e-extended` — kind-based suites
- `make podman-build` — build the image
