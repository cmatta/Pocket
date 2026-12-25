#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
IPOD_STAGE_ONLY=1 ./build.sh
TEST_FIXTURE=1 ./build.sh
IPOD_CLI=.build/candidate/ipod python3 test.py -v
