ARG CODENAME
ARG DEV_REGISTRY
FROM ${DEV_REGISTRY}/drycc/base:${CODENAME}

ARG DRYCC_UID=1001 \
  DRYCC_GID=1001 \
  DRYCC_HOME_DIR=/home/drycc \
  JQ_VERSION="1.8.2" \
  YQ_VERSION="4.54.1" \
  PODMAN_VERSION="6.1.4" \
  RCLONE_VERSION="1.75.2" \
  CADDY_VERSION="2.11.8" \
  PACK_VERSION="0.40.10" \
  GOSU_VERSION="1.20" \
  GVISOR_VERSION="20261207.3"

RUN groupadd drycc --gid ${DRYCC_GID} \
  && useradd drycc -u ${DRYCC_UID} -g ${DRYCC_GID} -s /bin/bash -m -d ${DRYCC_HOME_DIR}

# Bake the build-time user into the runtime environment: prebuild drops
# privileges to this UID/GID, and Builder-created Jobs never set them.
# Referencing the ARGs keeps ENV in sync when the image is rebuilt with a
# different user.
ENV DRYCC_UID=${DRYCC_UID} DRYCC_GID=${DRYCC_GID}

ADD . /

RUN install-packages procps psmisc \
  && install-stack jq $JQ_VERSION \
  && install-stack yq $YQ_VERSION \
  && install-stack podman $PODMAN_VERSION \
  && install-stack gvisor $GVISOR_VERSION \
  && install-stack rclone $RCLONE_VERSION \
  && install-stack caddy $CADDY_VERSION \
  && install-stack pack $PACK_VERSION \
  && install-stack gosu $GOSU_VERSION \
  && usermod --add-subuids 200000-201000 --add-subgids 200000-201000 drycc \
  && chown -R ${DRYCC_UID}:${DRYCC_GID} /opt/drycc \
  && rm -rf \
      /usr/share/doc \
      /usr/share/man \
      /usr/share/info \
      /usr/share/locale \
      /var/lib/apt/lists/* \
      /var/log/* \
      /var/cache/debconf/* \
      /etc/systemd \
      /lib/lsb \
      /lib/udev \
      /usr/lib/`echo $(uname -m)`-linux-gnu/gconv/IBM* \
      /usr/lib/`echo $(uname -m)`-linux-gnu/gconv/EBC* \
  && mkdir -p /usr/share/man/man{1..8}

WORKDIR /workspace

ENTRYPOINT ["init-stack", "/imagebuilder/prebuild", "/imagebuilder/build"]
