#!/usr/bin/env bash

set -euo pipefail

release_tag=${1:?release tag is required}
vcs_ref=${2:?release commit is required}
previous_tag=${3:-}
namespace=${4:?GHCR namespace is required}
force_hardware=${5:-false}
manifest=deploy/release-manifest.json
stable_tag='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

# shellcheck source=deploy/component-paths.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/component-paths.sh"

changed_paths=
if [[ -n "$previous_tag" ]]; then
    changed_paths=$(git -c core.quotePath=false diff --no-renames --name-only \
        "${previous_tag}^{commit}" "$vcs_ref" --)
fi

component_changed() {
    local component=$1 path
    [[ -n "$previous_tag" ]] || return 0
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        if modemdeck_path_affects "$component" "$path"; then
            return 0
        fi
    done <<<"$changed_paths"
    return 1
}

append_component() {
    local component=$1
    local mode=$2
    local dockerfile image target
    case "$component" in
        api)
            dockerfile=./Dockerfile
            image=modemdeck
            target=runtime
            ;;
        web)
            dockerfile=./Dockerfile
            image=modemdeck-web
            target=web-runtime
            ;;
        updater)
            dockerfile=./Dockerfile
            image=modemdeck-updater
            target=updater-runtime
            ;;
        hardware)
            dockerfile=./hardware/Dockerfile
            image=modemdeck-hardware
            target=runtime
            ;;
    esac
    matrix=$(jq -c \
        --arg component "$component" \
        --arg dockerfile "$dockerfile" \
        --arg image "$image" \
        --arg mode "$mode" \
        --arg source_version "$previous_tag" \
        --arg target "$target" \
        --arg version "$release_tag" \
        '.include += [{component: $component, mode: $mode, dockerfile: $dockerfile, image: $image, target: $target, version: $version, source_version: $source_version}]' \
        <<<"$matrix")
}

[[ "$release_tag" =~ $stable_tag ]] || {
    printf 'release tag must be a stable vX.Y.Z tag: %s\n' "$release_tag" >&2
    exit 1
}
[[ "$force_hardware" == true || "$force_hardware" == false ]] || {
    printf 'force_hardware must be true or false\n' >&2
    exit 1
}

matrix='{"include":[]}'
for component in api web updater hardware; do
    changed=false
    if component_changed "$component"; then
        changed=true
    fi
    if [[ "$component" == hardware && "$force_hardware" == true ]]; then
        changed=true
    fi

    if [[ "$changed" == true ]]; then
        append_component "$component" build
        continue
    fi
    [[ "$previous_tag" =~ $stable_tag ]] || {
        printf 'unchanged %s requires a previous stable release tag\n' "$component" >&2
        exit 1
    }
    append_component "$component" retain
done

for component in api web hardware updater; do
    expected="ghcr.io/${namespace}/modemdeck"
    [[ "$component" == web ]] && expected+="-web"
    [[ "$component" == hardware ]] && expected+="-hardware"
    [[ "$component" == updater ]] && expected+="-updater"
    actual=$(jq -r --arg component "$component" '.images[$component] // ""' "$manifest")
    [[ "$actual" == "$expected" ]] || {
        printf 'release manifest %s image must be %s\n' "$component" "$expected" >&2
        exit 1
    }
done

printf '%s\n' "$matrix"
