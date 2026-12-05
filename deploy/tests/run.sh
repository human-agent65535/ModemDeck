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
# Exercise the release installer with Debian 12's default awk.
docker run --rm --network none --read-only --user 65534:65534 \
    --tmpfs /tmp:exec,mode=1777 \
    --mount type=bind,source="$repo_dir",target=/workspace,readonly \
    "$(sed -n 's/^ARG GO_IMAGE=//p' "${repo_dir}/Dockerfile")" \
    sh -ec '
        awk -W version 2>/dev/null | head -n 1
        awk "BEGIN { exit (\"aa\" ~ /a{2}/) }"
        exec /workspace/deploy/tests/install-behavior-test.sh --release-digests
    '
"${tests_dir}/install-behavior-test.sh" --partial-repair
"${tests_dir}/install-behavior-test.sh" --prepare-data
"${tests_dir}/install-behavior-test.sh" --late-rollback
"${tests_dir}/install-behavior-test.sh" --release-rollback
"${tests_dir}/install-behavior-test.sh" --extra-service
"${tests_dir}/install-behavior-test.sh" --release-to-git
"${tests_dir}/install-behavior-test.sh" --release-to-git legacy
"${tests_dir}/install-behavior-test.sh"

printf '%s\n' "deployment-tests: ok"
