#!/usr/bin/env bash
set -Eeuo pipefail

readonly tests_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly hardware_dir="$(cd -- "${tests_dir}/.." && pwd)"
readonly trixie_image="debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0"
readonly go_image="golang:1.26.11-trixie@sha256:9d04cecbc3a5e9781700b86e19d52cb120f13a4bd201f5efb35de29e4c25ba1d"

if [[ "${MODEMDECK_HARDWARE_TEST_CONTAINER:-}" != "1" ]]; then
  docker run --rm \
    -e MODEMDECK_HARDWARE_TEST_CONTAINER=1 \
    -v "${hardware_dir}:/hardware:ro" \
    "${trixie_image}" \
    /hardware/tests/run.sh

  docker run --rm \
    -e GOTOOLCHAIN=local \
    --mount type=volume,source=modemdeck-hardware-go-mod,target=/go/pkg/mod \
    --mount type=volume,source=modemdeck-hardware-go-build,target=/root/.cache/go-build \
    -v "${hardware_dir}/ownership:/workspace:ro" \
    -w /workspace \
    "${go_image}" \
    go test -mod=readonly ./...
  exit
fi

"${tests_dir}/static-test.sh"
"${tests_dir}/supervisor-test.sh"
