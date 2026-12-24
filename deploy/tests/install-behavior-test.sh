#!/bin/sh

set -eu

tests_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
source_repo=$(CDPATH='' cd -- "${tests_dir}/../.." && pwd)
test_root=$(mktemp -d)
real_stat=$(command -v stat)

cleanup() {
    rm -rf -- "$test_root"
}
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'install-behavior-test: %s\n' "$*" >&2
    exit 1
}

file_mode() {
    if "$real_stat" -c %a "$1" >/dev/null 2>&1; then
        "$real_stat" -c %a "$1"
    else
        "$real_stat" -f %Lp "$1"
    fi
}

fixture="${test_root}/repo"
mkdir -p \
    "${fixture}/deploy" \
    "${fixture}/hardware/config" \
    "${fixture}/scripts" \
    "${test_root}/bin" \
    "${test_root}/services" \
    "${test_root}/dev" \
    "${test_root}/proc/net" \
    "${test_root}/run/systemd/system" \
    "${test_root}/run/udev" \
    "${test_root}/state" \
    "${test_root}/sys" \
    "${test_root}/tmp" \
    "${test_root}/updater-state"
cp "${source_repo}/install.sh" "${fixture}/install.sh"
cp "${source_repo}/docker-compose.yml" "${fixture}/docker-compose.yml"
cp "${source_repo}/docker-compose.advanced.yml" \
    "${fixture}/docker-compose.advanced.yml"
cp "${source_repo}/docker-compose.cloudflare.yml" \
    "${fixture}/docker-compose.cloudflare.yml"
cp "${source_repo}/docker-compose.ota.yml" \
    "${fixture}/docker-compose.ota.yml"
cp "${source_repo}/Dockerfile" "${fixture}/Dockerfile"
cp "${source_repo}/hardware/Dockerfile" "${fixture}/hardware/Dockerfile"
cp "${source_repo}/hardware/config/media-bindings.empty.json" \
    "${fixture}/hardware/config/media-bindings.empty.json"
cp "${source_repo}/scripts/prepare-modemdeck-data.sh" \
    "${fixture}/scripts/prepare-modemdeck-data.sh"
cp "${source_repo}/deploy/advanced-assignment.example.json" \
    "${fixture}/deploy/advanced-assignment.example.json"
cp "${source_repo}/deploy/release-manifest.json" \
    "${fixture}/deploy/release-manifest.json"
cp "${source_repo}/deploy/component-paths.sh" \
    "${fixture}/deploy/component-paths.sh"
cp "${source_repo}/deploy/verify-release-manifest.mjs" \
    "${fixture}/deploy/verify-release-manifest.mjs"
cp "${source_repo}/deploy/release-signing-key.pub" \
    "${fixture}/deploy/release-signing-key.pub"
cp "${source_repo}/VERSION" "${fixture}/VERSION"
cp "${source_repo}/.gitignore" "${fixture}/.gitignore"
chmod 0755 \
    "${fixture}/install.sh" \
    "${fixture}/scripts/prepare-modemdeck-data.sh"
git -C "$fixture" init --quiet
git -C "$fixture" add .
git -C "$fixture" \
    -c user.name=ModemDeck \
    -c user.email=modemdeck@example.invalid \
    commit --quiet -m fixture

cat >"${test_root}/proc/net/tcp" <<'EOF'
  sl  local_address rem_address   st
EOF
cp "${test_root}/proc/net/tcp" "${test_root}/proc/net/tcp6"

: >"${test_root}/containers"
cat >"${test_root}/bin/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -s) printf '%s\n' Linux ;;
    -m) printf '%s\n' x86_64 ;;
    *) printf '%s\n' Linux ;;
esac
EOF

cat >"${test_root}/bin/id" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -u|-g) printf '%s\n' 0 ;;
    *) printf '%s\n' 0 ;;
esac
EOF

cat >"${test_root}/bin/chown" <<'EOF'
#!/bin/sh
printf 'chown|%s\n' "$*" >>"${MODEMDECK_TEST_COMMAND_LOG}"
exit 0
EOF

cat >"${test_root}/bin/install" <<'EOF'
#!/bin/sh
directory=false
mode=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -d)
            directory=true
            shift
            ;;
        -o|-g)
            shift 2
            ;;
        -m)
            mode=$2
            shift 2
            ;;
        --)
            shift
            break
            ;;
        -*)
            shift
            ;;
        *)
            break
            ;;
    esac
done
if [ "$directory" = true ]; then
    for path in "$@"; do
        mkdir -p -- "$path"
        [ -z "$mode" ] || chmod "$mode" "$path"
    done
    exit 0
fi
[ "$#" -eq 2 ] || exit 64
if [ "${1##*/}" = host-services.installed ] && [ -n "${MODEMDECK_TEST_FAIL_COMMIT_ENV:-}" ]; then
    grep '^MODEMDECK_HARDWARE_VERSION=' "$MODEMDECK_TEST_FAIL_COMMIT_ENV" >&2
    exit 1
fi
cp "$1" "$2"
[ -z "$mode" ] || chmod "$mode" "$2"
EOF

cat >"${test_root}/bin/stat" <<'EOF'
#!/bin/sh
case "${1:-}:${2:-}" in
    -c:%s)
        wc -c <"$3" | tr -d ' '
        ;;
    -c:%u|-c:%g)
        printf '%s\n' 0
        ;;
    -c:%a)
        printf '%s\n' 600
        ;;
    *)
        exit 64
        ;;
esac
EOF

cat >"${test_root}/bin/docker" <<'EOF'
#!/bin/sh
printf 'docker|%s\n' "$*" >>"${MODEMDECK_TEST_COMMAND_LOG}"
# Images and containers follow Docker's identity semantics: a reference
# resolves to an image ID ("REFERENCE ID" lines; an unrecorded reference
# stands for an image present before the test), a build moves its tag to a
# new ID, and a container keeps its image ID and configuration hash.
image_state=${MODEMDECK_TEST_IMAGE_STATE}
container_state=${MODEMDECK_TEST_CONTAINER_STATE}

image_id() {
    case "$1" in
        sha256:*)
            printf '%s\n' "$1"
            return
            ;;
        *@sha256:*) set -- "${1#*@}" ;;
    esac
    if [ -n "${MODEMDECK_TEST_MISSING_IMAGE:-}" ] &&
        [ "$1" = "$MODEMDECK_TEST_MISSING_IMAGE" ]
    then
        return 1
    fi
    recorded_id=$(awk -v ref="$1" '$1 == ref { id = $2 } END { print id }' \
        "$image_state" 2>/dev/null)
    if [ -z "$recorded_id" ]; then
        recorded_id="sha256:present-$(printf '%s' "$1" | cksum | awk '{ print $1 }')"
    fi
    printf '%s\n' "$recorded_id"
}

container_for() {
    awk -v service="$1" '$4 == service { id=$1 } END { print id }' "$container_state"
}
services_dir=${MODEMDECK_TEST_SERVICES_DIR}

service_state_file() {
    for state_file in "$services_dir"/*; do
        [ -f "$state_file" ] || continue
        [ "$(container_for "${state_file##*/}")" = "$1" ] || continue
        printf '%s\n' "$state_file"
        return
    done
    return 1
}

case "${1:-}" in
    info)
        exit 0
        ;;
    run)
        # The release manifest verifier receives its script on stdin and
        # prints the signed digests (deploy/tests/release-manifest-verifier-test.mjs
        # covers the verifier itself).
        case "$*" in
            *' --input-type=module - '*) ;;
            *) exit 0 ;;
        esac
        grep -q 'verify(null, manifestBytes, publicKey, signature)' ||
            exit 70
        if [ "${MODEMDECK_TEST_MANIFEST_FAILURE:-false}" = true ]; then
            printf '%s\n' 'release manifest: signature verification failed' >&2
            exit 1
        fi
        number=${MODEMDECK_TEST_DIGEST_OFFSET:-0}
        for component in api web hardware updater; do
            number=$((number + 1))
            image=ghcr.io/human-agent65535/modemdeck
            [ "$component" = api ] || image="${image}-${component}"
            printf '%s %s sha256:%064d\n' "$component" "$image" "$number"
        done
        printf 'cloudflared %s sha256:%064d\n' "${MODEMDECK_TEST_TUNNEL_VERSION:-2026.12.0}" 7
        exit 0
        ;;
    pull)
        if [ -n "${MODEMDECK_TEST_PULL_FAILURE:-}" ] &&
            [ "${2:-}" = "$MODEMDECK_TEST_PULL_FAILURE" ]
        then
            exit 1
        fi
        exit 0
        ;;
    inspect)
        container_id=
        for argument in "$@"; do
            container_id=$argument
        done
        case "$*" in
            *'{{.Image}}'*)
                created_from=$(awk -v id="$container_id" \
                    '$1 == id { image = $2 } END { print image }' \
                    "$container_state" 2>/dev/null)
                [ -n "$created_from" ] || exit 1
                printf '%s\n' "$created_from"
                exit 0
                ;;
            *'{{.Config.Image}}'*)
                awk -v id="$container_id" '$1 == id { ref = $3 } END { if (!ref) exit 1; print ref }' \
                    "$container_state"
                exit
                ;;
            *'{{.State.Running}}'*)
                state_file=$(service_state_file "$container_id") || exit 1
                cat "$state_file"
                exit
                ;;
            *com.docker.compose.config-hash*)
                awk -v id="$container_id" '$1 == id { hash = $3 } END { print hash }' \
                    "$container_state"
                exit 0
                ;;
        esac
        if [ "${MODEMDECK_TEST_DOCKER_HEALTH:-healthy}" = fail ] &&
            [ "$container_id" = "$(container_for "${MODEMDECK_TEST_UNHEALTHY_SERVICE:-hardware}")" ]; then
            printf '%s\n' unhealthy
        else
            printf '%s\n' healthy
        fi
        exit 0
        ;;
    volume)
        # The updater state volume exists once a release deployment ran.
        [ -d "${MODEMDECK_TEST_UPDATER_STATE_DIR}" ] || exit 1
        printf '%s\n' "${MODEMDECK_TEST_UPDATER_STATE_DIR}"
        exit 0
        ;;
    start|stop)
        for container_id in "$@"; do :; done
        if [ "$container_id" = manual-cloudflared-id ] && [ "$1" = stop ]; then exit 0; fi
        state_file=$(service_state_file "$container_id") || exit 1
        running=false
        if [ "$1" = start ]; then
            running=true
        fi
        printf '%s\n' "$running" >"$state_file"
        exit 0
        ;;
    port)
        cat "${container_state}.web-port"
        exit
        ;;
    ps)
        if [ "${MODEMDECK_TEST_EXISTING_CLOUDFLARED:-false}" = true ]; then
            printf '%s\n' manual-cloudflared-id
        fi
        exit 0
        ;;
    rm)
        state_file=$(service_state_file "$2") || exit 1
        rm -- "$state_file"
        exit
        ;;
    compose)
        shift
        ;;
    image)
        image_name=
        for argument in "$@"; do
            image_name=$argument
        done
        if [ "${2:-}" = inspect ]; then
            inspected_id=$(image_id "$image_name") || exit 1
        fi
        case "$*" in
            *'{{.Id}}'*)
                printf '%s\n' "$inspected_id"
                ;;
            *RepoDigests*)
                image_repository=${image_name%:*}
                printf '%s@sha256:%064d\n' "$image_repository" 1
                ;;
        esac
        exit 0
        ;;
    *)
        exit 0
        ;;
