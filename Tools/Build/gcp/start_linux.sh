#!/bin/bash
# Startup script of a Linux build VM: run one GitHub job.
# It must not shut the VM down. A stopped VM loses its deletion timer but still pays for its disk.
set -euo pipefail
JIT="$(curl -fsS -H 'Metadata-Flavor: Google' \
    http://metadata.google.internal/computeMetadata/v1/instance/attributes/jit-config)"
cd /opt/actions-runner
# Unreal refuses to run as root.
exec runuser -u runner -- env HOME=/home/runner PATH=/usr/local/bin:/usr/bin:/bin ./run.sh --jitconfig "$JIT"
