#!/usr/bin/env bash
# perf-build.sh — compare crun vs runsc build wall-time on realistic loads.
#
# Isolates the runtime's cost from imagebuilder's orchestration by driving
# `podman build --isolation=oci` directly against a load, switching the OCI
# runtime via CONTAINERS_CONF. Run on a rootful podman agent (nested builds
# need it).
#
# Usage:
#   perf-build.sh <crun-containers.conf> <runsc-containers.conf> [runs]
#     crun-containers.conf   podman config selecting crun (stack default)
#     runsc-containers.conf  podman config whose runtime points at the
#                            /usr/local/bin/runsc-wrapper
#     runs                   iterations per load per runtime (default 3)
#
# Loads cover the shapes that stress runsc's syscall/gofer path: a synthetic
# fork+file churn load, plus npm/pip/make dependency builds.
set -Eeuo pipefail

CRUN_CONF=${1:?crun containers.conf path required}
RUNSC_CONF=${2:?runsc containers.conf path required}
RUNS=${3:-3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Each load is a directory with a Dockerfile. Real loads pull public base
# images and fetch packages from the internet.
make_loads() {
  mkdir -p "$WORK/io" "$WORK/npm" "$WORK/pip" "$WORK/make"

  # Synthetic fork+file churn (worst case for the Sentry's syscall path).
  cat > "$WORK/io/Dockerfile" <<'EOF'
FROM busybox
RUN mkdir -p /work && for i in $(seq 1 2000); do echo "line $i" > /work/f$i; done
RUN for i in $(seq 1 2000); do cat /work/f$i >/dev/null; done
RUN for i in $(seq 1 2000); do rm /work/f$i; done
EOF

  cat > "$WORK/npm/Dockerfile" <<'EOF'
FROM node:20-slim
WORKDIR /app
RUN npm install --no-audit --no-fund lodash express react
EOF

  cat > "$WORK/pip/Dockerfile" <<'EOF'
FROM python:3.12-slim
RUN pip install --no-cache-dir requests numpy flask
EOF

  cat > "$WORK/make/Dockerfile" <<'EOF'
FROM gcc:13
RUN mkdir -p /work && for i in $(seq 1 60); do printf 'int f%d(){return %d;}\n' "$i" "$i" > /work/m$i.c; done
RUN for f in /work/m*.c; do gcc -c "$f" -o "${f%.c}.o"; done
EOF
}

# time_one <load-dir> <conf> -> prints seconds
time_one() {
  local dir=$1 conf=$2 start end
  start=$(date +%s%N)
  CONTAINERS_CONF="$conf" podman build --no-cache --isolation=oci --network host \
    -t "perf-$(basename "$dir")" "$dir" >/dev/null 2>&1
  end=$(date +%s%N)
  awk "BEGIN{printf \"%.2f\", ($end-$start)/1e9}"
}

median() {  # read "N\nN\nN" on stdin -> median
  sort -n | awk '{a[NR]=$1} END{if(NR%2)print a[(NR+1)/2];else printf "%.2f",(a[NR/2]+a[NR/2+1])/2}'
}

make_loads
printf '%-8s %10s %10s %8s\n' LOAD CRUN RUNSC RATIO
for load in io npm pip make; do
  for runtime in crun runsc; do
    conf=$CRUN_CONF; [ "$runtime" = runsc ] && conf=$RUNSC_CONF
    : > "$WORK/$load.$runtime.times"
    for _ in $(seq 1 "$RUNS"); do
      time_one "$WORK/$load" "$conf" >> "$WORK/$load.$runtime.times"; echo >> "$WORK/$load.$runtime.times"
    done
  done
  c=$(median < "$WORK/$load.crun.times")
  r=$(median < "$WORK/$load.runsc.times")
  ratio=$(awk "BEGIN{printf \"%.2fx\", $r/$c}")
  printf '%-8s %10s %10s %8s\n' "$load" "$c" "$r" "$ratio"
done