esac

action=
hash_service=
env_file=
compose_files=
base_compose_file=
project_name=
services=
previous_argument=
for argument in "$@"; do
    if [ "$previous_argument" = --hash ]; then
        hash_service=$argument
    elif [ -n "$action" ] && [ "$previous_argument" != --format ]; then
        case "$argument" in
            -*) ;;
            *) services="${services} ${argument}" ;;
        esac
    fi
    if [ "$previous_argument" = --env-file ]; then
        env_file=$argument
    fi
    if [ "$previous_argument" = --project-name ]; then
        project_name=$argument
    fi
    if [ "$previous_argument" = -f ]; then
        compose_files="${compose_files} ${argument}"
        [ -n "$base_compose_file" ] || base_compose_file=$argument
    fi
    case "$argument" in
        version|config|ps|build|run|up|down|start|stop|logs)
            [ -n "$action" ] || action=$argument
            ;;
    esac
    previous_argument=$argument
done

# env_value NAME interpolates like Compose: the shell environment first.
env_value() {
    interpolated=$(printenv "$1" || true)
    if [ -z "$interpolated" ] && [ -n "$env_file" ]; then
        interpolated=$(sed -n "s/^${1}=//p" "$env_file" | tail -n 1)
    fi
    printf '%s' "$interpolated"
}

# Model the project name precedence for the Compose files used by the fixture.
project_name=${project_name:-$(env_value COMPOSE_PROJECT_NAME)}
# shellcheck disable=SC2086
project_name=${project_name:-$(sed -n 's/^name: //p' $compose_files /dev/null | tail -n 1)}
if [ "${project_name:-modemdeck}" != "${MODEMDECK_TEST_PROJECT_NAME:-modemdeck}" ]; then
    services_dir="${services_dir}-${project_name:-modemdeck}"
fi
port=$(env_value MODEMDECK_PORT)
case "$port" in
    *[!0-9]*) printf 'invalid hostPort: %s\n' "$port" >&2; exit 1 ;;
esac

# service_image SERVICE prints the image reference the Compose files name.
service_image() {
    case "$1" in
        hardware) image_prefix=MODEMDECK_HARDWARE image_default=modemdeck-hardware ;;
        api) image_prefix=MODEMDECK_API image_default=modemdeck ;;
        updater) image_prefix=MODEMDECK_UPDATER image_default=modemdeck-updater ;;
        modemdeck) image_prefix=MODEMDECK_WEB image_default=modemdeck-web ;;
        *)
            printf '%s-image\n' "$1"
            return
            ;;
    esac
    service_ref=$(env_value "${image_prefix}_IMAGE_REF")
    if [ -z "$service_ref" ]; then
        if [ "$1" = api ]; then
            image_repository=$(env_value MODEMDECK_IMAGE)
        else
            image_repository=$(env_value "${image_prefix}_IMAGE")
        fi
        image_tag=$(env_value "${image_prefix}_VERSION")
        service_ref="${image_repository:-$image_default}:${image_tag:-dev}"
    fi
    printf '%s\n' "$service_ref"
}

# Like Compose, refuse the whole project when a ${NAME:?...} variable is set
# neither in the shell environment nor in the --env-file.
# shellcheck disable=SC2086
for required_name in $(grep -ho '[$][{][A-Z0-9_]*:[?]' $compose_files /dev/null |
    sed 's/^[$][{]//; s/:[?]$//' | sort -u)
do
    required_value=$(printenv "$required_name" || true)
    if [ -z "$required_value" ] && [ -n "$env_file" ]; then
        required_value=$(sed -n "s/^${required_name}=//p" "$env_file" | tail -n 1)
    fi
    if [ -z "$required_value" ]; then
        printf 'error while interpolating: required variable %s is missing a value\n' \
            "$required_name" >&2
        exit 1
    fi
