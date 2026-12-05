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
        case "$1" in modemdeck-installer-rollback:*) return 1 ;; esac
        recorded_id="sha256:present-$(printf '%s' "$1" | cksum | awk '{ print $1 }')"
    fi
    printf '%s\n' "$recorded_id"
}

container_for() {
    case "$1" in
        hardware) printf '%s\n' hardware-id ;;
        api) printf '%s\n' app-id ;;
        modemdeck) printf '%s\n' web-id ;;
        *) printf '%s-id\n' "$1" ;;
    esac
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
            *'com.docker.compose.oneoff'*)
                for state_file in "$services_dir"/*; do
                    [ -f "$state_file" ] || continue
                    service=${state_file##*/}
                    [ "$(container_for "$service")" = "$container_id" ] || continue
                    created_from=$(awk -v id="$container_id" '$1 == id { image = $2 } END { print image }' "$container_state")
                    [ -n "$created_from" ] || exit 1
                    printf '%s %s %s %s modemdeck False\n' \
                        "$service" "$created_from" "$(cat "$state_file")" "$container_id"
                    exit 0
                done
                exit 1
                ;;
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
        if [ "$container_id" = hardware-id ] && [ -n "${MODEMDECK_TEST_HEALTHY_HARDWARE_IMAGE:-}" ]; then
            running_image=$(awk '$1 == "hardware-id" { image = $2 } END { print image }' "$container_state")
            if [ "$running_image" = "$MODEMDECK_TEST_HEALTHY_HARDWARE_IMAGE" ]; then
                printf '%s\n' healthy
            else
                printf '%s\n' unhealthy
            fi
            exit 0
        fi
        if [ "$container_id" = "${MODEMDECK_TEST_UNHEALTHY_ID:-hardware-id}" ] &&
            { [ "${MODEMDECK_TEST_DOCKER_HEALTH:-healthy}" = fail ] ||
                { [ "${MODEMDECK_TEST_DOCKER_HEALTH:-healthy}" = fail-new ] &&
                    ! cmp -s "$(cat "${MODEMDECK_TEST_DOCKER_UP_MARKER}")" \
                        "$MODEMDECK_TEST_PREVIOUS_ENV"; }; }
        then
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
        state_file=$(service_state_file "$container_id") || exit 1
        running=false
        if [ "$1" = start ] && [ "${MODEMDECK_TEST_EXIT_ON_START:-}" != "$container_id" ]; then
            running=true
        fi
        printf '%s\n' "$running" >"$state_file"
        exit 0
        ;;
    ps)
        case " $* " in *' label=com.docker.compose.project=modemdeck '*)
            for state_file in "$services_dir"/*; do
                [ -f "$state_file" ] || continue
                service=${state_file##*/}
                case " $* " in
                    *" label=com.docker.compose.service=$service "*) ;;
                    *' label=com.docker.compose.service='*) continue ;;
                esac
                container_for "$service"
            done
            exit 0
        esac
        if [ "${MODEMDECK_TEST_EXISTING_CLOUDFLARED:-false}" = true ]; then
            printf '%s\n' cloudflared-id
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
        case "${2:-}" in
            tag)
                source_id=$(image_id "$3") || exit 1
                printf '%s %s\n' "$4" "$source_id" >>"$image_state"
                exit 0
                ;;
            rm)
                awk -v ref="$image_name" '$1 != ref' "$image_state" >"$image_state.next"
                mv "$image_state.next" "$image_state"
                exit 0
                ;;
        esac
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
services=
previous_argument=
for argument in "$@"; do
    if [ "$previous_argument" = --hash ]; then
        hash_service=$argument
    elif [ -n "$action" ] && [ "$previous_argument" != --pull ]; then
        case "$argument" in
            -*) ;;
            *) services="${services} ${argument}" ;;
        esac
    fi
    if [ "$previous_argument" = --env-file ]; then
        env_file=$argument
    fi
    if [ "$previous_argument" = -f ]; then
        compose_files="${compose_files} ${argument}"
    fi
    case "$argument" in
        version|config|ps|build|run|up|down|rm|start|stop|logs)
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
            [ "$service" != "${MODEMDECK_TEST_FAIL_BUILD_AFTER:-}" ] || exit 1
        done
        exit 0
        ;;
    config)
        if [ -n "$hash_service" ]; then
            printf '%s %s\n' "$hash_service" "$(service_image "$hash_service")"
        elif [ -n "$services" ]; then
            # Canonical YAML; Compose also renders the services a selected
            # service depends on.
            printf '%s\n' 'name: modemdeck' 'services:'
            for service in api hardware modemdeck cloudflared updater; do
                printf '  %s:\n    image: %s\n    networks:\n      default: null\n' \
                    "$service" "$(service_image "$service")"
            done
            printf '%s\n' 'networks:' '  default:' '    name: modemdeck_default'
        fi
        ;;
    ps)
        for state_file in "$services_dir"/*; do
            [ -f "$state_file" ] || continue
            service=${state_file##*/}
            if [ -n "$services" ]; then
                case "$services " in *" $service "*) ;; *) continue ;; esac
            fi
            case " $* " in *' --all '*) ;; *) [ "$(cat "$state_file")" = true ] || continue ;; esac
            container_for "$service"
        done
        ;;
    rm|start|stop)
        for service in $services; do
            if [ "$service" = cloudflared ]; then
                case "$compose_files" in *docker-compose.cloudflare.yml*) ;; *) exit 1 ;; esac
            fi
            if [ "$action" = start ] && [ "$service" = api ]; then
                [ -f "${services_dir}/hardware" ] || exit 1
                printf '%s\n' true >"${services_dir}/hardware"
            fi
            case "$action" in
                rm) rm -f -- "${services_dir}/${service}" ;;
                start) printf '%s\n' true >"${services_dir}/${service}" ;;
                stop) printf '%s\n' false >"${services_dir}/${service}" ;;
            esac
        done
        ;;
    up)
        # Record which Compose environment the running containers use, and
        # the image ID each created container runs.
        printf '%s\n' "$env_file" >"${MODEMDECK_TEST_DOCKER_UP_MARKER}"
        case " $* " in *' --remove-orphans '*) COMPOSE_REMOVE_ORPHANS=true ;; esac
        if [ "${COMPOSE_REMOVE_ORPHANS:-false}" = true ]; then
            for state_file in "$services_dir"/*; do
                [ -f "$state_file" ] || continue
                case "${state_file##*/}" in
                    hardware|api|modemdeck|updater) continue ;;
                    cloudflared)
                        case "$compose_files" in *docker-compose.cloudflare.yml*) continue ;; esac
                        ;;
                esac
                rm "$state_file"
            done
        fi
        if [ -z "$services" ]; then
            services='hardware api modemdeck'
            case "$compose_files" in
                *docker-compose.cloudflare.yml*) services="${services} cloudflared" ;;
            esac
            [ "${COMPOSE_PROFILES:-}" != ota ] || services="${services} updater"
        fi
        for service in $services; do
            case " $* " in *' --no-start '*) running=false ;; *) running=true ;; esac
            ref=$(service_image "$service")
            created_image=$(image_id "$ref")
            case " $* " in
                *' --pull never '*)
                    if [ "${MODEMDECK_TEST_CORRUPT_ROLLBACK:-}" = true ]; then
                        case "$service" in
                            hardware) created_image=sha256:wrong ;;
                            modemdeck) running=true ;;
                        esac
                    fi
                    ;;
            esac
            printf '%s\n' "$running" >"${services_dir}/${service}"
            printf '%s %s %s\n' "$(container_for "$service")" \
                "$created_image" "$ref" >>"$container_state"
        done
        ;;
    down)
        rm -f -- "${MODEMDECK_TEST_DOCKER_UP_MARKER}" "$services_dir"/*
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
        MODEMDECK_TEST_DOCKER_UP_MARKER="${test_root}/docker-up" \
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
    for id in app-id web-id hardware-id updater-id; do
        [ "$(common_env docker inspect --format '{{.State.Running}}' "$id")" = true ] ||
            fail "$id is not running"
        common_env docker inspect --format '{{.Image}}' "$id" || return 1
    done
}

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
            fail "update lost the running extra service"
        [ "$(awk -v id="$metrics_id" '$1 == id { n++ } END { print n+0 }' "${test_root}/containers")" = 1 ] ||
            fail "update recreated the extra service"
    }
    printf '%s\n' 'eyJhbGciOiJIUzI1NiJ9X19tb2RlbWRlY2tfZGVwbG95bWVudF90ZXN0X3Rva2VuX19sb25nX2Vub3VnaF9mb3JfdmFsaWRhdGlvbg' \
        >"${test_root}/token"
    for plan in selective rebuild; do
        common_env "${fixture}/install.sh" --git --cloudflare-token-file "${test_root}/token" \
            >"${test_root}/enable.log" 2>&1 || fail "could not enable the connector"
        assert_metrics_retained
        grep -qx true "${test_root}/services/cloudflared" || fail "fixture connector is missing"
        cp "${fixture}/.env" "${test_root}/enabled.env"
        set -- --git --disable-cloudflare
        [ "$plan" = selective ] || set -- "$@" --rebuild-all
        if common_env COMPOSE_REMOVE_ORPHANS=true MODEMDECK_TEST_DOCKER_HEALTH=fail-new \
            MODEMDECK_TEST_UNHEALTHY_ID=web-id MODEMDECK_TEST_PREVIOUS_ENV="${test_root}/enabled.env" \
            "${fixture}/install.sh" "$@" >"${test_root}/failed-disable.log" 2>&1
        then
            fail "expected $plan update to fail at Web health check"
        fi
        grep -Fq 'modemdeck did not become healthy' "${test_root}/failed-disable.log" ||
            fail "$plan update did not reach the Web health check"
        assert_metrics_retained
        grep -qx true "${test_root}/services/cloudflared" || fail "$plan rollback lost the connector"
        grep -Fq 'replaced services were restored' "${test_root}/failed-disable.log" ||
            fail "$plan rollback could not confirm recovery"
        common_env COMPOSE_REMOVE_ORPHANS=true "${fixture}/install.sh" "$@" \
            >"${test_root}/disable.log" 2>&1 || fail "$plan update could not disable the connector"
        assert_metrics_retained
        [ ! -e "${test_root}/services/cloudflared" ] || fail "$plan update kept the disabled connector"
    done
    printf '%s\n' 'extra-service: selective updates and rebuilds preserved the running sidecar on success and rollback'
    exit 0
fi

if [ "${1:-}" = --late-rollback ]; then
    common_env "${fixture}/install.sh" --git --version old >"${test_root}/install.log" 2>&1
    printf '%s\n' '# operator comment' >>"${fixture}/.env"
    cp "${fixture}/.env" "${test_root}/original.env"
    rm "${test_root}/services/api"
    printf '%s\n' false >"${test_root}/services/modemdeck"
    old_hardware=$(common_env docker inspect --format '{{.Image}}' hardware-id)
    old_web=$(common_env docker inspect --format '{{.Image}}' web-id)
    for corrupt in false true; do
        if common_env MODEMDECK_TEST_FAIL_COMMIT_ENV="${fixture}/.env" \
            MODEMDECK_INSTALL_STATE_DIR="${test_root}/new-state" \
            MODEMDECK_TEST_CORRUPT_ROLLBACK="$corrupt" \
            "${fixture}/install.sh" --git --rebuild-all --version next >"${test_root}/late.log" 2>&1
        then
            fail "installer accepted the failed host state write"
        fi
        grep -qx 'MODEMDECK_HARDWARE_VERSION=next' "${test_root}/late.log" ||
            fail "host state write did not fail after the environment was replaced"
        cmp -s "${test_root}/original.env" "${fixture}/.env" || fail "late failure left the new .env"
        [ ! -e "${test_root}/services/api" ] || fail "late rollback left the newly created API"
        if [ "$corrupt" = false ]; then
            [ "$(common_env docker inspect --format '{{.Image}}' hardware-id)" = "$old_hardware" ] ||
                fail "late rollback left Hardware on the wrong image"
            [ "$(common_env docker inspect --format '{{.Image}}' web-id)" = "$old_web" ] ||
                fail "late rollback left Web on the wrong image"
            grep -qx true "${test_root}/services/hardware" || fail "late rollback left Hardware stopped"
            grep -qx false "${test_root}/services/modemdeck" || fail "late rollback started Web"
            grep -Fq 'replaced services were restored' "${test_root}/late.log" ||
                fail "installer did not confirm successful rollback"
        else
            grep -Fq 'ROLLBACK FAILED' "${test_root}/late.log" || fail "undetected rollback mismatch"
            for service in hardware modemdeck; do
                grep -Eq "^[-+]$service " "${test_root}/late.log" ||
                    fail "rollback mismatch did not identify $service"
            done
            if grep -Fq 'replaced services were restored' "${test_root}/late.log"; then
                fail "installer claimed recovery with mismatched services"
            fi
        fi
    done
    printf '%s\n' 'late-rollback: restored the installed environment and verified actual images and run states'
    exit 0
fi

if [ "${1:-}" = --prepare-data ]; then
    mkdir -p "${test_root}/systemctl"
    common_env "${fixture}/install.sh" --git --version original >"${test_root}/install.log" 2>&1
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
        if [ "$hardware_state" = stopped ]; then
            grep -qx false "${test_root}/services/hardware" || fail "data preparation started Hardware"
        else
            [ ! -e "${test_root}/services/hardware" ] || fail "data preparation created Hardware"
        fi
    done
    ln -s "${test_root}/outside" "${test_root}/data/escape"
    for exits_on_start in '' app-id; do
        if common_env MODEMDECK_TEST_EXIT_ON_START="$exits_on_start" \
            "${fixture}/install.sh" --git --rebuild-all --version next >"${test_root}/prepare.log" 2>&1
        then
            fail "installer accepted a symlink in application data"
        fi
        grep -Fq 'application data must not contain symbolic links' "${test_root}/prepare.log" ||
            fail "repair did not reach the injected data preparation failure"
        if [ -z "$exits_on_start" ]; then
            grep -qx true "${test_root}/services/api" || fail "exit handler left API stopped"
        else
            grep -Fq 'ROLLBACK FAILED' "${test_root}/prepare.log" ||
                fail "exit handler did not report that the previous API exited after startup"
        fi
        [ ! -e "${test_root}/services/hardware" ] || fail "exit handler created Hardware"
    done
    printf '%s\n' 'prepare-data: preserved API and Hardware states and detected an unsuccessful restart'
    exit 0
fi

if [ "${1:-}" = --release-digests ] || [ "${1:-}" = --release-to-git ] ||
    [ "${1:-}" = --release-rollback ] ||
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
    if [ "$1" = --release-rollback ]; then
        cp "${fixture}/.env" "${test_root}/old.env"
        running_images >"${test_root}/old.images"
        version_file="${test_root}/updater-state/installed-version"
        for original in present absent; do
            if [ "$original" = present ]; then
                # The updater also accepts CRLF. Rollback must preserve the bytes.
                printf 'v1.9.3\r\n' >"$version_file"
                cp "$version_file" "${test_root}/old.version"
            else
                rm "$version_file"
            fi
            if common_env MODEMDECK_TEST_DIGEST_OFFSET=4 \
                MODEMDECK_TEST_FAIL_COMMIT_ENV="${fixture}/.env" \
                MODEMDECK_INSTALL_STATE_DIR="${test_root}/new-state" \
                "${fixture}/install.sh" --version v1.9.4 >"${test_root}/late.log" 2>&1
            then
                fail "Release installation accepted the failed host state write"
            fi
            grep -qx 'MODEMDECK_HARDWARE_VERSION=v1.9.4' "${test_root}/late.log" ||
                fail "Release installation did not reach the host state write"
            running_images >"${test_root}/after.images"
            cmp "${test_root}/old.images" "${test_root}/after.images" || fail "Release rollback left new images"
            cmp "${test_root}/old.env" "${fixture}/.env" || fail "Release rollback left the new .env"
            if [ "$original" = present ]; then
                cmp "${test_root}/old.version" "$version_file" || fail "Release rollback changed installed-version"
            else
                [ ! -e "$version_file" ] || fail "Release rollback created installed-version"
            fi
            grep -Fq 'replaced services were restored' "${test_root}/late.log" ||
                fail "installer did not confirm Release rollback"
        done
        printf '%s\n' 'release-rollback: restored four images, .env and the original installed-version state'
        exit 0
    fi
    if [ "$1" = --release-to-git ]; then
        # A digest pull does not create a version tag. Both Git invocations
        # leave the running Release updater in its disabled Compose profile.
        assert_release_pulls
        MODEMDECK_TEST_MISSING_IMAGE=ghcr.io/human-agent65535/modemdeck-updater:v1.9.3
        export MODEMDECK_TEST_MISSING_IMAGE
        updater_before=$(awk '$1 == "updater-id"' "${test_root}/containers")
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
        [ "$(awk '$1 == "updater-id"' "${test_root}/containers")" = "$updater_before" ] ||
            fail "a Git installation recreated the Release updater"
        if [ "${2:-}" = legacy ]; then
            # Older Git installs cleared both fields while retaining the Release container.
            sed -e 's/^MODEMDECK_UPDATER_IMAGE_REF=.*/MODEMDECK_UPDATER_IMAGE_REF=/' \
                -e 's/^MODEMDECK_UPDATER_SELF_IMAGE=.*/MODEMDECK_UPDATER_SELF_IMAGE=/' \
                "${fixture}/.env" >"${test_root}/git.env"
            cp "${test_root}/git.env" "${fixture}/.env"
            # A recovered reference still has to resolve to the container's image ID.
            cp "${test_root}/images" "${test_root}/valid.images"
            printf '%s %s\n' "${old_updater_ref#*@}" sha256:wrong >>"${test_root}/images"
            : >"${test_root}/commands.log"
            if common_env MODEMDECK_TEST_DIGEST_OFFSET=4 "${fixture}/install.sh" --version v1.9.4 \
                >"${test_root}/mismatch.log" 2>&1
            then
                fail "switch accepted a digest resolving to a different Updater image ID"
            fi
            grep -Fq "$old_updater_ref does not resolve to container image" "${test_root}/mismatch.log" ||
                fail "switch did not check the recovered digest against the Updater image ID"
            if grep -Eq '^docker\|(start |stop |compose .* (up|start|stop|rm|down) )' "${test_root}/commands.log"; then
                fail "switch modified containers before verifying the recovered digest"
            fi
            mv "${test_root}/valid.images" "${test_root}/images"
        else
            grep -Fxq "MODEMDECK_UPDATER_IMAGE_REF=$old_updater_ref" "${fixture}/.env" ||
                fail "Git installation discarded the retained Updater digest"
            cp "${fixture}/.env" "${test_root}/git.env"
        fi
        running_images >"${test_root}/git.images"
        if common_env MODEMDECK_TEST_DIGEST_OFFSET=4 \
            MODEMDECK_INSTALL_STATE_DIR="${test_root}/new-state" \
            MODEMDECK_TEST_FAIL_COMMIT_ENV="${fixture}/.env" \
            "${fixture}/install.sh" --version v1.9.4 >"${test_root}/switch-failed.log" 2>&1
        then
            fail "expected switch back to Release to fail at the host state write"
        fi
        grep -qx 'MODEMDECK_HARDWARE_VERSION=v1.9.4' "${test_root}/switch-failed.log" || {
            cat "${test_root}/switch-failed.log" >&2
            fail "switch back to Release did not reach the host state write"
        }
        running_images >"${test_root}/after.images"
        cmp "${test_root}/git.images" "${test_root}/after.images" || fail "rollback lost the Git deployment"
        cmp "${test_root}/git.env" "${fixture}/.env" || fail "rollback changed the installed Git environment"
        grep -Fq 'replaced services were restored' "${test_root}/switch-failed.log" ||
            fail "installer did not confirm recovery of the Git deployment"
        common_env MODEMDECK_TEST_DIGEST_OFFSET=4 \
            "${fixture}/install.sh" --version v1.9.4 >"${test_root}/switch-ok.log" 2>&1 || {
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
        printf 'release-to-git (%s): switched back to Release and restored all four images on failure\n' "${2:-pinned}"
        exit 0
    fi

    # Repair a partial deployment. Hardware/API remain healthy, Web was
    # stopped, and the missing updater fails its health check after creation.
    printf '%s\n' false >"${test_root}/services/modemdeck"
    rm -- "${test_root}/services/updater"
    mv "${fixture}/.env" "${test_root}/before-repair.env"
    printf '%s\n' pending >"${test_root}/state/install/host-services.rollback"
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail MODEMDECK_TEST_UNHEALTHY_ID=updater-id \
        "${fixture}/install.sh" --mode simple --version v1.9.3 >"${test_root}/missing-env.log" 2>&1
    then
        fail "repair accepted a missing previous Compose environment"
    fi
    grep -qx false "${test_root}/services/modemdeck" ||
        fail "repair started the stopped Web service without a previous Compose environment"
    if grep -Eq '^docker\|compose .* (up|start|stop|rm|down|build)( |$)' "${test_root}/commands.log"; then
        fail "repair modified the deployment before checking the previous environment"
    fi
    grep -Fq 'previous Compose environment' "${test_root}/missing-env.log" ||
        fail "missing previous Compose environment was not reported"
    grep -qx pending "${test_root}/state/install/host-services.rollback" ||
        fail "preflight discarded a previous installation's recovery state"
    rm "${test_root}/state/install/host-services.rollback"
    cp "${test_root}/before-repair.env" "${fixture}/.env"
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail \
        MODEMDECK_TEST_UNHEALTHY_ID=updater-id \
        "${fixture}/install.sh" --mode simple --version v1.9.3 \
        >"${test_root}/failed-repair.log" 2>&1
    then
        fail "partial deployment unexpectedly repaired the unhealthy updater"
    fi
    grep -Fq 'updater did not become healthy' "${test_root}/failed-repair.log" ||
        fail "partial repair did not reach the new updater's health check"
    for service in hardware api; do
        grep -qx true "${test_root}/services/${service}" ||
            fail "failed repair took down the running $service"
    done
    grep -qx false "${test_root}/services/modemdeck" ||
        fail "failed repair did not preserve the previously stopped Web service"
    [ ! -e "${test_root}/services/updater" ] ||
        fail "failed repair left the new updater behind"
    cmp -s "${fixture}/.env" "${test_root}/before-repair.env" ||
        fail "failed repair changed the installed environment"

    # Even a stopped updater from the release profile makes --git --rebuild-all
    # a repair of an existing project.
    rm -- "${test_root}/services/hardware" "${test_root}/services/api" \
        "${test_root}/services/modemdeck"
    printf '%s\n' false >"${test_root}/services/updater"
    if common_env MODEMDECK_TEST_DOCKER_HEALTH=fail \
        "${fixture}/install.sh" --git --rebuild-all --mode simple --version repair \
        >"${test_root}/stopped-project.log" 2>&1
    then
        fail "stopped project unexpectedly repaired unhealthy Hardware"
    fi
    grep -Fq 'hardware did not become healthy' "${test_root}/stopped-project.log" ||
        fail "stopped project did not reach Hardware's health check"
    grep -qx false "${test_root}/services/updater" ||
        fail "failed repair removed or started the pre-existing updater"
    for service in hardware api modemdeck; do
        [ ! -e "${test_root}/services/${service}" ] ||
            fail "failed rebuild left the new $service container behind"
    done
    # Start a Git deployment, then leave Hardware running, Web stopped and API
    # missing. A rebuild moves the original tags and creates the missing API.
    rm "${test_root}/services/updater" "${fixture}/.env"
    common_env "${fixture}/install.sh" --git --mode simple --version repair \
        >"${test_root}/git-install.log" 2>&1
    rm "${test_root}/services/api"
    printf '%s\n' false >"${test_root}/services/modemdeck"
    before_hardware=$(common_env docker inspect --format '{{.Image}}' hardware-id)
    before_web=$(common_env docker inspect --format '{{.Image}}' web-id)
    cp "${fixture}/.env" "${test_root}/before-rebuild.env"
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_HEALTHY_HARDWARE_IMAGE="$before_hardware" \
        "${fixture}/install.sh" --git --rebuild-all --mode simple --version repair \
        >"${test_root}/same-tag-repair.log" 2>&1
    then
        fail "same-tag rebuild accepted unhealthy Hardware"
    fi
    grep -Fq 'hardware did not become healthy' "${test_root}/same-tag-repair.log" ||
        fail "same-tag rebuild did not reach Hardware's health check"
    [ "$(common_env docker inspect --format '{{.Image}}' hardware-id)" = "$before_hardware" ] ||
        fail "same-tag rollback did not restore the healthy Hardware image"
    grep -qx true "${test_root}/services/hardware" ||
        fail "same-tag rollback left Hardware stopped"
    [ "$(common_env docker inspect --format '{{.Image}}' web-id)" = "$before_web" ] ||
        fail "same-tag rollback did not restore the Web image"
    grep -qx false "${test_root}/services/modemdeck" ||
        fail "same-tag rollback started the previously stopped Web"
    [ ! -e "${test_root}/services/api" ] || fail "same-tag rollback left the new API"
    grep -Fq 'replaced services were restored' "${test_root}/same-tag-repair.log" ||
        fail "same-tag rollback did not verify the restored services"
    cmp -s "${test_root}/before-rebuild.env" "${fixture}/.env" ||
        fail "same-tag rollback changed the installed environment"

    # A build can move tags and fail before Compose replaces any container.
    : >"${test_root}/commands.log"
    if common_env MODEMDECK_TEST_FAIL_BUILD_AFTER=hardware MODEMDECK_WEB_IMAGE=new-web \
        "${fixture}/install.sh" --git --rebuild-all --mode simple --version repair \
        >"${test_root}/partial-build.log" 2>&1
    then
        fail "installer accepted a failed same-tag build"
    fi
    grep -Eq '^docker\|compose .* build hardware api modemdeck$' "${test_root}/commands.log" ||
        fail "build failure fixture did not reach the rebuild"
    if grep -Eq '^docker\|compose .* (up|start|stop|rm|down)( |$)' "${test_root}/commands.log"; then
        fail "build failure touched the original containers"
    fi
    [ "$(common_env docker image inspect --format '{{.Id}}' modemdeck-hardware:repair)" = "$before_hardware" ] ||
        fail "partial build left the installed Hardware tag on the new image"
    if grep -q '^modemdeck-installer-rollback:' "${test_root}/images"; then
        fail "rollback left temporary image tags after recovery"
    fi

    # Drift on any original service must be detected before build or up.
    printf '%s %s\n' modemdeck-web:repair sha256:unrelated >>"${test_root}/images"
    : >"${test_root}/commands.log"
    if common_env "${fixture}/install.sh" --git --rebuild-all --mode simple --version repair \
        >"${test_root}/stale-image.log" 2>&1
    then
        fail "rebuild accepted a drifted tag for the stopped Web service"
    fi
    grep -Fq 'cannot restore modemdeck: previous Compose image modemdeck-web:repair' "${test_root}/stale-image.log" ||
        fail "drifted Web image error did not identify the service"
    if grep -Eq '^docker\|compose .* (up|start|stop|rm|down|build)( |$)' "${test_root}/commands.log"; then
        fail "rebuild modified the deployment before detecting the drifted tag"
    fi
    printf '%s\n' 'partial-repair: verified preflight and rollback of images and service states'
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
rm -f -- "${test_root}/docker-up"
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

# A repeated install must keep the same database, TLS, and secret contents.
common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_HOST_DBUS_SOCKET=/var/run/docker.sock \
    "${fixture}/install.sh" \
        --git \
        --mode advanced \
        --assignment-file "${test_root}/assignments.json" \
        --allow-dirty \
        >"${test_root}/advanced-repeat-output.log" 2>&1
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

# A failed selective update puts the replaced container back on the previous
# Compose environment, which stays installed unchanged.
cp "${test_root}/media-bindings.json" "${test_root}/media-bindings.before"
cp "${fixture}/.env" "${test_root}/before-failed-update.env"
printf '\n' >>"${test_root}/media-bindings.json"
: >"${test_root}/commands.log"
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=fail-new \
    MODEMDECK_TEST_PREVIOUS_ENV="${test_root}/before-failed-update.env" \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version selective-v2 \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/failed-update-output.log" 2>&1
then
    fail "failed Hardware update was reported as successful"
fi
grep -E -- ' --env-file [^ ]+/previous\.env ' "${test_root}/commands.log" |
    grep -Eq ' up --pull never --detach --no-build --no-deps --force-recreate hardware$' ||
    fail "failed Hardware update did not recreate Hardware on the previous environment"
if grep -Eq '^docker\|compose .* up .* (api|modemdeck)( |$)' "${test_root}/commands.log"; then
    fail "failed Hardware update rolled back a service it did not replace"
fi
grep -Fq 'restoring replaced services (hardware) with the previous Compose environment' \
    "${test_root}/failed-update-output.log" ||
    fail "failed update did not report the rollback"
grep -Fq 'replaced services were restored' "${test_root}/failed-update-output.log" ||
    fail "successful rollback was not reported"
if grep -Fq 'retaining the existing deployment' "${test_root}/failed-update-output.log"; then
    fail "failed update claimed the replaced deployment was retained"
fi
cmp -s "${fixture}/.env" "${test_root}/before-failed-update.env" ||
    fail "failed update changed the installed Compose environment"

# The first upgrade to a release with a Quick Start setup code starts from a
# .env that has no MODEMDECK_SETUP_CODE_FILE. Rolling back on that unchanged
# .env must still load the Compose project.
grep -v '^MODEMDECK_SETUP_CODE_FILE=' "${test_root}/before-failed-update.env" \
    >"${fixture}/.env"
cp "${fixture}/.env" "${test_root}/before-setup-code.env"
printf '\n' >>"${test_root}/media-bindings.json"
: >"${test_root}/commands.log"
if common_env env -u MODEMDECK_SETUP_CODE_FILE \
    MODEMDECK_TEST_DOCKER_HEALTH=fail-new \
    MODEMDECK_TEST_PREVIOUS_ENV="${test_root}/before-setup-code.env" \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version selective-v2 \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/old-env-failed-update-output.log" 2>&1
then
    fail "failed Hardware update from an old .env was reported as successful"
fi
grep -E -- ' --env-file [^ ]+/previous\.env ' "${test_root}/commands.log" |
    grep -Eq ' up --pull never --detach --no-build --no-deps --force-recreate hardware$' ||
    fail "failed update from an old .env did not recreate Hardware on it"
grep -Fq 'replaced services were restored' \
    "${test_root}/old-env-failed-update-output.log" ||
    fail "rollback on a .env without the setup code file did not succeed"
if grep -Fq 'ROLLBACK FAILED' "${test_root}/old-env-failed-update-output.log"; then
    fail "rollback on a .env without the setup code file failed"
fi
cmp -s "${fixture}/.env" "${test_root}/before-setup-code.env" ||
    fail "failed update changed the old Compose environment"
cp "${test_root}/before-failed-update.env" "${fixture}/.env"

# A rollback that cannot restore a healthy service is an explicit error.
: >"${test_root}/commands.log"
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=fail \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version selective-v2 \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/failed-rollback-output.log" 2>&1
then
    fail "failed Hardware update with a failed rollback was reported as successful"
fi
grep -Fq 'rollback: hardware did not become healthy on the previous configuration' \
    "${test_root}/failed-rollback-output.log" ||
    fail "failed rollback did not name the unhealthy service"
grep -Fq 'ROLLBACK FAILED: could not confirm recovery' \
    "${test_root}/failed-rollback-output.log" ||
    fail "failed rollback was not reported as an error"
cp "${test_root}/media-bindings.before" "${test_root}/media-bindings.json"

# A --git rebuild under the tag the previous .env already uses replaces the
# previous image. Rollback must recover the ID and the installed tag.
printf '%s\n' '# same-tag rebuild' >>"${fixture}/hardware/Dockerfile"
git -C "$fixture" \
    -c user.name=ModemDeck \
    -c user.email=modemdeck@example.invalid \
    commit --quiet -am 'change Hardware input'
same_tag=$(sed -n 's/^MODEMDECK_HARDWARE_VERSION=//p' "${fixture}/.env")
[ -n "$same_tag" ] || fail "fixture has no installed Hardware version"
cp "${fixture}/.env" "${test_root}/before-same-tag.env"
same_tag_id=$(common_env docker inspect --format '{{.Image}}' hardware-id)
: >"${test_root}/commands.log"
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=fail-new \
    MODEMDECK_TEST_PREVIOUS_ENV="${test_root}/before-same-tag.env" \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version "$same_tag" \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/same-tag-output.log" 2>&1
then
    fail "failed same-tag Hardware rebuild was reported as successful"
fi
grep -Eq '^docker\|compose .* build hardware( |$)' "${test_root}/commands.log" ||
    fail "same-tag case did not rebuild Hardware"
[ "$(common_env docker inspect --format '{{.Image}}' hardware-id)" = "$same_tag_id" ] ||
    fail "same-tag rollback did not restore the previous Hardware image"
[ "$(common_env docker image inspect --format '{{.Id}}' "modemdeck-hardware:${same_tag}")" = "$same_tag_id" ] ||
    fail "same-tag rollback did not restore the installed Hardware tag"
grep -Fq 'replaced services were restored' "${test_root}/same-tag-output.log" ||
    fail "same-tag rollback did not verify the restored Hardware"
cmp -s "${fixture}/.env" "${test_root}/before-same-tag.env" ||
    fail "failed same-tag update changed the installed Compose environment"
git -C "$fixture" reset --quiet --hard HEAD~1

# A Release install pins Hardware by digest. A later --git rebuild under the
# same version tag leaves that digest-addressed image in place, so the
# rollback restores Hardware onto it.
printf '%s\n' '# same-tag rebuild after a Release install' \
    >>"${fixture}/hardware/Dockerfile"
git -C "$fixture" \
    -c user.name=ModemDeck \
    -c user.email=modemdeck@example.invalid \
    commit --quiet -am 'change Hardware input after a Release install'
release_hardware_ref="modemdeck-hardware@sha256:$(printf '%064d' 7)"
grep -v '^MODEMDECK_HARDWARE_IMAGE_REF=' "${test_root}/before-same-tag.env" \
    >"${fixture}/.env"
printf 'MODEMDECK_HARDWARE_IMAGE_REF=%s\n' "$release_hardware_ref" \
    >>"${fixture}/.env"
cp "${fixture}/.env" "${test_root}/before-digest.env"
printf '%s sha256:release-hardware\n' "${release_hardware_ref#*@}" \
    >>"${test_root}/images"
printf '%s\n' 'hardware-id sha256:release-hardware' >>"${test_root}/containers"
: >"${test_root}/commands.log"
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=fail-new \
    MODEMDECK_TEST_PREVIOUS_ENV="${test_root}/before-digest.env" \
    "${fixture}/install.sh" \
        --git \
        --mode simple \
        --version "$same_tag" \
        --media-bindings-file "${test_root}/media-bindings.json" \
        >"${test_root}/digest-output.log" 2>&1
then
    fail "failed same-tag Hardware rebuild after a Release install was reported as successful"
fi
grep -Eq '^docker\|compose .* build hardware( |$)' "${test_root}/commands.log" ||
    fail "digest case did not rebuild Hardware"
grep -E -- ' --env-file [^ ]+/previous\.env ' "${test_root}/commands.log" |
    grep -Eq ' up --pull never --detach --no-build --no-deps --force-recreate hardware$' ||
    fail "rollback did not restore Hardware onto its digest-pinned image"
if grep -Fq 'cannot be restored' "${test_root}/digest-output.log" ||
    grep -Fq 'ROLLBACK FAILED' "${test_root}/digest-output.log"
then
    fail "rollback treated a digest-pinned Hardware image as overwritten"
fi
grep -Fq 'replaced services were restored' "${test_root}/digest-output.log" ||
    fail "rollback onto the digest-pinned Hardware image was not reported"
awk '$1 == "hardware-id" { image = $2 } END { print image }' \
    "${test_root}/containers" | grep -qx 'sha256:release-hardware' ||
    fail "restored Hardware does not run its previous digest-pinned image"
cmp -s "${fixture}/.env" "${test_root}/before-digest.env" ||
    fail "failed digest-pinned update changed the installed Compose environment"
cp "${test_root}/before-same-tag.env" "${fixture}/.env"
git -C "$fixture" reset --quiet --hard HEAD~1

# If Hardware and its retained image are both missing, rebuild it using the
# requested version. There is no previous Hardware container to restore.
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
grep -Fq 'Update plan:   rebuild and recreate every container' \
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

if grep -q '^modemdeck-installer-rollback:' "${test_root}/images"; then
    fail "successful rebuild left temporary image tags"
fi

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

# Without --git, the installer pulls the published release and pins every
# ModemDeck image to the digest returned by the registry. The updater is part
# of this release deployment; source builds remain opt-in above.
printf '%s\n' '1.9.3' >"${fixture}/VERSION"
cp "${fixture}/.env" "${test_root}/before-required-updater.env"
: >"${test_root}/commands.log"
if common_env \
    MODEMDECK_TEST_DOCKER_HEALTH=healthy \
    MODEMDECK_TEST_PULL_FAILURE="ghcr.io/human-agent65535/modemdeck-updater@sha256:$(printf '%064d' 4)" \
    "${fixture}/install.sh" \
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

printf '%s\n' "install-behavior-test: ok"
