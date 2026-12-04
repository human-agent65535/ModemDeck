#!/bin/sh

set -eu

tests_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "${tests_dir}/../.." && pwd)

"${tests_dir}/static-test.sh"
"${tests_dir}/release-workflow-test.sh"
"${tests_dir}/component-paths-test.sh"
"${tests_dir}/release-image-plan-test.sh"
# The release manifest verifier runs in the Node image install.sh uses.
docker run --rm \
    --network none \
    --read-only \
    --user 65534:65534 \
    --mount type=bind,source="$repo_dir",target=/workspace,readonly \
    --entrypoint node \
    "$(sed -n 's/^ARG NODE_IMAGE=//p' "${repo_dir}/Dockerfile")" \
    /workspace/deploy/tests/release-manifest-verifier-test.mjs
"${tests_dir}/install-check-test.sh"
"${tests_dir}/install-behavior-test.sh"

printf '%s\n' "deployment-tests: ok"