done
case "$action" in
    version|run|logs)
        exit 0
        ;;
    build)
        for service in $services; do
            built_count=$(wc -l <"$image_state" 2>/dev/null || printf '%s' 0)
            printf '%s sha256:built-%s\n' \
                "$(service_image "$service")" "$((built_count + 1))" \
                >>"$image_state"
        done
        exit 0
        ;;
    config)
        if [ -n "$hash_service" ]; then
            printf '%s %s\n' "$hash_service" "$(service_image "$hash_service")"
        fi
        ;;
    ps)
        case " $* " in *' --format '*)
            [ ! -f "${MODEMDECK_TEST_FAIL_STATUS_AFTER_UP:-}" ] || exit 1 ;;
        esac
        for state_file in "$services_dir"/*; do
            [ -f "$state_file" ] || continue
            service=${state_file##*/}
            if [ -n "$services" ]; then
                case "$services " in *" $service "*) ;; *) continue ;; esac
            fi
            case " $* " in *' --all '*) ;; *) [ "$(cat "$state_file")" = true ] || continue ;; esac
            id=$(container_for "$service")
            case " $* " in
                *' --format '*)
                    state=exited
                    [ "$(cat "$state_file")" != true ] || state=running
                    ref=$(awk -v id="$id" '$1 == id { print $3 }' "$container_state")
                    printf '%s %s %s %s False\n' "$service" "$id" "$state" "$ref" ;;
                *) printf '%s\n' "$id" ;;
            esac
        done
        if [ -n "${MODEMDECK_TEST_EXTRA_PS_ROW:-}" ]; then
            case " $* " in *' --format '*) printf '%s\n' "$MODEMDECK_TEST_EXTRA_PS_ROW" ;; esac
        fi
        ;;
    start|stop)
        for service in $services; do
            if [ "$service" = cloudflared ]; then
                case "$compose_files" in *docker-compose.cloudflare.yml*) ;; *) exit 1 ;; esac
            fi
            if [ "$action" = start ] && [ "$service" = api ]; then
                [ -f "${services_dir}/hardware" ] || exit 1
                printf '%s\n' true >"${services_dir}/hardware"
            fi
            case "$action" in
                start) printf '%s\n' true >"${services_dir}/${service}" ;;
                stop) printf '%s\n' false >"${services_dir}/${service}" ;;
            esac
        done
        ;;
    up)
        mkdir -p -- "$services_dir"
        if [ -n "${MODEMDECK_TEST_FAIL_STATUS_AFTER_UP:-}" ]; then
            touch "$MODEMDECK_TEST_FAIL_STATUS_AFTER_UP"
        fi
        case " $* " in *' --remove-orphans '*) COMPOSE_REMOVE_ORPHANS=true ;; esac
        if [ "${COMPOSE_REMOVE_ORPHANS:-false}" = true ]; then
            for state_file in "$services_dir"/*; do
                [ -f "$state_file" ] || continue
                case "${state_file##*/}" in
                    hardware|api|modemdeck|updater) continue ;;
                    metrics) if grep -q '^  metrics:$' "$base_compose_file"; then continue; fi ;;
                    cloudflared)
                        case "$compose_files" in *docker-compose.cloudflare.yml*) continue ;; esac
                        ;;
                esac
                rm "$state_file"
            done
        fi
        if [ -z "$services" ]; then
            services='hardware api modemdeck'
            if grep -q '^  metrics:$' "$base_compose_file"; then
                services="$services metrics"
            fi
            case "$compose_files" in
                *docker-compose.cloudflare.yml*) services="${services} cloudflared" ;;
            esac
            [ "${COMPOSE_PROFILES:-}" != ota ] || services="${services} updater"
        fi
        for service in $services; do
            ref=$(service_image "$service")
            created_image=$(image_id "$ref") || exit 1
            id="$service-$(awk 'END { print NR+1 }' "$container_state")"
            printf '%s\n' true >"${services_dir}/${service}"
            if [ "$service" = modemdeck ]; then
                printf '127.0.0.1:%s\n' "${port:-7577}" >"${container_state}.web-port"
            fi
            printf '%s %s %s %s\n' "$id" "$created_image" "$ref" "$service" >>"$container_state"
        done
        ;;
    down)
        rm -f -- "$services_dir"/*
        ;;
esac
EOF

cat >"${test_root}/bin/systemctl" <<'EOF'
#!/bin/sh
printf 'systemctl|%s\n' "$*" >>"${MODEMDECK_TEST_COMMAND_LOG}"
command_name=${1:-}
shift || true
unit=
runtime=false
for argument in "$@"; do
    case "$argument" in
        --quiet|--property=*|--value) ;;
        --runtime) runtime=true ;;
        *) unit=$argument ;;
    esac
done
state_file="${MODEMDECK_TEST_SYSTEMCTL_STATE_DIR}/${unit}"

load_state() {
    if [ ! -f "$state_file" ]; then
        present=0
        enabled=disabled
        active=0
        return
    fi
    # The test owns these files and writes only fixed shell assignments.
    . "$state_file"
}

save_state() {
    {
        printf 'present=%s\n' "$present"
        printf 'enabled=%s\n' "$enabled"
        printf 'active=%s\n' "$active"
    } >"$state_file"
}

case "$command_name" in
    daemon-reload)
        exit 0
        ;;
esac
load_state
case "$command_name" in
    show)
        if [ "$present" = 1 ]; then
            printf '%s\n' loaded
        else
            printf '%s\n' not-found
        fi
        ;;
    is-enabled)
        printf '%s\n' "$enabled"
        [ "$present" = 1 ]
        ;;
    is-active)
        if [ "$active" = 1 ]; then
            printf '%s\n' active
            exit 0
        fi
        printf '%s\n' inactive
        exit 3
        ;;
    stop)
        active=0
        save_state
        ;;
    start)
        active=1
        save_state
        ;;
    disable)
        enabled=disabled
        save_state
        ;;
    enable)
        if [ "$runtime" = true ]; then
            enabled=enabled-runtime
        else
            enabled=enabled
        fi
        save_state
        ;;
    unmask)
        enabled=disabled
        save_state
        ;;
    mask)
        if [ "${MODEMDECK_TEST_MASK_FAILURE_UNIT:-}" = "$unit" ]; then
            exit 1
        fi
        if [ "$runtime" = true ]; then
            enabled=masked-runtime
        else
            enabled=masked
        fi
        save_state
        ;;
    *)
        exit 64
        ;;
esac
EOF
chmod 0755 "${test_root}/bin/"*

write_unit_state() {
    unit_name=$1
    unit_enabled=$2
    unit_active=$3
    {
        printf 'present=1\n'
        printf 'enabled=%s\n' "$unit_enabled"
        printf 'active=%s\n' "$unit_active"
    } >"${test_root}/systemctl/${unit_name}"
}

common_env() {
    env \
        PATH="${test_root}/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        TMPDIR="${test_root}/tmp" \
        MODEMDECK_TEST_COMMAND_LOG="${test_root}/commands.log" \
        MODEMDECK_TEST_SYSTEMCTL_STATE_DIR="${test_root}/systemctl" \
        MODEMDECK_TEST_UPDATER_STATE_DIR="${test_root}/updater-state" \
        MODEMDECK_TEST_IMAGE_STATE="${test_root}/images" \
        MODEMDECK_TEST_SERVICES_DIR="${test_root}/services" \
        MODEMDECK_TEST_CONTAINER_STATE="${test_root}/containers" \
        MODEMDECK_HOST_SYS_ROOT="${test_root}/sys" \
        MODEMDECK_HOST_DEV_ROOT="${test_root}/dev" \
        MODEMDECK_HOST_PROC_ROOT="${test_root}/proc" \
        MODEMDECK_HOST_UDEV_ROOT="${test_root}/run/udev" \
        MODEMDECK_SYSTEMD_RUNTIME_DIR="${test_root}/run/systemd/system" \
        MODEMDECK_INSTALL_STATE_DIR="${test_root}/state/install" \
        MODEMDECK_DATA_DIR="${test_root}/data" \
        MODEMDECK_SETTINGS_KEY_FILE="${test_root}/secrets/settings" \
        MODEMDECK_SETUP_CODE_FILE="${test_root}/secrets/setup-code" \
        "$@"
}

assert_release_pulls() {
    for release_image in \
        "ghcr.io/human-agent65535/modemdeck@sha256:$(printf '%064d' 1)" \
        "ghcr.io/human-agent65535/modemdeck-web@sha256:$(printf '%064d' 2)" \
        "ghcr.io/human-agent65535/modemdeck-hardware@sha256:$(printf '%064d' 3)" \
        "ghcr.io/human-agent65535/modemdeck-updater@sha256:$(printf '%064d' 4)"
    do
        grep -qx "docker|pull ${release_image}" "${test_root}/commands.log" ||
            fail "default release deployment did not pull the signed ${release_image}"
    done
}

running_images() {
    for service in api modemdeck hardware updater; do
        id=$(awk -v s="$service" '$4 == s {id=$1} END {print id}' "${test_root}/containers")
        [ "$(common_env docker inspect --format '{{.State.Running}}' "$id")" = true ] ||
            fail "$id is not running"
        common_env docker inspect --format '{{.Image}}' "$id" || return 1
    done
}

if [ "${1:-}" = --compose-project ]; then
    sed 's/^name: modemdeck$/name: review6-base/' "${fixture}/docker-compose.yml" >"${test_root}/base.yml"
    mv "${test_root}/base.yml" "${fixture}/docker-compose.yml"
    {
        printf '%s\n' 'name: review6-actual'
        cat "${fixture}/docker-compose.ota.yml"
    } >"${test_root}/ota.yml"
    mv "${test_root}/ota.yml" "${fixture}/docker-compose.ota.yml"
    git -C "$fixture" -c user.name=test -c user.email=test@example.invalid commit --quiet -am 'Name the projects'
    export MODEMDECK_TEST_PROJECT_NAME=review6-actual
    common_env "${fixture}/install.sh" --git >"${test_root}/install.log" 2>&1
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail "${fixture}/install.sh" --git --rebuild-all \
        >"${test_root}/rebuild.log" 2>&1; then
        fail 'rebuild accepted unhealthy Hardware'
    fi
    grep -Fq 'hardware did not become healthy' "${test_root}/rebuild.log" || fail 'wrong rebuild failure'
    if grep -Eq '^docker\|compose .* down( |$)' "${test_root}/commands.log"; then
        fail 'an override named an existing project but the installer ran down'
    fi
    for service in api modemdeck; do
        grep -qx true "${test_root}/services/${service}" || fail "rebuild stopped $service"
        grep -q "^  $service: running previous container" "${test_root}/rebuild.log" ||
            fail "rebuild replaced $service or reported the wrong project"
    done
    printf '%s\n' 'compose-project: an override named the existing project and its failed update preserved other services'
    exit 0
fi

if [ "${1:-}" = --extra-service ]; then
    cat >"${test_root}/extra.yml" <<'EOF'
services:
  metrics:
    image: metrics-image
EOF
    extra_compose() {
        common_env docker compose --project-name modemdeck -f "${test_root}/extra.yml" "$@"
    }
    extra_compose up --detach metrics
    metrics_id=$(extra_compose ps -q metrics)
    [ -n "$metrics_id" ] || fail "fixture did not create the extra service"
    assert_metrics_retained() {
        [ "$(extra_compose ps -q metrics)" = "$metrics_id" ] ||
            fail "update lost or recreated the running extra service"
    }
    printf '%s\n' 'eyJhbGciOiJIUzI1NiJ9X19tb2RlbWRlY2tfZGVwbG95bWVudF90ZXN0X3Rva2VuX19sb25nX2Vub3VnaF9mb3JfdmFsaWRhdGlvbg' \
        >"${test_root}/token"
    for plan in selective rebuild; do
        if [ "$plan" = rebuild ]; then
            # Also protect a service declared directly in the main Compose model.
            sed '1d' "${test_root}/extra.yml" >"${test_root}/metrics.yml"
            sed "/^services:$/r ${test_root}/metrics.yml" "${fixture}/docker-compose.yml" >"${test_root}/with-metrics.yml"
            mv "${test_root}/with-metrics.yml" "${fixture}/docker-compose.yml"
            git -C "$fixture" -c user.name=test -c user.email=test@example.invalid commit --quiet -am sidecar
        fi
        common_env "${fixture}/install.sh" --git --cloudflare-token-file "${test_root}/token" \
            >"${test_root}/enable.log" 2>&1 || fail "could not enable the connector"
        assert_metrics_retained
        grep -qx true "${test_root}/services/cloudflared" || fail "fixture connector is missing"
        set -- --git --disable-cloudflare
        [ "$plan" = selective ] || set -- "$@" --rebuild-all
        if common_env COMPOSE_REMOVE_ORPHANS=true MODEMDECK_TEST_DOCKER_HEALTH=fail \
            MODEMDECK_TEST_UNHEALTHY_SERVICE=modemdeck \
            "${fixture}/install.sh" "$@" >"${test_root}/failed-disable.log" 2>&1
        then
            fail "expected $plan update to fail at Web health check"
        fi
        grep -Fq 'modemdeck did not become healthy' "${test_root}/failed-disable.log" ||
            fail "$plan update did not reach the Web health check"
        assert_metrics_retained
        [ ! -e "${test_root}/services/cloudflared" ] || fail "$plan failure recreated the removed connector"
        common_env COMPOSE_REMOVE_ORPHANS=true "${fixture}/install.sh" "$@" \
            >"${test_root}/disable.log" 2>&1 || fail "$plan update could not disable the connector"
        assert_metrics_retained
        [ ! -e "${test_root}/services/cloudflared" ] || fail "$plan update kept the disabled connector"
    done
    printf '%s\n' 'extra-service: selective updates and rebuilds preserved the running sidecar on success and failure'
    exit 0
fi

if [ "${1:-}" = --prepare-data ]; then
    mkdir -p "${test_root}/systemctl"
    common_env "${fixture}/install.sh" --git --version original >"${test_root}/install.log" 2>&1
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_EXTRA_PS_ROW='api interrupted-api exited modemdeck:original False' \
        "${fixture}/install.sh" --git --rebuild-all >"${test_root}/duplicate.log" 2>&1; then
        fail 'rebuild accepted two API containers'
    fi
    grep -Fq 'multiple containers listed for Compose services: api' "${test_root}/duplicate.log" ||
        fail 'initial inventory did not explain the ambiguous API state'
    if grep -Eq '^docker\|(start|stop|pull|run|rm|compose .* (build|up|down|run))( |$)|^chown\|' \
        "${test_root}/commands.log"; then
        fail 'rebuild changed deployment before resolving the ambiguous API state'
    fi
    grep -qx true "${test_root}/services/api" || fail 'ambiguous inventory stopped the original API'
    write_unit_state ModemManager.service enabled 1
    for hardware_state in stopped missing; do
        if [ "$hardware_state" = stopped ]; then
            printf '%s\n' false >"${test_root}/services/hardware"
        else
            rm "${test_root}/services/hardware"
        fi
        if common_env MODEMDECK_TEST_MASK_FAILURE_UNIT=ModemManager.service \
            "${fixture}/install.sh" --git --rebuild-all --version next >"${test_root}/repair.log" 2>&1
        then
            fail "expected host handover to fail before replacement"
        fi
        grep -Fq 'could not mask ModemManager.service' "${test_root}/repair.log" || {
            cat "${test_root}/repair.log" >&2
            fail "repair did not finish data preparation with Hardware $hardware_state"
        }
        grep -qx true "${test_root}/services/api" || fail "data preparation left API stopped"
        grep -Fxq '  ModemManager.service (host): disabled, inactive' "${test_root}/repair.log" ||
            fail "report did not say that host ModemManager is now stopped"
        if [ "$hardware_state" = stopped ]; then
            grep -qx false "${test_root}/services/hardware" || fail "data preparation started Hardware"
        else
            [ ! -e "${test_root}/services/hardware" ] || fail "data preparation created Hardware"
        fi
    done
    ln -s "${test_root}/outside" "${test_root}/data/escape"
    if common_env "${fixture}/install.sh" --git --rebuild-all --version next >"${test_root}/prepare.log" 2>&1; then
        fail "installer accepted a symlink in application data"
    fi
    grep -Fq 'application data must not contain symbolic links' "${test_root}/prepare.log" ||
        fail "repair did not reach the injected data preparation failure"
    grep -qx false "${test_root}/services/api" || fail "failure restarted the quiesced API"
    grep -q '^  api: stopped' "${test_root}/prepare.log" || fail "report missed the stopped API"
    if grep -Fq 'ModemManager.service (host)' "${test_root}/prepare.log"; then
        fail "report listed host services that this run had not touched"
    fi
    [ ! -e "${test_root}/services/hardware" ] || fail "failure created Hardware"
    printf '%s\n' 'prepare-data: successful preparation starts only API; failed preparation leaves it stopped'
    exit 0
fi

if [ "${1:-}" = --release-digests ] || [ "${1:-}" = --release-to-git ] ||
    [ "${1:-}" = --partial-repair ]; then
    if ! common_env "${fixture}/install.sh" --mode simple --version v1.9.3 \
        >"${test_root}/release-output.log" 2>&1
    then
        cat "${test_root}/release-output.log" >&2
        fail "release installation failed"
    fi
    if [ "$1" = --release-digests ]; then
        assert_release_pulls
        printf '%s\n' 'release-digests: pulled all four images by verified digest'
        exit 0
    fi
    if [ "$1" = --release-to-git ]; then
        # A digest pull does not create a version tag. Both Git invocations
        # leave the running Release updater in its disabled Compose profile.
        assert_release_pulls
        MODEMDECK_TEST_MISSING_IMAGE=ghcr.io/human-agent65535/modemdeck-updater:v1.9.3
        export MODEMDECK_TEST_MISSING_IMAGE
        updater_before=$(awk '$4 == "updater"' "${test_root}/containers")
        old_updater_ref=$(sed -n 's/^MODEMDECK_UPDATER_IMAGE_REF=//p' "${fixture}/.env")
        common_env "${fixture}/install.sh" --git --rebuild-all --mode simple \
            >"${test_root}/switch-to-git.log" 2>&1 || {
            cat "${test_root}/switch-to-git.log" >&2
            fail "could not switch the Release installation to Git"
        }
        common_env "${fixture}/install.sh" --git --mode simple \
            >"${test_root}/rerun-git.log" 2>&1 || {
            cat "${test_root}/rerun-git.log" >&2
            fail "could not repeat the Git installation with a digest-only updater"
        }
        grep -qx true "${test_root}/services/updater" ||
            fail "the Release updater did not remain running"
        [ "$(awk '$4 == "updater"' "${test_root}/containers")" = "$updater_before" ] ||
            fail "a Git installation recreated the Release updater"
        grep -Fxq "MODEMDECK_UPDATER_IMAGE_REF=$old_updater_ref" "${fixture}/.env" ||
            fail "Git installation discarded the retained Updater digest"
        common_env MODEMDECK_TEST_DIGEST_OFFSET=4 \
            "${fixture}/install.sh" --release --version v1.9.4 >"${test_root}/switch-ok.log" 2>&1 || {
            cat "${test_root}/switch-ok.log" >&2
            fail "could not switch back to Release"
        }
        number=4
        for component in api web hardware updater; do
            number=$((number + 1))
            repo=ghcr.io/human-agent65535/modemdeck
            [ "$component" = api ] || repo="${repo}-$component"
            common_env docker image inspect --format '{{.Id}}' "$repo@sha256:$(printf '%064d' "$number")"
        done >"${test_root}/release.images"
        running_images >"${test_root}/after.images"
        cmp "${test_root}/release.images" "${test_root}/after.images" || fail "switch left old images"
        grep -qx 'MODEMDECK_DEPLOYMENT_SOURCE=release' "${fixture}/.env" || fail "switch left Git mode enabled"
        grep -qx 'v1.9.4' "${test_root}/updater-state/installed-version" || fail "switch left the old version"
        printf '%s\n' 'release-to-git: retained the Updater pin and switched all four services back to Release'
        exit 0
    fi

    # A stopped Web and a missing Updater still belong to an existing deployment.
    printf '%s\n' false >"${test_root}/services/modemdeck"
    rm "${test_root}/services/updater"
    mkdir -p "${test_root}/systemctl"
    write_unit_state ModemManager.service enabled 1
    cp "${fixture}/.env" "${test_root}/before.env"
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail MODEMDECK_TEST_UNHEALTHY_SERVICE=modemdeck \
        "${fixture}/install.sh" --version v1.9.4 >"${test_root}/repair.log" 2>&1; then
        fail "repair accepted an unhealthy Web"
    fi
    grep -Fq 'modemdeck did not become healthy' "${test_root}/repair.log" || fail "wrong failure"
    grep -Fxq '  ModemManager.service (host): masked, inactive' "${test_root}/repair.log" ||
        fail "report did not say that host ModemManager stays masked"
    if grep -Eq '^docker\|(start |stop |rm |compose .* (down|up .* (hardware|api|updater))([ ]|$))|^systemctl\|unmask ' "${test_root}/commands.log"; then
        fail "repair modified another service or continued after failure"
    fi
    [ "$(grep -Ec '^docker\|compose .* up ' "${test_root}/commands.log")" = 1 ] ||
        fail "repair did not stop after the first replacement"
    [ "$(grep -Ec '^docker\|compose .* ps .*--format' "${test_root}/commands.log")" = 2 ] ||
        fail "expected one initial inventory and one failure report"
    grep -qx true "${test_root}/services/modemdeck" || fail "failed repair removed Web"
    [ ! -e "${test_root}/services/updater" ] || fail "repair continued to Updater"
    for service in hardware api; do
        grep -q "^  $service: running previous container" "${test_root}/repair.log" || fail "report missed $service"
    done
    grep -q '^  modemdeck: running replacement' "${test_root}/repair.log" || fail "report missed replaced Web"
    grep -q '^  updater: unknown (no container listed)' "${test_root}/repair.log" || fail "report guessed Updater"
    grep -Fq '.env: untouched by installer (MODEMDECK_VERSION=v1.9.3)' "${test_root}/repair.log" || fail "wrong .env"
    grep -Fq 'Updater installed-version: v1.9.3' "${test_root}/repair.log" || fail "wrong disk release"
    cmp "${fixture}/.env" "${test_root}/before.env" || fail "early failure changed .env"

    # Only a stopped container outside the active Git profile remains, with no .env.
    rm "${test_root}/services/hardware" "${test_root}/services/api" "${test_root}/services/modemdeck" "${fixture}/.env"
    rm "${test_root}/updater-state/installed-version"
    printf '%s\n' false >"${test_root}/services/updater"
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail "${fixture}/install.sh" --git --rebuild-all \
        >"${test_root}/stopped.log" 2>&1; then
        fail "rebuild accepted unhealthy Hardware"
    fi
    grep -q '^  updater: stopped' "${test_root}/stopped.log" || fail "report missed stopped Updater"
    grep -Fxq '  Updater installed-version: missing' "${test_root}/stopped.log" || fail 'report missed absent version record'
    grep -Fq '.env: missing' "${test_root}/stopped.log" || fail "report missed absent .env"
    grep -qx false "${test_root}/services/updater" || fail "rebuild touched the stopped Updater"
    if grep -Eq '^docker\|compose .* down( |$)' "${test_root}/commands.log"; then fail "repair ran down"; fi
    [ ! -e "${test_root}/services/api" ] || fail "rebuild continued past the Hardware failure"

    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail MODEMDECK_TEST_FAIL_STATUS_AFTER_UP="${test_root}/ps-fail" \
        "${fixture}/install.sh" --git --rebuild-all >"${test_root}/unknown.log" 2>&1; then
        fail "rebuild accepted unreadable status"
    fi
    for service in hardware api modemdeck updater cloudflared; do
        grep -q "^  $service: unknown (status unavailable)" "${test_root}/unknown.log" ||
            fail "report guessed $service after a failed status read"
    done

    mkdir "${test_root}/updater-state/installed-version"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail "${fixture}/install.sh" --git --rebuild-all \
        >"${test_root}/unreadable-version.log" 2>&1; then
        fail 'rebuild accepted unhealthy Hardware with an unreadable version record'
    fi
    grep -Fxq '  Updater installed-version: unknown' "${test_root}/unreadable-version.log" ||
        fail 'report did not distinguish an unreadable version record from an absent record'
    rmdir "${test_root}/updater-state/installed-version"

    # A late failure must report the files actually committed.
    if common_env MODEMDECK_TEST_DIGEST_OFFSET=4 MODEMDECK_INSTALL_STATE_DIR="${test_root}/new-state" \
        MODEMDECK_TEST_FAIL_COMMIT_ENV="${fixture}/.env" \
        "${fixture}/install.sh" --version v1.9.4 >"${test_root}/late.log" 2>&1; then
        fail "installation accepted a failed host-state write"
    fi
    grep -Fq '.env: matches the requested configuration (MODEMDECK_VERSION=v1.9.4)' "${test_root}/late.log" ||
        fail "late failure did not report the installed .env"
    grep -Fq 'Updater installed-version: v1.9.4' "${test_root}/late.log" || fail "late failure reported the wrong release"
    grep -qx 'MODEMDECK_VERSION=v1.9.4' "${fixture}/.env" || fail "late failure changed .env"
    grep -qx 'v1.9.4' "${test_root}/updater-state/installed-version" || fail "late failure changed installed-version"
    printf '%s\n' 'partial-repair: failure stopped at the selected service and reported live containers and disk state'
    exit 0
fi

# Reject invalid and overflowing ports before changing services or containers.
for invalid_port in 0 65536 184467440737095516160; do
    : >"${test_root}/commands.log"
    if common_env "${fixture}/install.sh" --git --port "$invalid_port" \
        >"${test_root}/invalid-port-output.log" 2>&1; then
        fail "installer accepted invalid port: $invalid_port"
    fi
    grep -Fq -- '--port must be between 1 and 65535' \
        "${test_root}/invalid-port-output.log" ||
        fail "installer did not reject the port range before continuing"
    if grep -Ev '^docker\|(info|compose version)$' "${test_root}/commands.log"; then
        fail "invalid port changed deployment"
    fi
    [ ! -e "${test_root}/data" ] || fail "invalid port created application data"
done

printf '%s\n' 'MODEMDECK_PORT=typo' >"${fixture}/.env"
if ! common_env "${fixture}/install.sh" --check --git --port 7577 >"${test_root}/port-override.log" 2>&1; then
    cat "${test_root}/port-override.log" >&2
    fail 'the overridden .env port blocked inventory'
fi
grep -Fxq 'MODEMDECK_PORT=typo' "${fixture}/.env" || fail 'the read-only check wrote .env'
rm "${fixture}/.env"

mkdir -p \
    "${test_root}/data/recordings/call_existing" \
    "${test_root}/data/tls" \
    "${test_root}/secrets" \
    "${test_root}/systemctl"
chmod 0751 "${test_root}/secrets"
printf '%s\n' database-before >"${test_root}/data/modemdeck.db"
printf '%s\n' recording-before \
    >"${test_root}/data/recordings/call_existing/segment.opus"
printf '%s\n' user-certificate-before >"${test_root}/data/tls/user.crt"
printf '%s\n' settings-key-before >"${test_root}/secrets/settings"
chmod 0770 \
    "${test_root}/data/recordings" \
    "${test_root}/data/recordings/call_existing" \
    "${test_root}/data/tls"
chmod 0660 \
    "${test_root}/data/recordings/call_existing/segment.opus" \
    "${test_root}/data/tls/user.crt"

# Persistent application state must never contain links that can escape the
# data directory during a privileged ownership normalization.
printf '%s\n' outside-before >"${test_root}/outside"
ln -s "${test_root}/outside" "${test_root}/data/escape"
if common_env \
    "${fixture}/scripts/prepare-modemdeck-data.sh" "${test_root}/data" \
    >"${test_root}/prepare-link-output.log" 2>&1
then
    fail "data preparation accepted a nested symbolic link"
fi
grep -qx 'outside-before' "${test_root}/outside" ||
    fail "data preparation changed a symbolic-link target outside the data directory"
grep -Fq 'application data must not contain symbolic links' \
    "${test_root}/prepare-link-output.log" ||
    fail "data preparation did not explain the symbolic-link rejection"
rm -f -- "${test_root}/data/escape"

# A failed simple startup must return host service state to its exact baseline.
: >"${test_root}/commands.log"
write_unit_state ModemManager.service enabled 1
write_unit_state modemdeck-agent.service masked 0
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=fail \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --allow-dirty \
        >"${test_root}/simple-output.log" 2>&1
then
    fail "simple failure fixture unexpectedly succeeded"
fi
grep -qx 'enabled=enabled' \
    "${test_root}/systemctl/ModemManager.service" ||
    fail "simple rollback did not restore ModemManager enable state"
grep -qx 'active=1' "${test_root}/systemctl/ModemManager.service" ||
    fail "simple rollback did not restart ModemManager"
grep -qx 'enabled=masked' \
    "${test_root}/systemctl/modemdeck-agent.service" ||
    fail "simple rollback changed the legacy Agent mask state"
grep -qx 'active=0' "${test_root}/systemctl/modemdeck-agent.service" ||
    fail "simple rollback changed the legacy Agent active state"
grep -Fq 'docker|compose ' "${test_root}/commands.log" ||
    fail "simple fixture did not reach Docker Compose"
grep -Eq '^docker\|compose .* down( |$)' "${test_root}/commands.log" ||
    fail "simple failure did not remove the incomplete deployment"
[ ! -e "${test_root}/state/install/host-services.state" ] ||
    fail "successful simple rollback retained baseline state"
[ ! -e "${test_root}/state/install/host-services.rollback" ] ||
    fail "successful simple rollback retained transaction state"
[ ! -e "${fixture}/.env" ] ||
    fail "failed simple installation persisted Compose environment"
[ "$(file_mode "${test_root}/secrets")" = 751 ] ||
    fail "installation changed the existing secret directory mode"
for directory in "${fixture}/secrets" "${test_root}/state/install"; do
    [ "$(file_mode "$directory")" = 700 ] ||
        fail "installer did not create a private directory: $directory"
    chmod 0750 "$directory"
done
[ "$(file_mode "${test_root}/data/recordings")" = 700 ] ||
    fail "recording root was not normalized to mode 0700"
[ "$(file_mode "${test_root}/data/recordings/call_existing")" = 700 ] ||
    fail "recording call directory was not normalized to mode 0700"
[ "$(file_mode "${test_root}/data/recordings/call_existing/segment.opus")" = 600 ] ||
    fail "recording file was not normalized to mode 0600"
[ "$(file_mode "${test_root}/data/tls")" = 750 ] ||
    fail "TLS directory was not normalized to mode 0750"
[ "$(file_mode "${test_root}/data/tls/user.crt")" = 640 ] ||
    fail "TLS file was not normalized to mode 0640"
grep -Eq "^chown\\|-h [^ ]+ ${test_root}/data( |$)" \
    "${test_root}/commands.log" ||
    fail "data ownership normalization can dereference symbolic links"

# Advanced mode must never mutate host services and must preserve local state.
: >"${test_root}/commands.log"
rm -f -- "${test_root}/systemctl/modemdeck-agent.service"
write_unit_state ModemManager.service enabled 1
cat >"${test_root}/assignments.json" <<'EOF'
{
  "version": 1,
  "host": {
    "proc_root": "/run/host-proc",
    "system_bus_address": "unix:path=/run/host-dbus/system_bus_socket"
  },
  "assignments": [
    {
      "id": "modem-bay-a",
      "required_at_startup": false,
      "match": {
        "usb": {
          "vendor_id": "2c7c",
          "product_id": "0125",
          "serial": "SERIAL-001"
        }
      }
    }
  ]
}
EOF
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_HOST_DBUS_SOCKET=/var/run/docker.sock \
    "${fixture}/install.sh" \
        --git \
        --mode advanced \
        --assignment-file "${test_root}/assignments.json" \
        --allow-dirty \
        >"${test_root}/advanced-output.log" 2>&1

if grep -q '^systemctl|' "${test_root}/commands.log"; then
    fail "advanced mode inspected or mutated a host service"
fi
grep -qx 'enabled=enabled' \
    "${test_root}/systemctl/ModemManager.service" ||
    fail "advanced mode changed ModemManager enable state"
grep -qx 'active=1' "${test_root}/systemctl/ModemManager.service" ||
    fail "advanced mode changed ModemManager active state"
grep -Fq 'run --rm --no-deps --entrypoint /usr/local/bin/modemdeck-device-owner' \
    "${test_root}/commands.log" ||
    fail "advanced mode skipped authoritative assignment validation"
grep -Fq 'MODEMDECK_HARDWARE_MODE=advanced' "${fixture}/.env" ||
    fail "advanced mode was not persisted"
grep -Fq "MODEMDECK_ASSIGNMENT_FILE=${test_root}/assignments.json" \
    "${fixture}/.env" ||
    fail "advanced assignment path was not persisted"
[ ! -e "${test_root}/state/install/host-services.state" ] ||
    fail "advanced mode created host service state"

for preserved_file in \
    "${test_root}/data/modemdeck.db:database-before" \
    "${test_root}/data/tls/user.crt:user-certificate-before" \
    "${test_root}/secrets/settings:settings-key-before"
do
    preserved_path=${preserved_file%%:*}
    preserved_value=${preserved_file#*:}
    grep -qx "$preserved_value" "$preserved_path" ||
        fail "advanced installation replaced persistent file: $preserved_path"
done

# The installer generates the one-time Quick Start setup code like the other
# secrets, passes its path to the API, and prints only the path.
setup_code_file="${test_root}/secrets/setup-code"
[ -f "$setup_code_file" ] || fail "installer did not generate the setup code"
[ "$(file_mode "$setup_code_file")" = 440 ] ||
    fail "setup code permissions differ from the settings key"
setup_code=$(tr -d '\r\n' <"$setup_code_file")
[ "${#setup_code}" -ge 16 ] || fail "setup code is shorter than 16 characters"
grep -qx "MODEMDECK_SETUP_CODE_FILE=${setup_code_file}" "${fixture}/.env" ||
    fail "setup code path was not persisted for Compose"
grep -Fq "complete Web Quick Start with the setup code in ${setup_code_file}" \
    "${test_root}/advanced-output.log" ||
    fail "installer did not print where the setup code is"
if grep -Fq "$setup_code" "${test_root}/advanced-output.log" \
    "${test_root}/commands.log"
then
    fail "installer printed or logged the setup code itself"
fi

# A repeated install without options must keep the mode, the assignments, and
# the source build, and the same database, TLS, and secret contents.
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_HOST_DBUS_SOCKET=/var/run/docker.sock \
    "${fixture}/install.sh" >"${test_root}/advanced-repeat-output.log" 2>&1 || {
    cat "${test_root}/advanced-repeat-output.log" >&2
    fail "could not repeat the installation without options"
}
if grep -q '^systemctl|' "${test_root}/commands.log"; then
    fail "repeat installation took over the host's modem services"
fi
if grep -q '^docker|pull ' "${test_root}/commands.log"; then
    fail "repeat installation replaced the source build with release images"
fi
for retained_setting in \
    MODEMDECK_HARDWARE_MODE=advanced \
    "MODEMDECK_ASSIGNMENT_FILE=${test_root}/assignments.json" \
    MODEMDECK_DEPLOYMENT_SOURCE=git
do
    grep -Fqx "$retained_setting" "${fixture}/.env" ||
        fail "repeat installation did not keep $retained_setting"
done
grep -qx 'user-certificate-before' "${test_root}/data/tls/user.crt" ||
    fail "repeat installation replaced the user certificate"
grep -qx 'database-before' "${test_root}/data/modemdeck.db" ||
    fail "repeat installation replaced the database"
grep -qx 'settings-key-before' "${test_root}/secrets/settings" ||
    fail "repeat installation replaced the settings key"
grep -qx "$setup_code" "$setup_code_file" ||
    fail "repeat installation replaced the setup code"

# Cloudflare is an installer-owned optional service. The connector works
# using WSS, while the API hostname is discovered from active ingress.
mkdir -m 0755 "${test_root}/tunnel"
printf '%s\n' \
    'eyJhbGciOiJIUzI1NiJ9X19tb2RlbWRlY2tfZGVwbG95bWVudF90ZXN0X3Rva2VuX19sb25nX2Vub3VnaF9mb3JfdmFsaWRhdGlvbg' \
    >"${test_root}/cloudflare-token-input"
printf '%s\n' \
    'MODEMDECK_CLOUDFLARE_HOSTNAME=stale.example.com' \
    'MODEMDECK_CLOUDFLARE_PUBLIC_URL=https://stale.example.com' \
    >>"${fixture}/.env"
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_HOST_DBUS_SOCKET=/var/run/docker.sock \
    MODEMDECK_CLOUDFLARE_TOKEN_FILE="${test_root}/tunnel/token" \
    "${fixture}/install.sh" \
        --git \
        --mode advanced \
        --assignment-file "${test_root}/assignments.json" \
        --cloudflare-token-file "${test_root}/cloudflare-token-input" \
        --allow-dirty \
        >"${test_root}/cloudflare-only-output.log" 2>&1
[ "$(file_mode "${test_root}/tunnel")" = 755 ] ||
    fail "installation changed the existing Cloudflare token directory mode"
[ "$(file_mode "${test_root}/tunnel/token")" = 440 ] ||
    fail "installed Cloudflare token does not have mode 0440"
if [ -e "${fixture}/secrets/cloudflare-turn-token" ]; then
    fail "Tunnel-only installation created a TURN token secret"
fi
if grep -Fq 'docker-compose.cloudflare-turn.yml' \
    "${test_root}/commands.log"
then
    fail "Tunnel-only installation enabled the TURN Compose override"
fi
# Upgrading a previously configured relay removes only the retired ENV keys
# and runtime mounts. The unused user token and Tunnel remain intact. A stale
# override file may still be present in a checkout but must never be selected.
printf '%s\n' 'unused-legacy-token' >"${fixture}/secrets/cloudflare-turn-token"
printf '%s\n' \
    'MODEMDECK_CLOUDFLARE_TURN_KEY_ID=0123456789abcdef0123456789abcdef' \
    'MODEMDECK_CLOUDFLARE_TURN_TOKEN_FILE=./secrets/cloudflare-turn-token' \
    >>"${fixture}/.env"
printf '%s\n' 'obsolete override must not be used' >"${fixture}/docker-compose.cloudflare-turn.yml"
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_HOST_DBUS_SOCKET=/var/run/docker.sock \
    MODEMDECK_TEST_EXISTING_CLOUDFLARED=true \
    "${fixture}/install.sh" --git --mode advanced \
        --assignment-file "${test_root}/assignments.json" --allow-dirty \
        >"${test_root}/retired-relay-output.log" 2>&1
if grep -Eq '^MODEMDECK_CLOUDFLARE_TURN_' "${fixture}/.env"; then
    fail "retired relay settings survived upgrade"
fi
if grep -Fq 'docker-compose.cloudflare-turn.yml' "${test_root}/commands.log"; then
    fail "retired relay override was used during upgrade"
fi
grep -qx 'unused-legacy-token' "${fixture}/secrets/cloudflare-turn-token" ||
    fail "upgrade destroyed the unused user token"
grep -qx 'MODEMDECK_CLOUDFLARE_ENABLED=true' "${fixture}/.env" ||
    fail "relay cleanup disabled Tunnel"
grep -Fq 'docker-compose.cloudflare.yml' "${test_root}/commands.log" ||
    fail "relay cleanup removed Tunnel override"
grep -Fqx 'docker|stop --time 20 manual-cloudflared-id' "${test_root}/commands.log" ||
    fail "installer did not retire the running manual connector"
grep -Eq '^docker\|compose .* up .* --force-recreate api$' \
    "${test_root}/commands.log" || fail "relay cleanup did not reload API mounts"
if grep -Eq '^docker\|compose .* up .* (hardware|cloudflared)( |$)' "${test_root}/commands.log"; then
    fail "relay cleanup restarted hardware or Tunnel"
fi
# Remove this deliberately untracked fixture before later clean-Git tests.
rm -f -- "${fixture}/docker-compose.cloudflare-turn.yml"
# Removed enable/disable flags fail before changing any deployment.
: >"${test_root}/commands.log"
if common_env "${fixture}/install.sh" --cloudflare-turn-key-id ignored \
    >"${test_root}/retired-option-output.log" 2>&1; then
    fail "retired TURN enable flag remains supported"
fi
[ ! -s "${test_root}/commands.log" ] || fail "retired option changed deployment"

# A successful simple install requires host ModemManager to be masked. A
# stopped and disabled legacy Agent may retain its local unit file when systemd
# cannot replace that file with a mask.
: >"${test_root}/commands.log"
write_unit_state ModemManager.service enabled 1
write_unit_state modemdeck-agent.service disabled 1
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_TEST_MASK_FAILURE_UNIT=modemdeck-agent.service \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --allow-dirty \
        >"${test_root}/simple-success-output.log" 2>&1
grep -qx 'enabled=masked' \
    "${test_root}/systemctl/ModemManager.service" ||
    fail "simple success did not mask ModemManager"
grep -qx 'enabled=disabled' \
    "${test_root}/systemctl/modemdeck-agent.service" ||
    fail "simple success did not disable the legacy Agent"
for simple_unit in ModemManager.service modemdeck-agent.service; do
    grep -qx 'active=0' "${test_root}/systemctl/${simple_unit}" ||
        fail "simple success did not stop $simple_unit"
done
grep -qx 'status|installed' \
    "${test_root}/state/install/host-services.state" ||
    fail "simple success did not retain the original host service state"
for directory in "${fixture}/secrets" "${test_root}/state/install"; do
    [ "$(file_mode "$directory")" = 750 ] ||
        fail "repeat installation changed the existing directory mode: $directory"
done
[ ! -e "${test_root}/state/install/host-services.rollback" ] ||
    fail "simple success retained a completed rollback transaction"
grep -Fq 'MODEMDECK_HARDWARE_MODE=simple' "${fixture}/.env" ||
    fail "simple mode was not persisted"
grep -qx 'user-certificate-before' "${test_root}/data/tls/user.crt" ||
    fail "simple installation replaced the user certificate"
grep -qx 'database-before' "${test_root}/data/modemdeck.db" ||
    fail "simple installation replaced the database"

# A running Web service owns only the port it publishes. Ports 7577 (1D99) and
# 8443 (20FB) are both listening.
cp "${test_root}/proc/net/tcp" "${test_root}/proc/net/tcp.empty"
printf '%s\n' \
    '   0: 0100007F:1D99 00000000:0000 0A' \
    '   1: 00000000:20FB 00000000:0000 0A' \
    >>"${test_root}/proc/net/tcp"
common_env "${fixture}/install.sh" --check --git >"${test_root}/own-port.log" 2>&1 || {
    cat "${test_root}/own-port.log" >&2
    fail "the running Web service's own port blocked the check"
}
if common_env "${fixture}/install.sh" --check --git --port 8443 >"${test_root}/busy-port.log" 2>&1; then
    fail "a port used by another process was accepted while Web is running"
fi
grep -Fq 'TCP port 8443 is already in use by another host process' "${test_root}/busy-port.log" ||
    fail "the busy port was not named"
mv "${test_root}/proc/net/tcp.empty" "${test_root}/proc/net/tcp"

# A release that changes only API/Web inputs must retain the running hardware
# image and container. The root Dockerfile builds both application images but
# not the independently versioned hardware image.
hardware_version_before=$(sed -n \
    's/^MODEMDECK_HARDWARE_VERSION=//p' "${fixture}/.env")
printf '%s\n' '# selective-v2' >>"${fixture}/Dockerfile"
git -C "$fixture" add Dockerfile
git -C "$fixture" \
    -c user.name=ModemDeck \
    -c user.email=modemdeck@example.invalid \
    commit --quiet -m api-web-update
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version selective-v2 \
        >"${test_root}/selective-update-output.log" 2>&1
grep -Eq '^docker\|compose .* build api modemdeck( |$)' \
    "${test_root}/commands.log" ||
    fail "API/Web update did not build exactly the changed images"
if grep -Eq '^docker\|compose .* build .*hardware' \
    "${test_root}/commands.log"
then
    fail "API/Web update rebuilt the hardware image"
fi
if grep -Eq '^docker\|compose .* up .* hardware( |$)' \
    "${test_root}/commands.log"
then
    fail "API/Web update restarted the hardware container"
fi
grep -Eq '^docker\|compose .* up .* --no-deps .*--force-recreate api$' \
    "${test_root}/commands.log" ||
    fail "API/Web update did not target the API container independently"
grep -Eq '^docker\|compose .* up .* --no-deps .*--force-recreate modemdeck$' \
    "${test_root}/commands.log" ||
    fail "API/Web update did not target the Web container independently"
grep -Fq 'Containers:    hardware=retain, api=update, web=update' \
    "${test_root}/selective-update-output.log" ||
    fail "API/Web update plan did not report retained hardware"
[ "$(sed -n 's/^MODEMDECK_HARDWARE_VERSION=//p' "${fixture}/.env")" \
    = "$hardware_version_before" ] ||
    fail "API/Web update changed the retained hardware image tag"
grep -qx 'MODEMDECK_API_VERSION=selective-v2' "${fixture}/.env" ||
    fail "API component version was not advanced"
grep -qx 'MODEMDECK_WEB_VERSION=selective-v2' "${fixture}/.env" ||
    fail "Web component version was not advanced"

# External hardware configuration is not part of the Git diff or Compose
# service hash. Persist its baseline, then verify a same-path content change
# force-recreates Hardware without rebuilding its image.
cp "${fixture}/hardware/config/media-bindings.empty.json" \
    "${test_root}/media-bindings.json"
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version selective-v2 \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/media-bindings-baseline-output.log" 2>&1
printf '\n' >>"${test_root}/media-bindings.json"
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version selective-v2 \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/media-bindings-update-output.log" 2>&1
if grep -Eq '^docker\|compose .* build( |$)' \
    "${test_root}/commands.log"
then
    fail "external media-binding update rebuilt a component image"
fi
grep -Eq '^docker\|compose .* up .* --force-recreate hardware$' \
    "${test_root}/commands.log" ||
    fail "external media-binding update did not replace Hardware"

# If Hardware and its retained image are both missing, rebuild it using the
# requested version.
rm "${test_root}/services/hardware"
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_TEST_MISSING_IMAGE="modemdeck-hardware:${hardware_version_before}" \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version recovered-v3 \
        >"${test_root}/missing-image-output.log" 2>&1
grep -Eq '^docker\|compose .* build hardware( |$)' \
    "${test_root}/commands.log" ||
    fail "missing retained Hardware image was not rebuilt"
grep -Eq '^docker\|compose .* up .* --force-recreate hardware$' \
    "${test_root}/commands.log" ||
    fail "rebuilt missing Hardware image did not replace its container"
if grep -Eq '^docker\|compose .* build .*(api|modemdeck)' \
    "${test_root}/commands.log"
then
    fail "missing Hardware image rebuilt an unchanged application image"
fi
grep -qx 'MODEMDECK_HARDWARE_VERSION=recovered-v3' "${fixture}/.env" ||
    fail "rebuilt missing Hardware image retained its unavailable old tag"

# The explicit escape hatch rebuilds every image and force-recreates the full
# stack, including Hardware/ModemManager.
: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version full-v2 \
        --rebuild-all \
        >"${test_root}/full-rebuild-output.log" 2>&1
grep -Eq '^docker\|compose .* build hardware api modemdeck( |$)' \
    "${test_root}/commands.log" ||
    fail "--rebuild-all did not build every component image"
grep -Eq '^docker\|compose .* up .* --force-recreate( |$)' \
    "${test_root}/commands.log" ||
    fail "--rebuild-all did not force-recreate the deployment"
grep -Fq 'Update plan:   rebuild images and recreate all selected ModemDeck services' \
    "${test_root}/full-rebuild-output.log" ||
    fail "--rebuild-all did not report its disruptive update plan"
for component_key in \
    MODEMDECK_API_VERSION \
    MODEMDECK_WEB_VERSION \
    MODEMDECK_HARDWARE_VERSION
do
    grep -qx "${component_key}=full-v2" "${fixture}/.env" ||
        fail "--rebuild-all did not advance $component_key"
done

# Selective --git rebuilds use the same path-to-component map as the release
# planner; run the shared cases through the installer.
case_number=0
grep -v '^#' "${tests_dir}/component-paths.cases" |
while IFS='|' read -r case_path expected; do
    case_number=$((case_number + 1))
    case_version="paths-${case_number}"
    mkdir -p "${fixture}/$(dirname -- "$case_path")"
    printf '%s\n' "$case_version" >>"${fixture}/${case_path}"
    git -C "$fixture" add -- "$case_path"
    git -C "$fixture" \
        -c user.name=ModemDeck \
        -c user.email=modemdeck@example.invalid \
        commit --quiet -m "$case_version"
    expected_build=
    case ",${expected}," in *,hardware,*) expected_build=hardware ;; esac
    case ",${expected}," in
        *,api,*) expected_build="${expected_build:+${expected_build} }api" ;;
    esac
    case ",${expected}," in
        *,web,*) expected_build="${expected_build:+${expected_build} }modemdeck" ;;
    esac
    common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
        "${fixture}/install.sh" --git --mode simple --version "$case_version" \
        >"${test_root}/component-path-output.log" 2>&1 ||
        fail "installer failed for changed path $case_path"
    actual_build=$(sed -n 's/^Build images:  //p' \
        "${test_root}/component-path-output.log")
    [ "$actual_build" = "$expected_build" ] ||
        fail "$case_path rebuilt '${actual_build}', expected '${expected_build}'"
done

# --release replaces the source build with the published release and pins every
# ModemDeck image to the digest returned by the registry. The updater is part
# of this release deployment.
printf '%s\n' '1.9.3' >"${fixture}/VERSION"
cp "${fixture}/.env" "${test_root}/before-required-updater.env"
: >"${test_root}/commands.log"
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_TEST_PULL_FAILURE="ghcr.io/human-agent65535/modemdeck-updater@sha256:$(printf '%064d' 4)" \
    "${fixture}/install.sh" \
        --release \
        --mode simple \
        --version v1.9.3 \
        >"${test_root}/missing-updater-output.log" 2>&1
then
    fail "release deployment accepted a missing updater image"
fi
cmp -s "${fixture}/.env" "${test_root}/before-required-updater.env" ||
    fail "missing updater image changed the installed Compose environment"

: >"${test_root}/commands.log"
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" \
        --release \
        --mode simple \
        --version v1.9.3 \
        >"${test_root}/release-output.log" 2>&1
node_image=$(sed -n 's/^ARG NODE_IMAGE=//p' "${fixture}/Dockerfile")
grep -F "docker|run --rm -i " "${test_root}/commands.log" |
    grep -F " --entrypoint node ${node_image} --input-type=module - v1.9.3 " |
    grep -q . ||
    fail "release deployment did not verify the v1.9.3 manifest with the pinned Node image"
grep -Fq 'https://github.com/human-agent65535/ModemDeck/releases/download/%s/release-manifest.json' \
    "${test_root}/commands.log" ||
    fail "release deployment did not verify the published release manifest"
assert_release_pulls
if grep -Eq '^docker\|pull [^@]+:v1\.9\.3$' "${test_root}/commands.log"; then
    fail "release deployment pulled a mutable release tag"
fi
if grep -Eq '^docker\|compose .* build( |$)' "${test_root}/commands.log"; then
    fail "default release deployment built a local image"
fi
grep -Fq 'Deployment:    release' "${test_root}/release-output.log" ||
    fail "default installer mode did not report release deployment"
grep -Fq 'Update plan:   pull the digests of the signed release manifest' "${test_root}/release-output.log" ||
    fail "release deployment did not say that it pulls published images"
if grep -E '^Update plan:.*build' "${test_root}/release-output.log"; then
    fail "release deployment announced an image build"
fi
grep -qx "MODEMDECK_API_IMAGE_REF=ghcr.io/human-agent65535/modemdeck@sha256:$(printf '%064d' 1)" \
    "${fixture}/.env" ||
    fail "default release deployment did not pin the signed API digest"
for retained_version in \
    MODEMDECK_API_VERSION=v1.9.3 \
    MODEMDECK_WEB_VERSION=v1.9.3 \
    MODEMDECK_HARDWARE_VERSION=v1.9.3 \
    MODEMDECK_UPDATER_VERSION=v1.9.3
do
    grep -qx "$retained_version" "${fixture}/.env" ||
        fail "default release deployment ignored component version: $retained_version"
done
grep -qx 'MODEMDECK_UPDATER_URL=http://updater:8081' "${fixture}/.env" ||
    fail "default release deployment did not enable the updater control plane"
grep -qx 'v1.9.3' "${test_root}/updater-state/installed-version" ||
    fail "release deployment did not record its version for the updater"

# A manifest that fails verification stops the installation before any pull.
cp "${fixture}/.env" "${test_root}/before-unverified.env"
: >"${test_root}/commands.log"
if common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_TEST_MANIFEST_FAILURE=true \
    "${fixture}/install.sh" --mode simple --version v1.9.3 \
    >"${test_root}/unverified-output.log" 2>&1
then
    fail "release deployment accepted an unverified manifest"
fi
grep -Fq 'the v1.9.3 release manifest failed verification; no image was pulled' \
    "${test_root}/unverified-output.log" ||
    fail "unverified manifest was not reported"
if grep -Eq '^docker\|(pull|compose .* up)' "${test_root}/commands.log"; then
    fail "unverified manifest pulled images or replaced containers"
fi
cmp -s "${fixture}/.env" "${test_root}/before-unverified.env" ||
    fail "unverified manifest changed the installed Compose environment"

# A configured image that the signed manifest does not publish is refused.
: >"${test_root}/commands.log"
if common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_IMAGE=ghcr.io/example/modemdeck \
    "${fixture}/install.sh" --mode simple --version v1.9.3 \
    >"${test_root}/foreign-image-output.log" 2>&1
then
    fail "release deployment pulled an image the signed manifest does not publish"
fi
grep -Fq 'the signed v1.9.3 manifest does not publish api as ghcr.io/example/modemdeck' \
    "${test_root}/foreign-image-output.log" ||
    fail "foreign image refusal was not reported"
if grep -Fq 'docker|pull ghcr.io/example/modemdeck' "${test_root}/commands.log"; then
    fail "foreign image was pulled"
fi

# A new release can reuse hardware content. Cover both modern digest-only
# references and an installed tag@digest pin from an older installer.
previous_api_ref=$(sed -n 's/^MODEMDECK_API_IMAGE_REF=//p' "${fixture}/.env")
previous_hardware_ref=$(sed -n 's/^MODEMDECK_HARDWARE_IMAGE_REF=//p' "${fixture}/.env")
legacy_hardware_ref=$(printf '%s' "$previous_hardware_ref" | sed 's/@/:v1.9.3@/')
sed "s|^MODEMDECK_HARDWARE_IMAGE_REF=.*|MODEMDECK_HARDWARE_IMAGE_REF=${legacy_hardware_ref}|" \
    "${fixture}/.env" >"${test_root}/legacy.env"
cp "${test_root}/legacy.env" "${fixture}/.env"
printf '%s\n' '1.9.4' >"${fixture}/VERSION"
common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" --mode simple --version v1.9.4 \
    >"${test_root}/same-digest-upgrade.log" 2>&1
[ "$(sed -n 's/^MODEMDECK_API_IMAGE_REF=//p' "${fixture}/.env")" = "$previous_api_ref" ] ||
    fail "unchanged API digest changed its Compose image reference"
[ "$(sed -n 's/^MODEMDECK_HARDWARE_IMAGE_REF=//p' "${fixture}/.env")" = "$legacy_hardware_ref" ] ||
    fail "unchanged hardware digest changed its legacy Compose image reference"

# An update applied by the updater leaves this checkout's VERSION behind.
# Re-running the installer must not silently deploy the older release.
printf '%s\n' v1.10.0 >"${test_root}/updater-state/installed-version"
cp "${fixture}/.env" "${test_root}/before-downgrade.env"
: >"${test_root}/commands.log"
if common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" --mode simple \
    >"${test_root}/implicit-downgrade.log" 2>&1
then
    fail "installer silently downgraded an updated deployment"
fi
grep -Fq "release v1.9.4 is older than the installed v1.10.0" \
    "${test_root}/implicit-downgrade.log" ||
    fail "implicit downgrade refusal did not explain the versions"
if grep -Eq '^docker\|(pull|compose .* up)' "${test_root}/commands.log"; then
    fail "refused downgrade pulled images or replaced containers"
fi
cmp -s "${fixture}/.env" "${test_root}/before-downgrade.env" ||
    fail "refused downgrade changed the installed Compose environment"
grep -qx 'v1.10.0' "${test_root}/updater-state/installed-version" ||
    fail "refused downgrade changed the updater's installed version"

# Without updater state, the installed .env version is authoritative.
rm -f -- "${test_root}/updater-state/installed-version"
sed 's/^MODEMDECK_VERSION=.*/MODEMDECK_VERSION=v1.10.0/' \
    "${test_root}/before-downgrade.env" >"${fixture}/.env"
