#!/bin/sh

# GitHub expressions are intentionally matched as literal single-quoted text.
# shellcheck disable=SC2016

set -eu

tests_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "${tests_dir}/../.." && pwd)
workflow="${repo_dir}/.github/workflows/publish-images.yml"
checks_workflow="${repo_dir}/.github/workflows/checks.yml"
planner="${repo_dir}/deploy/release-image-plan.sh"

fail() {
    printf 'release-workflow-test: %s\n' "$*" >&2
    exit 1
}

[ -f "$workflow" ] || fail "release image workflow is missing"
[ -x "$planner" ] || fail "release image planner is missing or not executable"

grep -Fq '      - "v[0-9]+.[0-9]+.[0-9]+"' "$workflow" ||
    fail "workflow is not restricted to stable release tags"
grep -Fq '  workflow_dispatch:' "$workflow" ||
    fail "workflow cannot backfill an existing stable release"
grep -Fq '      release_tag:' "$workflow" ||
    fail "release backfill does not require an explicit tag"
grep -Fq '      include_hardware:' "$workflow" ||
    fail "release backfill cannot explicitly include Hardware"
grep -Fq 'RELEASE_TAG} does not match VERSION' "$workflow" ||
    fail "workflow does not require the tag to match VERSION"
grep -Fq 'git cat-file -t "${RELEASE_REF}"' "$workflow" ||
    fail "workflow does not require an annotated release tag"

for permission in \
    'attestations: write' \
    'contents: read' \
    'id-token: write' \
    'packages: write'
do
    grep -Fq "$permission" "$workflow" ||
        fail "workflow permission is missing: ${permission}"
done

for matrix_contract in \
    'image=modemdeck' \
    'image=modemdeck-web' \
    'image=modemdeck-updater' \
    'image=modemdeck-hardware' \
    'target=web-runtime' \
    'target=updater-runtime'
do
    grep -Fq "$matrix_contract" "$planner" ||
        fail "release image contract is incomplete: ${matrix_contract}"
done

grep -Fq 'deploy/release-image-plan.sh' "$workflow" ||
    fail "release workflow does not use the component planner"
grep -Fq 'for component in api web updater hardware' "$planner" ||
    fail "planner does not evaluate every component independently"
grep -Fq 'append_component "$component" build' "$planner" ||
    fail "planner does not mark changed components for rebuild"
grep -Fq 'append_component "$component" retain' "$planner" ||
    fail "planner does not retain unchanged component images"
# Per-component path rules live in the shared map and its case table
# (component-paths-test.sh, release-image-plan-test.sh).
grep -Fq '/component-paths.sh"' "$planner" ||
    fail "planner does not use the shared path-to-component map"
grep -Fq 'modemdeck_path_affects "$component"' "$planner" ||
    fail "planner does not classify changed paths per component"
grep -Fq 'release manifest must pin the tested Cloudflared tag and sha256 digest' \
    "$workflow" || fail "release workflow does not validate the Cloudflared pin"
grep -Fq 'matrix: ${{ fromJSON(needs.release.outputs.image-matrix) }}' "$workflow" ||
    fail "release jobs do not use the validated component matrix"
grep -Fq "if: needs.release.outputs.image-count != '0'" "$workflow" ||
    fail "release workflow does not permit a release with no new images"

grep -Fq 'platforms: linux/amd64,linux/arm64' "$workflow" ||
    fail "release images are not multi-architecture"
grep -Fq "if: matrix.mode == 'build'" "$workflow" ||
    fail "release workflow does not separate rebuilds from retained images"
grep -Fq 'docker buildx imagetools create' "$workflow" ||
    fail "release workflow does not copy unchanged images to the shared tag"
grep -Fq 'subject-digest: ${{ steps.image.outputs.digest }}' "$workflow" ||
    fail "release image digest is not attested"
grep -Fq 'org.opencontainers.image.source=https://github.com/${{ github.repository }}' \
    "$workflow" || fail "release images are not linked to their source repository"
grep -Fq '${{ env.IMAGE }}:sha-${{ needs.release.outputs.vcs-ref }}' "$workflow" ||
    fail "release images do not have an immutable source revision tag"
grep -Fq '          ref: ${{ needs.release.outputs.vcs-ref }}' "$workflow" ||
    fail "image builds do not check out the validated release commit"
grep -Fq 'VERSION=${{ matrix.version }}' "$workflow" ||
    fail "image builds do not use the selected component version"

if grep -Eq '^ +[^#]*IMAGE.*:latest([[:space:]]|$)' "$workflow"; then
    fail "release workflow must not publish a mutable latest tag"
fi
if grep -Fq 'pull_request_target:' "$workflow"; then
    fail "release workflow must not run privileged publishing from pull requests"
fi

