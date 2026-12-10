#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests the locked-image health port reader on Dockerfile fixtures (#131).
#
#   ci/health-port_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/health-port.sh"
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }

# run NAME PORT: read the Dockerfile on stdin.
run() {
  local name=$1 want=$2 got
  if got=$(dockerfile_health_port) && [ "$got" = "$want" ]; then ok "$name"; else
    fail "$name: got '$got', want '$want'"; fi
}

run "standalone TLS port" 8443 <<'EOF'
FROM scratch
ENV HEALTH_PORT=8443
EOF
run "llmproxy with the TLS port" 8443 <<'EOF'
FROM scratch
ENV LAUNCH_CMD="llmproxy" HEALTH_PORT=8443
EOF
run "plaintext port after the launch command" 8444 <<'EOF'
FROM scratch
ENV LAUNCH_CMD="x" HEALTH_PORT=8444
EOF
run "legacy ENV key value" 8443 <<'EOF'
FROM scratch
ENV HEALTH_PORT 8443
EOF
run "lowercase env and a quoted value" 8444 <<'EOF'
FROM scratch
env HEALTH_PORT="8444"
EOF
run "continued ENV instruction" 8443 <<'EOF'
FROM scratch
ENV LAUNCH_CMD=x \
    HEALTH_PORT=8443
EOF
run "the final stage overrides the builder" 8443 <<'EOF'
FROM scratch AS builder
ENV HEALTH_PORT=8444
from builder
ENV HEALTH_PORT=8443
EOF
run "the final stage must set its own port" '' <<'EOF'
FROM scratch AS builder
ENV HEALTH_PORT=8443
from builder
ENTRYPOINT ["launcher"]
EOF
run "the last assignment wins" 8443 <<'EOF'
FROM scratch
ENV HEALTH_PORT=8444
ENV HEALTH_PORT=5000 HEALTH_PORT=8443
EOF
run "a commented-out ENV sets no port" '' <<'EOF'
FROM scratch
  # ENV HEALTH_PORT=8443
EOF
run "a comment inside a continuation is ignored" 8443 <<'EOF'
FROM scratch
ENV LAUNCH_CMD=x \
    # HEALTH_PORT=5000
    HEALTH_PORT=8443
EOF
run "assignment text inside another value sets no port" '' <<'EOF'
FROM scratch
ENV LAUNCH_CMD='x HEALTH_PORT=8444 y'
ENV MESSAGE launch with HEALTH_PORT=8444
EOF

# Representative final-stage excerpts from the locked images.
run "tenantecho sets the command and port together" 8444 <<'EOF'
FROM ${BASE_IMAGE}
ARG TARGETARCH
COPY bin/tenantecho-linux-${TARGETARCH} /usr/local/bin/tenantecho
USER 65532
COPY --from=launcher /launcher-${TARGETARCH} /usr/local/bin/launcher
ENV LAUNCH_CMD="tenantecho" HEALTH_PORT=8444
ENTRYPOINT ["launcher"]
EOF
run "kernel sets the port before the Java command" 8444 <<'EOF'
FROM gcr.io/distroless/java25-debian13@sha256:954d156a5bc4f3a7ccd53b2e07cb7b246f50a0ccd77713a7fb735e8d86432815
USER nonroot
ENV HEALTH_PORT=8444
ENV LAUNCH_CMD="java -XX:+UseG1GC -XX:MaxGCPauseMillis=200 -XX:InitiatingHeapOccupancyPercent=45 -XX:+UseStringDeduplication -XX:+UseContainerSupport -XX:MaxRAMPercentage=75.0 -XX:MinRAMPercentage=50.0 -XX:+ExitOnOutOfMemoryError -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/tmp/kernel-heapdump.hprof -Djava.net.preferIPv4Stack=true -Dio.netty.recycler.maxCapacityPerThread=0 -jar /app/kernel.jar"
ENTRYPOINT ["launcher"]
EOF
run "eventbus sets the port after the Java command" 8444 <<'EOF'
FROM gcr.io/distroless/java21-debian13@sha256:29750d2a367acdc928604e0e188e7ca8025ee29b0e6d19eae15a72e4e43dc8fe
USER nonroot
ENV LAUNCH_CMD="java -XX:+UseG1GC -XX:MaxGCPauseMillis=20 -XX:InitiatingHeapOccupancyPercent=35 -Djava.awt.headless=true -jar /app/event-bus.jar"
ENV HEALTH_PORT=8444
VOLUME /var/lib/eventbus/data
ENTRYPOINT ["launcher"]
EOF

[ "$failed" = 0 ] && echo "health port tests passed" || { echo "health port tests failed"; exit 1; }
