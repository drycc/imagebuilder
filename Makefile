SHORT_NAME ?= imagebuilder
DRYCC_REGISTRY ?= ${DEV_REGISTRY}
PLATFORM ?= linux/amd64,linux/arm64

export GO15VENDOREXPERIMENT=1

IMAGE_PREFIX ?= drycc

include versioning.mk

SHELL_SCRIPTS = $(wildcard _scripts/*.sh) \
				rootfs/usr/local/bin/* \
				rootfs/imagebuilder/* \
				$(wildcard _tests/*.sh)

# The following variables describe the containerized development environment
# and other build options
DEV_ENV_IMAGE := ${DEV_REGISTRY}/drycc/go-dev
DEV_ENV_WORK_DIR := /opt/drycc/go/src/${REPO_PATH}
DEV_ENV_CMD := podman run --rm -v ${CURDIR}:${DEV_ENV_WORK_DIR} -w ${DEV_ENV_WORK_DIR} ${DEV_ENV_IMAGE}
DEV_ENV_CMD_INT := podman run -it --rm -v ${CURDIR}:${DEV_ENV_WORK_DIR} -w ${DEV_ENV_WORK_DIR} ${DEV_ENV_IMAGE}

all: build podman-build podman-push

bootstrap:
	@echo Nothing to do.

build:
	@echo Nothing to do.

podman-build:
	podman build ${CONTAINER_BUILD_FLAGS} --build-arg CODENAME=${CODENAME} --build-arg DEV_REGISTRY=${DEV_REGISTRY} -t ${IMAGE} -f rootfs/Dockerfile rootfs
	podman tag ${IMAGE} ${MUTABLE_IMAGE}

deploy: podman-build podman-push

kube-pod: kube-service
	kubectl create -f ${POD}

kube-secrets:
	- kubectl create -f ${SEC}

secrets:
	perl -pi -e "s|access-key-id: .+|access-key-id: ${key}|g" ${SEC}
	perl -pi -e "s|access-secret-key: .+|access-secret-key: ${secret}|g" ${SEC}
	echo ${key} ${secret}

kube-service: kube-secrets
	- kubectl create -f ${SVC}

kube-clean:
	- kubectl delete rc drycc-${SHORT_NAME}-rc

check-podman:
	@if [ -z $$(which podman) ]; then \
	  echo "Missing \`podman\` client which is required for development"; \
	  exit 2; \
	fi

test: test-style test-functional

test-style:
	${DEV_ENV_CMD} shellcheck $(SHELL_SCRIPTS)

podman-build-test: check-podman
	podman build --build-arg CODENAME=${CODENAME} --build-arg DEV_REGISTRY=${DEV_REGISTRY} -t ${IMAGE}.test -f rootfs/Dockerfile.test rootfs

test-functional: podman-build-test
	podman run --privileged --rm -e SKIP_PREBUILD -e DEV_REGISTRY=${DEV_REGISTRY} -e CODENAME=${CODENAME} -v ${CURDIR}:/test -w /test ${IMAGE}.test bash /test/_tests/functional-test.sh

test-e2e:
	PROFILE=core bash _tests/imagebuilder-e2e.sh

test-e2e-extended:
	PROFILE=extended bash _tests/imagebuilder-e2e.sh

.PHONY: all bootstrap build podman-build podman-push deploy kube-pod kube-secrets \
	secrets kube-service kube-clean test check-podman test-style podman-build-test \
	test-functional test-e2e test-e2e-extended