# Local reusable workflows come from the same checked-out release commit.
awk '
    /^[[:space:]]*uses:[[:space:]]*\.\// { next }
    /^[[:space:]]*uses:/ {
        ref = $0
        sub(/^.*@/, "", ref)
        sub(/[[:space:]]+#.*$/, "", ref)
        if (length(ref) != 40 || ref !~ /^[0-9a-f]+$/) {
            print "unpinned action: " $0 > "/dev/stderr"
            invalid = 1
        }
    }
    END { exit invalid }
' "$workflow" "$checks_workflow" || fail "every release action must be pinned to a commit SHA"

# The QEMU action runs its helper image privileged and defaults to a mutable tag.
awk '
    function close_step() {
        if (qemu && !pinned) {
            print "unpinned QEMU helper image" > "/dev/stderr"
            invalid = 1
        }
        qemu = pinned = 0
    }
    /^[[:space:]]*- / { close_step() }
    /uses:[[:space:]]*docker\/setup-qemu-action@/ { qemu = 1 }
    /^[[:space:]]*image:[[:space:]]*(docker\.io\/)?tonistiigi\/binfmt:qemu-v[0-9.]+@sha256:[0-9a-f]+[[:space:]]*$/ {
        digest = $0
        sub(/^.*@sha256:/, "", digest)
        sub(/[[:space:]]+$/, "", digest)
        if (length(digest) == 64) pinned = 1
    }
    END { close_step(); exit invalid }
' "$workflow" "$checks_workflow" || fail "the QEMU helper image must be pinned to a version and digest"

grep -Fq 'uses: ./.github/workflows/checks.yml' "$workflow" ||
    fail "release workflow does not run repository checks"
grep -Fq '      - checks' "$workflow" ||
    fail "release images are published without passing checks"
grep -Fq 'run: make check' "$checks_workflow" ||
    fail "checks workflow does not run make check"
grep -Fq 'persist-credentials: false' "$checks_workflow" ||
    fail "checks workflow persists repository credentials"

# OTA trusts only a manifest that pins every image digest and carries a
# signature the updater's embedded key accepts.
for signing_contract in \
    'secrets.MODEMDECK_RELEASE_SIGNING_KEY' \
    'openssl pkeyutl -sign -rawin' \
    '-inkey deploy/release-signing-key.pub' \
    '.schema_version = 3' \
    'dist/release-manifest.json.sig'
do
    grep -Fq -- "$signing_contract" "$workflow" ||
        fail "release manifest signing contract is missing: ${signing_contract}"
done
[ -f "${repo_dir}/deploy/release-signing-key.pub" ] ||
    fail "release signing public key is missing"

# workflow_job NAME prints one top-level job of the release workflow.
workflow_job() {
    awk -v job="  $1:" '
        $0 == job { found = 1; print; next }
        found && /^  [A-Za-z0-9_-]+:/ { exit }
        found { print }
    ' "$workflow"
}
publish_job=$(workflow_job publish)
manifest_job=$(workflow_job manifest)
[ -n "$publish_job" ] || fail "release workflow has no publish job"
[ -n "$manifest_job" ] || fail "release workflow has no manifest job"

# Run the actual retain step with a local verifier and registry fixture.
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
printf '%s\n' "$publish_job" | awk -v condition="        if: matrix.mode == 'retain'" '
    /^      - name:/ { retain = body = 0 }
    $0 == condition { retain = 1 }
    retain && /^        run: \|$/ { body = 1; next }
    body { print }
' >"${test_root}/retain.sh"
cat >"${test_root}/mocks.bash" <<'EOF'
node() {
    [[ "$1" == deploy/verify-release-manifest.mjs && "$2" == "${SOURCE_VERSION}" &&
       "$3" == "$(cat deploy/release-signing-key.pub)" &&
       "$4" == "https://github.com/${GITHUB_REPOSITORY}/releases/download/%s/release-manifest.json" ]] || return 1
    [[ "$VERIFY" == ok ]] || return 1
    printf '%s %s %s\n' api ghcr.io/example/modemdeck "$OTHER_DIGEST" \
        hardware "$IMAGE" "$SIGNED_DIGEST"
}
docker() {
    case "$1 $2 $3" in
        'buildx imagetools create') printf '%s\n' "$@" >>"$COPY_ARGS" ;;
        'buildx imagetools inspect')
            [[ "$4" == "${IMAGE}:${RELEASE_TAG}" ]] || return 1
            printf '%s\n' "$COPIED_DIGEST" ;;
        *) return 1 ;;
    esac
}
EOF
(
    cd "$repo_dir"
    export BASH_ENV="${test_root}/mocks.bash" GITHUB_OUTPUT="${test_root}/output"
    export COPY_ARGS="${test_root}/copy" COMPONENT=hardware IMAGE=ghcr.io/example/modemdeck-hardware
    export GITHUB_REPOSITORY=example/ModemDeck SOURCE_VERSION=v1.2.3 RELEASE_TAG=v1.2.4 VCS_REF=fixture
    SIGNED_DIGEST="sha256:$(printf '%064d' 1)"
    OTHER_DIGEST="sha256:$(printf '%064d' 2)"
    export SIGNED_DIGEST OTHER_DIGEST
    VERIFY=ok COPIED_DIGEST="$SIGNED_DIGEST" bash "${test_root}/retain.sh"
    grep -Fxq "${IMAGE}@${SIGNED_DIGEST}" "$COPY_ARGS" ||
        fail "retain did not copy the signed component digest"
    grep -Fxq "${IMAGE}:${RELEASE_TAG}" "$COPY_ARGS" ||
        fail "retain did not copy to the new release tag"
    if grep -Fxq "${IMAGE}:${SOURCE_VERSION}" "$COPY_ARGS"; then
        fail "retain used a mutable source tag"
    fi
    grep -Fxq "digest=${SIGNED_DIGEST}" "$GITHUB_OUTPUT" ||
        fail "retain did not hand off the verified digest"
    : >"$COPY_ARGS"
    : >"$GITHUB_OUTPUT"
    if VERIFY=invalid COPIED_DIGEST="$SIGNED_DIGEST" bash "${test_root}/retain.sh"; then
        fail "retain accepted a failed manifest verification"
    fi
    [ ! -s "$COPY_ARGS" ] && [ ! -s "$GITHUB_OUTPUT" ] ||
        fail "retain used an unverified manifest"
    if VERIFY=ok COMPONENT=web COPIED_DIGEST="$SIGNED_DIGEST" bash "${test_root}/retain.sh" 2>"${test_root}/missing"; then
        fail "retain accepted a manifest without the requested component and repository"
    fi
    [ ! -s "$COPY_ARGS" ] && [ ! -s "$GITHUB_OUTPUT" ] ||
        fail "retain tried to copy an absent digest"
    if VERIFY=ok COPIED_DIGEST="$OTHER_DIGEST" bash "${test_root}/retain.sh" 2>"${test_root}/mismatch"; then
        fail "retain accepted a different destination digest"
    fi
    [ ! -s "$GITHUB_OUTPUT" ] || fail "retain handed off a mismatched digest"
)

