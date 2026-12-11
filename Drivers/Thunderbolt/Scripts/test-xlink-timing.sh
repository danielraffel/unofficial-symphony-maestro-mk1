#!/bin/bash
# The MSG_BYTE busy wait must match the original XLink driver's 100 us cadence.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Compile the real driver source against the existing host harness and drive
# SendXLinkCommandOn with a fake TX-busy register. The harness checks both a
# successful N-observation delay and the 100 ms failure bound.
bash "$SCRIPT_DIR/../run-tests.sh" --xlink-timing-only
echo "XLink MSG_BYTE timing behavior: PASS"
