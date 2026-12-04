#!/bin/sh
#
# collect-go-licenses.sh DEST GO_LIST_ARGUMENTS...
#
# Copies the license and notice files of every module that `go list -deps`
# links into the given packages, plus the Go distribution's own, into
# DEST/<module>@<version>/. Run it in the module directory with the same
# GOOS, GOARCH, CGO_ENABLED and build tags as the binary. A linked module
# without a license file, or a go list error, fails the collection.

set -eu

[ "$#" -ge 2 ] || {
    printf '%s\n' 'usage: collect-go-licenses.sh DEST GO_LIST_ARGUMENTS...' >&2
    exit 64
}
dest=$1
shift

packages=$(mktemp)
trap 'rm -f -- "$packages"' EXIT HUP INT TERM

go_version=$(go env GOVERSION)
mkdir -p "${dest}/std@${go_version}"
cp "$(go env GOROOT)/LICENSE" "$(go env GOROOT)/PATENTS" "${dest}/std@${go_version}/"

go list -mod=readonly -deps \
    -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}} {{.Dir}} {{$.Dir}}{{end}}{{end}}' \
    "$@" >"$packages"
sort -u -o "$packages" "$packages"

while read -r module module_dir package_dir; do
    for dir in "$module_dir" "$package_dir"; do
        target="${dest}/${module}${dir#"$module_dir"}"
        mkdir -p "$target"
        find "$dir" -maxdepth 1 -type f \( -iname 'LICEN[CS]E*' -o -iname 'COPYING*' \
            -o -iname 'NOTICE*' -o -iname 'PATENTS*' -o -iname 'AUTHORS*' \) \
            -exec cp {} "${target}/" \;
    done
    if ! find "${dest}/${module}" -maxdepth 1 -type f -iname 'LICEN[CS]E*' | grep -q .; then
        printf 'module %s has no license file\n' "$module" >&2
        exit 1
    fi
done <"$packages"

find "$dest" -type d -empty -delete
chmod -R u+w,a+rX "$dest"
