#!/usr/bin/env bash
# Export the corresponding source of the ModemManager build in the hardware
# image as one tar file to attach to the matching GitHub Release. It builds
# the hardware Dockerfile's modemmanager-source stage locally and uploads
# nothing.
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "${script_dir}/.." && pwd)"
dockerfile="${repo_root}/hardware/Dockerfile"
readonly script_dir repo_root dockerfile

usage() {
  cat <<'EOF'
Usage: packaging/modemmanager-source.sh [OUTPUT_DIR]

Writes OUTPUT_DIR/modemmanager-<debian-version>-source.tar (default
OUTPUT_DIR: dist/). The tar holds the Debian source package the hardware
image compiles, its SHA-256 sums, the build options and the hardware
Dockerfile. Attach it to the GitHub Release whose hardware image it matches:

  gh release upload vX.Y.Z dist/modemmanager-<debian-version>-source.tar
EOF
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac
(( $# <= 1 )) || { usage >&2; exit 2; }

output_dir="${1:-${repo_root}/dist}"
version="$(sed -n 's/^ARG MODEMMANAGER_DEBIAN_VERSION=//p' "${dockerfile}" | sort -u)"
[[ -n "${version}" && "${version}" != *$'\n'* ]] || {
  printf 'hardware/Dockerfile must pin exactly one MODEMMANAGER_DEBIAN_VERSION\n' >&2
  exit 1
}

mkdir -p "${output_dir}"
docker buildx build \
  --file "${dockerfile}" \
  --target modemmanager-source \
  --output "type=local,dest=${output_dir}" \
  "${repo_root}"

bundle="${output_dir}/modemmanager-${version}-source.tar"
[[ -s "${bundle}" ]] || {
  printf 'the build did not produce %s\n' "${bundle}" >&2
  exit 1
}
printf '%s\n' "${bundle}"