# The manifest is signed only after the checks and every publish leg succeed,
# and it signs the digests those legs produced, never a re-read mutable tag.
for manifest_need in '      - checks' '      - publish'; do
    printf '%s\n' "$manifest_job" | grep -Fxq -- "$manifest_need" ||
        fail "manifest job does not need${manifest_need#*-}"
done
printf '%s\n' "$manifest_job" |
    grep -Fxq "    if: needs.checks.result == 'success' && needs.publish.result == 'success'" ||
    fail "manifest job does not require successful checks and publish jobs"
for forbidden in 'always()' '!cancelled()' 'failure()' "'skipped'" \
    'imagetools inspect' 'docker/login-action' 'packages: read'
do
    if printf '%s\n' "$manifest_job" | grep -Fq -- "$forbidden"; then
        fail "manifest job must not use: ${forbidden}"
    fi
done
printf '%s\n' "$manifest_job" | grep -Fq 'pattern: image-digest-*' ||
    fail "manifest job does not collect the publish jobs' digests"
printf '%s\n' "$manifest_job" | grep -Fq 'digest_file="image-digest/${component}"' ||
    fail "manifest job does not sign the handed-over digests"
printf '%s\n' "$publish_job" | grep -Fq 'BUILT_DIGEST: ${{ steps.build.outputs.digest }}' ||
    fail "publish job does not take a rebuilt digest from its own build"
printf '%s\n' "$publish_job" | grep -Fq 'RETAINED_DIGEST: ${{ steps.retain.outputs.digest }}' ||
    fail "publish job does not take a retained digest from the verified copy"
printf '%s\n' "$publish_job" | grep -Fq 'digest="${RETAINED_DIGEST}"' ||
    fail "publish job does not use the retained digest"
printf '%s\n' "$publish_job" | grep -Fq 'name: image-digest-${{ matrix.component }}' ||
    fail "publish job does not hand its digest to the manifest job"
printf '%s\n' "$publish_job" | grep -Fq 'printf '"'"'%s\n'"'"' "${digest}" > "image-digest/${COMPONENT}"' ||
    fail "publish job does not record the digest it resolved"

# Every Release carries the ModemManager source that the hardware image's
# notices promise, built by the packaging script and uploaded with the
# manifest.
[ -x "${repo_dir}/packaging/modemmanager-source.sh" ] ||
    fail "ModemManager source packaging script is missing or not executable"
printf '%s\n' "$manifest_job" |
    grep -Fq 'bundle="$(packaging/modemmanager-source.sh dist | tail -n 1)"' ||
    fail "release does not build the ModemManager source tar"
printf '%s\n' "$manifest_job" |
    grep -Fq 'MODEMMANAGER_SOURCE: ${{ steps.modemmanager-source.outputs.bundle }}' ||
    fail "release upload does not receive the ModemManager source tar"
printf '%s\n' "$manifest_job" | awk '
    /gh release upload/ { upload = 1 }
    upload && /"\$\{MODEMMANAGER_SOURCE\}"/ { found = 1 }
    upload && !/\\$/ { upload = 0 }
    END { exit !found }
' || fail "release upload does not attach the ModemManager source tar"

printf '%s\n' "release-workflow-test: ok"