if common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" --mode simple --check \
    >"${test_root}/implicit-env-downgrade.log" 2>&1
then
    fail "installer accepted a downgrade from the installed .env version"
fi
grep -Fq "release v1.9.4 is older than the installed v1.10.0" \
    "${test_root}/implicit-env-downgrade.log" ||
    fail "downgrade check ignored the installed .env version"

# An explicit --version is a deliberate downgrade; afterwards the updater
# reports the release that actually runs.
printf '%s\n' v1.10.0 >"${test_root}/updater-state/installed-version"
common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    "${fixture}/install.sh" --mode simple --version v1.9.4 \
    >"${test_root}/explicit-downgrade.log" 2>&1 ||
    fail "explicit --version downgrade was refused"
grep -qx 'MODEMDECK_VERSION=v1.9.4' "${fixture}/.env" ||
    fail "explicit downgrade did not install the requested release"
grep -qx 'v1.9.4' "${test_root}/updater-state/installed-version" ||
    fail "explicit downgrade left the updater reporting another installed version"

# The connector follows the verified manifest, as an updater upgrade does, unless
# the installed one is already newer.
tunnel_install() {
    sed -e "s/^MODEMDECK_CLOUDFLARED_VERSION=.*/MODEMDECK_CLOUDFLARED_VERSION=$1/" \
        -e "s/^MODEMDECK_CLOUDFLARED_DIGEST=.*/MODEMDECK_CLOUDFLARED_DIGEST=sha256:$(printf '%064d' 8)/" \
        "${fixture}/.env" >"${test_root}/tunnel.env"
    cp "${test_root}/tunnel.env" "${fixture}/.env"
    : >"${test_root}/commands.log"
    common_env MODEMDECK_TEST_DOCKER_HEALTH=healthy MODEMDECK_TEST_TUNNEL_VERSION=2026.12.1 \
        "${fixture}/install.sh" --mode simple --version v1.9.4 \
        >"${test_root}/tunnel.log" 2>&1 || fail "release install with connector $1 failed"
    grep -qx "MODEMDECK_CLOUDFLARED_VERSION=$2" "${fixture}/.env" ||
        fail "installed connector $1 did not become $2"
    grep -qx "MODEMDECK_CLOUDFLARED_DIGEST=sha256:$(printf '%064d' "$3")" "${fixture}/.env" ||
        fail "installed connector $1 got the wrong digest"
}
tunnel_install 2026.9.3 2026.12.1 7
tunnel_install 2027.1.0 2027.1.0 8

printf '%s\n' "install-behavior-test: ok"
