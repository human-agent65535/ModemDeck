#!/bin/sh

set -eu

tests_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "${tests_dir}/../.." && pwd)
cases_file="${tests_dir}/component-paths.cases"
test_root=$(mktemp -d)

cleanup() {
    rm -rf -- "$test_root"
}
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'component-paths-test: %s\n' "$*" >&2
    exit 1
}

# shellcheck source=deploy/component-paths.sh
. "${repo_dir}/deploy/component-paths.sh"

affected_components() {
    affected=
    for component in api web updater hardware; do
        if modemdeck_path_affects "$component" "$1"; then
            affected="${affected:+${affected},}${component}"
        fi
    done
    printf '%s' "$affected"
}

grep -v '^#' "$cases_file" | grep -q . || fail "no component path cases"
grep -v '^#' "$cases_file" | while IFS='|' read -r case_path expected; do
    actual=$(affected_components "$case_path")
    [ "$actual" = "$expected" ] ||
        fail "$case_path rebuilds '${actual}', expected '${expected}'"
done

if modemdeck_path_affects unknown Dockerfile 2>/dev/null; then
    fail "an unknown component matched a path"
fi

# Every Go source the API and Updater binaries compile, including transitive
# module-internal packages, must select that binary's image.
go_image=$(sed -n 's/^ARG GO_IMAGE=//p' "${repo_dir}/Dockerfile")
[ -n "$go_image" ] || fail "Dockerfile does not pin GO_IMAGE"
docker run --rm \
    -e GOTOOLCHAIN=local \
    -e "GOFLAGS=-mod=readonly -buildvcs=false" \
    --mount type=volume,source=modemdeck-root-go-mod,target=/go/pkg/mod \
    --mount type=bind,source="$repo_dir",target=/workspace,readonly \
    -w /workspace \
    "$go_image" \
    sh -ec '
        module=$(go list -m)
        for binary in api:./cmd/modemdeck updater:./cmd/modemdeck-updater; do
            go list -deps \
                -f "{{.ImportPath}} {{join .GoFiles \" \"}} {{join .CgoFiles \" \"}} {{join .EmbedFiles \" \"}}" \
                "${binary#*:}" |
                while read -r package files; do
                    case "$package" in
                        "$module"/*) ;;
                        *) continue ;;
                    esac
                    for file in $files; do
                        printf "%s %s/%s\n" "${binary%%:*}" "${package#"$module"/}" "$file"
                    done
                done
        done
    ' >"${test_root}/go-inputs"
grep -q '^updater internal/jsonrequest/' "${test_root}/go-inputs" ||
    fail "Go input listing did not include the Updater's transitive packages"
while read -r component go_input; do
    modemdeck_path_affects "$component" "$go_input" ||
        fail "$go_input is compiled into $component but does not rebuild it"
done <"${test_root}/go-inputs"

printf '%s\n' 'component-paths-test: ok'
