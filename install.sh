#!/bin/sh

set -eu
umask 077

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$script_dir
env_file="${repo_dir}/.env"
compose_file="${repo_dir}/docker-compose.yml"
advanced_compose_file="${repo_dir}/docker-compose.advanced.yml"
cloudflare_compose_file="${repo_dir}/docker-compose.cloudflare.yml"
ota_compose_file="${repo_dir}/docker-compose.ota.yml"
# The updater reads the same Release assets (internal/ota/manifest.go).
release_manifest_url_template=https://github.com/human-agent65535/ModemDeck/releases/download/%s/release-manifest.json
assignment_example="${repo_dir}/deploy/advanced-assignment.example.json"

mode_arg=
assignment_arg=
bind_address_arg=
port_arg=
tls_hosts_arg=
media_bindings_arg=
version_arg=
cloudflare_token_arg=
cloudflare_hostname_arg=
disable_cloudflare=false
rebuild_all=false
allow_dirty=false
check_only=false
git_deployment=false
cloudflare_enabled=false

work_dir=
env_work=
env_write_started=false
version_write_started=false
transaction_state=
rollback_state_file=
compose_ready=false
compose_started=false
api_quiesced=false
services_changed=false
baseline_created=false
installation_complete=false
legacy_cloudflared_id=
previous_container_ids=
previous_running_services=
previous_updater_digest=
replaced_services=
created_services=

usage() {
    cat <<'EOF'
Usage: sudo ./install.sh [options]

Pull and run the published ModemDeck containers, plus an optional Cloudflare
Tunnel connector and the lightweight updater. No Go, Node.js,
ModemManager, D-Bus, NetworkManager, or Polkit build packages are installed on
the host.

Modes:
  simple    Default for a new installation. Stop, disable, and mask the host
            ModemManager and legacy modemdeck-agent services, then let the
            hardware container discover all modems.
  advanced  Manage only explicitly assigned devices. Host services, udev,
            Polkit, and firewall rules remain entirely operator-managed; any
            ownership conflict fails closed.

Options:
  --mode MODE             simple or advanced
  --assignment-file FILE  Required in advanced mode; never copied into Git
  --bind-address ADDRESS  Host address for the HTTPS Web UI (default: 127.0.0.1)
  --port PORT             HTTPS Web UI port (default: 7577)
  --tls-hosts LIST        Comma-separated certificate DNS names and IPs
  --media-bindings-file FILE
                          Optional explicit modem audio bindings JSON
  --cloudflare-token-file FILE
                          Enable cloudflared using a remotely-managed Tunnel
                          token read from FILE
  --disable-cloudflare    Disable the installed Tunnel connector and iOS pairing
  --version TAG           Published vX.Y.Z tag, required to install a release
                          older than the installed one; with --git, local
                          image tag
  --git                   Build from this Git checkout instead of pulling the
                          published release images; automatic apply is disabled
  --rebuild-all           Rebuild every image and force-recreate every container;
                          this interrupts ModemManager and attached modems
  --allow-dirty           Allow deployment from a modified Git checkout
  --check                 Read-only validation; build or change nothing
  -h, --help              Show this help

Nginx exposes three isolated listeners: HTTP port 7575 is the Tunnel API origin,
HTTP port 7576 is the Tunnel Web origin, and HTTPS port 7577 serves the local
Web UI. Users manage Cloudflare ingress rules themselves. Only HTTPS port 7577
is published to the host. The Go API listens only on port 8080 inside the
private Compose network. iOS pairing is available only while the configured
public API route is connected. The installer preserves application data,
settings secrets, and the Tunnel token. On a first installation, open the local
HTTPS Web UI and complete Quick Start to create the administrator username and
password; Quick Start asks for the one-time setup code that the installer
writes to secrets/setup-code.
EOF
}

log() {
    printf '\n==> %s\n' "$*"
}

warn() {
    printf 'install.sh: warning: %s\n' "$*" >&2
}

fail() {
    printf 'install.sh: %s\n' "$*" >&2
    exit 1
}

# compose_with ENV_FILE SOURCE CLOUDFLARE MODE ARGS...
compose_with() {
    compose_env=$1
    compose_source=$2
    compose_cloudflare=$3
    compose_mode=$4
    shift 4
    if [ "$compose_source" = git ]; then
        unset COMPOSE_PROFILES
    else
        COMPOSE_PROFILES=ota
        export COMPOSE_PROFILES
    fi
    set -- -f "$ota_compose_file" "$@"
    if [ "$compose_cloudflare" = true ]; then
        set -- -f "$cloudflare_compose_file" "$@"
    fi
    if [ "$compose_mode" = advanced ]; then
        set -- -f "$advanced_compose_file" "$@"
    fi
    docker compose --project-directory "$repo_dir" --env-file "$compose_env" \
        -f "$compose_file" "$@"
}

compose() {
    compose_with "$env_work" "$deployment_source" "$cloudflare_enabled" "$mode" "$@"
}

# Render the deployment as it was before this invocation.
previous_compose() (
    # Compose gives the invoking shell precedence over --env-file. Use the
    # installed values when this invocation supplies new deployment settings.
    installed_keys=$(sed -n 's/^\(MODEMDECK_[A-Z0-9_]*\)=.*/\1/p' "$previous_env") || return 1
    for installed_key in $installed_keys; do
        unset "$installed_key"
    done
    if [ -n "$previous_updater_digest" ]; then
        export MODEMDECK_UPDATER_IMAGE_REF="$previous_updater_digest"
        export MODEMDECK_UPDATER_SELF_IMAGE="$previous_updater_digest"
    fi
    compose_with "$previous_env" "$previous_source" \
        "$installed_cloudflare_enabled" "$previous_mode" "$@"
)

# container_health_wait ID ATTEMPTS succeeds once the container is healthy and
# leaves its last status in health_status.
container_health_wait() {
    health_container=$1
    health_attempts=$2
    health_attempt=0
    health_status=starting
    while [ "$health_attempt" -lt "$health_attempts" ]; do
        health_status=$(docker inspect \
            --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
            "$health_container" 2>/dev/null || printf '%s' missing)
        case "$health_status" in
            healthy)
                return 0
                ;;
            exited|dead|missing|unhealthy)
                return 1
                ;;
        esac
        health_attempt=$((health_attempt + 1))
        sleep 2
    done
    return 1
}

service_was_running() {
    case " $previous_running_services " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

restart_quiesced_api() {
    docker start "$existing_api_id" >/dev/null &&
        [ "$(docker inspect --format '{{.State.Running}}' "$existing_api_id")" = true ]
}

image_has_id() {
    resolved_id=$(docker image inspect --format '{{.Id}}' "$1") && [ "$resolved_id" = "$2" ]
}

container_digest_ref() {
    created_ref=$(docker inspect --format '{{.Config.Image}}' "$1") || return 1
    case "$created_ref" in *@sha256:*) printf '%s\n' "$created_ref" ;; esac
}

# One row per project container. The first three fields must match after rollback.
container_inventory() {
    for inventory_id in $1; do
        docker inspect --format \
            '{{index .Config.Labels "com.docker.compose.service"}} {{.Image}} {{.State.Running}} {{.Id}} {{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.oneoff"}}' \
            "$inventory_id" || return 1
    done
}

verify_rollback_containers() {
    current_ids=$(docker ps --all --quiet --filter "label=com.docker.compose.project=$snapshot_project") || return 1
    container_inventory "$current_ids" >"${work_dir}/containers.after" || return 1
    for phase in before after; do
        cut -d ' ' -f 1-3 "${work_dir}/containers.$phase" >"${work_dir}/states" || return 1
        LC_ALL=C sort "${work_dir}/states" >"${work_dir}/states.$phase" || return 1
    done
    if ! diff -u "${work_dir}/states.before" "${work_dir}/states.after" >&2; then
        warn "ROLLBACK FAILED: project containers differ from the snapshot (service, image ID, running)"
        return 1
    fi
}

# Canonical Compose config also lists dependencies. Read this service's own
# image, then check the installed reference against the container snapshot.
snapshot_service_image() {
    [ -n "$2" ] || return 0
    [ -f "$previous_env" ] || fail "cannot restore $1: missing previous Compose environment $env_file"
    snapshot_id=$(docker inspect --format '{{.Image}}' "$2")
    if [ "$1" = updater ] && [ "$previous_source" = git ] &&
        [ -z "$(env_or_default MODEMDECK_UPDATER_IMAGE_REF "")" ]; then
        # Older Git installs kept the Release container but cleared its pin.
        # Use its creation reference for both the ID check below and rollback.
        previous_updater_digest=$(container_digest_ref "$2")
    fi
    previous_compose config "$1" >"${work_dir}/previous-config.yml" ||
        fail "cannot resolve $1 in the previous Compose environment"
    snapshot_ref=$(awk -v service="$1" '
        /^[^ ]/ { in_services = ($0 == "services:"); in_service = 0; next }
        in_services && /^  [^ ]/ { in_service = ($0 == "  " service ":"); next }
        in_service && /^    image: / {
            sub(/^    image: /, "")
            gsub(/^["\047]|["\047]$/, "")
            print
            exit
        }
    ' "${work_dir}/previous-config.yml")
    [ -n "$snapshot_ref" ] || fail "previous Compose environment has no image for $1"
    image_has_id "$snapshot_ref" "$snapshot_id" ||
        fail "cannot restore $1: previous Compose image $snapshot_ref does not resolve to container image $snapshot_id"
    printf '%s %s\n' "$snapshot_ref" "$snapshot_id" >"${work_dir}/previous-image.$1"
}

# A Git build can move an installed tag, even when more than one service
# names that image. Hold each tagged image by ID until the transaction ends.
hold_previous_images() {
    for snapshot in "${work_dir}"/previous-image.*; do
        [ -f "$snapshot" ] || continue
        read -r original_ref original_id <"$snapshot"
        case "$original_ref" in *@*) continue ;; esac
        [ "$original_ref" != "$original_id" ] || continue
        hold=modemdeck-installer-rollback:${work_dir##*/}-${snapshot##*.}
        if docker image inspect "$hold" >/dev/null 2>&1; then
            fail "rollback tag already exists: $hold"
        fi
        docker image tag "$original_id" "$hold" ||
            fail "cannot retain rollback image $original_id for $original_ref"
        printf '%s %s %s\n' "$original_ref" "$original_id" "$hold" >>"${work_dir}/held-images"
    done
}

finish_build_images() {
    while read -r original_ref original_id hold; do
        if [ "$finish_status" -ne 0 ] && [ "$installation_complete" != true ] &&
            ! image_has_id "$original_ref" "$original_id" &&
            ! docker image tag "$original_id" "$original_ref"
        then
            warn "ROLLBACK FAILED: cannot restore $original_ref to $original_id; retained $hold"
            continue
        fi
        docker image rm --no-prune "$hold" >/dev/null || warn "could not remove rollback tag $hold"
    done <"${work_dir}/held-images"
}

# Restore the installed configuration and each service's previous run state.
rollback_selective_update() {
    rollback_ok=true
    # Newly enabled services may have no definition in the old Compose model.
    for created_service in $created_services; do
        if created_ids=$(docker ps --all --quiet \
            --filter "label=com.docker.compose.project=$snapshot_project" \
            --filter "label=com.docker.compose.service=$created_service" \
            --filter 'label=com.docker.compose.oneoff=False'); then
            for created_id in $created_ids; do
                if docker stop "$created_id" >/dev/null; then
                    docker rm "$created_id" >/dev/null || rollback_ok=false
                else
                    rollback_ok=false
                fi
            done
        else
            rollback_ok=false
        fi
    done
    rollback_services=
    for rollback_service in $replaced_services; do
        read -r rollback_ref rollback_image <"${work_dir}/previous-image.${rollback_service}"
        if ! service_was_running "$rollback_service"; then
            previous_compose stop "$rollback_service" >/dev/null || rollback_ok=false
        fi
        if image_has_id "$rollback_ref" "$rollback_image"; then
            if service_was_running "$rollback_service"; then
                rollback_services="${rollback_services:+${rollback_services} }${rollback_service}"
            else
                previous_compose up --no-start --no-build --pull never --no-deps --force-recreate \
                    "$rollback_service" >/dev/null || rollback_ok=false
            fi
        else
            printf 'install.sh: rollback: %s cannot be restored: the image its previous configuration names is no longer the image it ran (this update rebuilt or removed it)\n' \
                "$rollback_service" >&2
            rollback_ok=false
        fi
    done
    if [ -n "$rollback_services" ]; then
        # shellcheck disable=SC2086
        if previous_compose up \
            --pull never \
            --detach \
            --no-build \
            --no-deps \
            --force-recreate \
            $rollback_services >/dev/null
        then
            for rollback_service in $rollback_services; do
                rollback_id=$(previous_compose ps -q "$rollback_service" 2>/dev/null || true)
                if [ -z "$rollback_id" ] ||
                    ! container_health_wait "$rollback_id" 60
                then
                    printf 'install.sh: rollback: %s did not become healthy on the previous configuration\n' \
                        "$rollback_service" >&2
                    rollback_ok=false
                fi
            done
        else
            rollback_ok=false
        fi
    fi
    verify_rollback_containers || rollback_ok=false
    [ "$rollback_ok" = true ]
}

restore_service_state() {
    restore_file=$1
    [ -f "$restore_file" ] || return 0
    restore_failed=0

    while IFS='|' read -r record unit present enabled_state was_active was_masked
    do
        [ "$record" = unit ] || continue
        [ "$present" = 1 ] || continue

        systemctl unmask "$unit" >/dev/null 2>&1 || restore_failed=1
        case "$enabled_state" in
            enabled)
                systemctl enable "$unit" >/dev/null 2>&1 || restore_failed=1
                ;;
            enabled-runtime)
                systemctl enable --runtime "$unit" >/dev/null 2>&1 ||
                    restore_failed=1
                ;;
            disabled|masked|masked-runtime)
                systemctl disable "$unit" >/dev/null 2>&1 || restore_failed=1
                ;;
            static|indirect|generated|transient|alias|linked|linked-runtime)
                ;;
            *)
                warn "unsupported saved enable state for $unit: $enabled_state"
                restore_failed=1
                ;;
        esac

        if [ "$was_active" = 1 ]; then
            systemctl start "$unit" >/dev/null 2>&1 || restore_failed=1
        else
            systemctl stop "$unit" >/dev/null 2>&1 || restore_failed=1
        fi

        if [ "$was_masked" = 1 ]; then
            case "$enabled_state" in
                masked-runtime)
                    systemctl mask --runtime "$unit" >/dev/null 2>&1 ||
                        restore_failed=1
                    ;;
                *)
                    systemctl mask "$unit" >/dev/null 2>&1 || restore_failed=1
                    ;;
            esac
        fi
    done <"$restore_file"
    systemctl daemon-reload >/dev/null 2>&1 || restore_failed=1
    [ "$restore_failed" -eq 0 ]
}

finish() {
    finish_status=$1
    trap - 0 HUP INT TERM

    if [ -n "$work_dir" ] && [ -f "${work_dir}/held-images" ]; then
        finish_build_images
    fi
    if [ "$finish_status" -ne 0 ] && [ "$installation_complete" != true ]; then
        files_restored=true
        if [ "$env_write_started" = true ]; then
            if [ -f "$previous_env" ]; then
                cp -p -- "$previous_env" "$env_file" && cmp -s "$previous_env" "$env_file" || files_restored=false
            else
                rm -f -- "$env_file" || files_restored=false
            fi
            [ "$files_restored" = true ] || warn "ROLLBACK FAILED: could not restore $env_file"
        fi
        if [ "$version_write_started" = true ]; then
            if [ -f "$previous_version" ]; then
                cp -p -- "$previous_version" "${updater_installed_version_file}.install" &&
                    mv -f -- "${updater_installed_version_file}.install" "$updater_installed_version_file"
            else
                rm -f -- "$updater_installed_version_file"
            fi || {
                files_restored=false
                warn "ROLLBACK FAILED: could not restore $updater_installed_version_file"
            }
        fi
        if [ "$api_quiesced" = true ] && [ "$compose_ready" = true ]; then
            warn "data preparation failed; restarting the previous application"
            restart_quiesced_api ||
                warn "ROLLBACK FAILED: previous API container $existing_api_id is not running"
            api_quiesced=false
        fi
        if [ "$compose_started" = true ] && [ "$compose_ready" = true ]; then
            if [ -n "$previous_container_ids" ] &&
                [ -n "${replaced_services}${created_services}" ]
            then
                warn "Docker update failed; restoring replaced services (${replaced_services:-none}) with the previous Compose environment"
                if [ -n "$created_services" ]; then
                    warn "removing newly created services: $created_services"
                fi
                if rollback_selective_update && [ "$files_restored" = true ]; then
                    warn "replaced services were restored with the previous Compose environment"
                else
                    warn "ROLLBACK FAILED: could not confirm recovery of the previous deployment"
                fi
            elif [ -n "$previous_container_ids" ]; then
                warn "Docker update failed before any container was replaced; retaining the existing deployment and previous Compose environment"
            else
                warn "Docker startup failed; removing the incomplete deployment"
                compose down --remove-orphans >/dev/null 2>&1 || true
            fi
        fi
        rollback_succeeded=true
        if [ "$services_changed" = true ] && [ -n "$transaction_state" ]; then
            warn "restoring host service state from before this invocation"
            if ! restore_service_state "$transaction_state"; then
                rollback_succeeded=false
                warn "host service rollback was incomplete; recovery state was retained at $rollback_state_file"
            fi
        fi
        if [ "$rollback_succeeded" = true ] && [ -f "$transaction_state" ]
        then
            rm -f -- "$rollback_state_file"
        fi
        if [ "$rollback_succeeded" = true ] &&
            [ "$baseline_created" = true ] &&
            [ -n "${service_state_file:-}" ]
        then
            rm -f -- "$service_state_file"
        fi
    fi

    if [ -n "$work_dir" ] && [ -d "$work_dir" ]; then
        rm -rf -- "$work_dir"
    fi
    exit "$finish_status"
}

trap 'finish $?' 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)
            [ "$#" -ge 2 ] || fail "--mode requires a value"
            mode_arg=$2
            shift 2
            ;;
        --assignment-file)
            [ "$#" -ge 2 ] || fail "--assignment-file requires a value"
            assignment_arg=$2
            shift 2
            ;;
        --bind-address)
            [ "$#" -ge 2 ] || fail "--bind-address requires a value"
            bind_address_arg=$2
            shift 2
            ;;
        --port)
            [ "$#" -ge 2 ] || fail "--port requires a value"
            port_arg=$2
            shift 2
            ;;
        --tls-hosts)
            [ "$#" -ge 2 ] || fail "--tls-hosts requires a value"
            tls_hosts_arg=$2
            shift 2
            ;;
        --media-bindings-file)
            [ "$#" -ge 2 ] || fail "--media-bindings-file requires a value"
            media_bindings_arg=$2
            shift 2
            ;;
        --cloudflare-token-file)
            [ "$#" -ge 2 ] || fail "--cloudflare-token-file requires a value"
            cloudflare_token_arg=$2
            shift 2
            ;;
        --cloudflare-hostname)
            [ "$#" -ge 2 ] || fail "--cloudflare-hostname requires a value"
            cloudflare_hostname_arg=$2
            shift 2
            ;;
        --disable-cloudflare)
            disable_cloudflare=true
            shift
            ;;
        --version)
            [ "$#" -ge 2 ] || fail "--version requires a value"
            version_arg=$2
            shift 2
            ;;
        --rebuild-all)
            rebuild_all=true
            shift
            ;;
        --allow-dirty)
            allow_dirty=true
            shift
            ;;
        --git)
            git_deployment=true
            shift
            ;;
        --check)
            check_only=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "unknown option: $1"
            ;;
    esac
done

if [ "$git_deployment" != true ]; then
    [ "$rebuild_all" != true ] || fail "--rebuild-all requires --git"
    [ "$allow_dirty" != true ] || fail "--allow-dirty requires --git"
fi

[ "$(uname -s)" = Linux ] || fail "the deployment host must run Linux"
if [ "$check_only" != true ] && [ "$(id -u)" -ne 0 ]; then
    fail "run installation as root: sudo ./install.sh"
fi

for required_file in \
    "$compose_file" \
    "$cloudflare_compose_file" \
    "$ota_compose_file" \
    "${repo_dir}/VERSION" \
    "${repo_dir}/hardware/config/media-bindings.empty.json" \
    "${repo_dir}/scripts/prepare-modemdeck-data.sh"
do
    [ -f "$required_file" ] ||
        fail "required repository file is missing: $required_file"
done
if [ "$git_deployment" = true ]; then
    for build_file in \
        "${repo_dir}/Dockerfile" \
        "${repo_dir}/hardware/Dockerfile" \
        "${repo_dir}/deploy/component-paths.sh"
    do
        [ -f "$build_file" ] || fail "required Git build file is missing: $build_file"
    done
    # shellcheck source=deploy/component-paths.sh
    . "${repo_dir}/deploy/component-paths.sh"
fi
if [ "$git_deployment" != true ]; then
    for release_file in \
        "${repo_dir}/Dockerfile" \
        "${repo_dir}/deploy/release-signing-key.pub" \
        "${repo_dir}/deploy/verify-release-manifest.mjs"
    do
        [ -f "$release_file" ] ||
            fail "required release verification file is missing: $release_file"
    done
fi

for command_name in \
    awk base64 cat chmod chown cksum cp date dd dirname docker find grep id install \
    mktemp mv readlink rm sed sleep stat tr uname
do
    command -v "$command_name" >/dev/null 2>&1 ||
        fail "required host command is unavailable: $command_name"
done

docker info >/dev/null 2>&1 || fail "Docker Engine is not reachable"
docker compose version >/dev/null 2>&1 ||
    fail "the Docker Compose plugin is unavailable"

case "$(uname -m)" in
    x86_64|amd64)
        target_arch=amd64
        ;;
    aarch64|arm64)
        target_arch=arm64
        ;;
    *)
        fail "unsupported host architecture: $(uname -m)"
        ;;
esac

read_env_value() {
    read_key=$1
    [ -f "$env_file" ] || return 1
    awk -v key="$read_key" '
        index($0, key "=") == 1 {
            value = substr($0, length(key) + 2)
            sub(/\r$/, "", value)
            first = substr(value, 1, 1)
            last = substr(value, length(value), 1)
            if (length(value) >= 2 &&
                ((first == "\"" && last == "\"") ||
                 (first == "\047" && last == "\047"))) {
                value = substr(value, 2, length(value) - 2)
            }
            print value
            found = 1
            exit
        }
        END { if (!found) exit 1 }
    ' "$env_file"
}

env_or_default() {
    env_key=$1
    env_fallback=$2
    if env_value=$(read_env_value "$env_key"); then
        printf '%s' "$env_value"
    else
        printf '%s' "$env_fallback"
    fi
}

absolute_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$repo_dir" "$1" ;;
    esac
}

mode=simple
[ -z "$mode_arg" ] || mode=$mode_arg
case "$mode" in
    simple|advanced) ;;
    *) fail "--mode must be simple or advanced" ;;
esac

assignment_path=${MODEMDECK_ASSIGNMENT_FILE:-$(env_or_default MODEMDECK_ASSIGNMENT_FILE "")}
[ -z "$assignment_arg" ] || assignment_path=$assignment_arg
if [ "$mode" = advanced ]; then
    [ -f "$advanced_compose_file" ] ||
        fail "advanced Compose override is missing: $advanced_compose_file"
    [ -n "$assignment_path" ] ||
        fail "advanced mode requires --assignment-file FILE"
    assignment_path=$(absolute_path "$assignment_path")
else
    [ -z "$assignment_arg" ] ||
        fail "--assignment-file is valid only with --mode advanced"
    assignment_path=$assignment_example
fi

bind_address=${MODEMDECK_BIND_ADDRESS:-$(env_or_default MODEMDECK_BIND_ADDRESS 127.0.0.1)}
port=${MODEMDECK_PORT:-$(env_or_default MODEMDECK_PORT 7577)}
tls_hosts=${MODEMDECK_TLS_HOSTS:-$(env_or_default MODEMDECK_TLS_HOSTS localhost,127.0.0.1,::1)}
app_uid=${MODEMDECK_UID:-$(env_or_default MODEMDECK_UID 10001)}
app_gid=${MODEMDECK_GID:-$(env_or_default MODEMDECK_GID 10001)}
agent_gid=${MODEMDECK_AGENT_GID:-$(env_or_default MODEMDECK_AGENT_GID 10002)}
if [ "$git_deployment" = true ]; then
    deployment_source=git
    image_name=${MODEMDECK_IMAGE:-$(env_or_default MODEMDECK_IMAGE modemdeck)}
    web_image=${MODEMDECK_WEB_IMAGE:-$(env_or_default MODEMDECK_WEB_IMAGE modemdeck-web)}
    hardware_image=${MODEMDECK_HARDWARE_IMAGE:-$(env_or_default MODEMDECK_HARDWARE_IMAGE modemdeck-hardware)}
    updater_image=${MODEMDECK_UPDATER_IMAGE:-$(env_or_default MODEMDECK_UPDATER_IMAGE modemdeck-updater)}
else
    deployment_source=release
    image_name=${MODEMDECK_IMAGE:-ghcr.io/human-agent65535/modemdeck}
    web_image=${MODEMDECK_WEB_IMAGE:-ghcr.io/human-agent65535/modemdeck-web}
    hardware_image=${MODEMDECK_HARDWARE_IMAGE:-ghcr.io/human-agent65535/modemdeck-hardware}
    updater_image=${MODEMDECK_UPDATER_IMAGE:-ghcr.io/human-agent65535/modemdeck-updater}
fi
settings_key_path=${MODEMDECK_SETTINGS_KEY_FILE:-$(env_or_default MODEMDECK_SETTINGS_KEY_FILE ./secrets/settings-key)}
setup_code_path=${MODEMDECK_SETUP_CODE_FILE:-$(env_or_default MODEMDECK_SETUP_CODE_FILE ./secrets/setup-code)}
updater_token_path=${MODEMDECK_UPDATER_TOKEN_FILE:-$(env_or_default MODEMDECK_UPDATER_TOKEN_FILE ./secrets/updater-token)}
updater_state_volume=${MODEMDECK_UPDATER_STATE_VOLUME:-$(env_or_default MODEMDECK_UPDATER_STATE_VOLUME modemdeck-updater-state)}
data_path=${MODEMDECK_DATA_DIR:-$(env_or_default MODEMDECK_DATA_DIR ./data)}
media_bindings_path=${MODEMDECK_MEDIA_BINDINGS_FILE:-$(env_or_default MODEMDECK_MEDIA_BINDINGS_FILE ./hardware/config/media-bindings.empty.json)}
cloudflare_enabled=${MODEMDECK_CLOUDFLARE_ENABLED:-$(env_or_default MODEMDECK_CLOUDFLARE_ENABLED false)}
cloudflare_token_path=${MODEMDECK_CLOUDFLARE_TOKEN_FILE:-$(env_or_default MODEMDECK_CLOUDFLARE_TOKEN_FILE ./secrets/cloudflare-tunnel-token)}
cloudflared_version=${MODEMDECK_CLOUDFLARED_VERSION:-$(env_or_default MODEMDECK_CLOUDFLARED_VERSION 2026.12.0)}
cloudflared_digest=${MODEMDECK_CLOUDFLARED_DIGEST:-$(env_or_default MODEMDECK_CLOUDFLARED_DIGEST sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254)}

[ -z "$bind_address_arg" ] || bind_address=$bind_address_arg
[ -z "$port_arg" ] || port=$port_arg
[ -z "$tls_hosts_arg" ] || tls_hosts=$tls_hosts_arg
[ -z "$media_bindings_arg" ] || media_bindings_path=$media_bindings_arg

case "$bind_address" in
    ""|*[!A-Za-z0-9._-]*)
        fail "--bind-address must be one IPv4 address or hostname"
        ;;
esac
case "$port" in
    ""|*[!0-9]*)
        fail "--port must be numeric"
        ;;
esac
if ! { [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; }; then
    fail "--port must be between 1 and 65535"
fi
for numeric_value in "$app_uid" "$app_gid" "$agent_gid"; do
    case "$numeric_value" in
        ""|*[!0-9]*)
            fail "MODEMDECK_UID, MODEMDECK_GID, and MODEMDECK_AGENT_GID must be numeric"
            ;;
    esac
    [ "$numeric_value" -gt 0 ] ||
        fail "ModemDeck service IDs must be non-root"
done
[ "$app_gid" != "$agent_gid" ] ||
    fail "MODEMDECK_GID and MODEMDECK_AGENT_GID must remain separate"
printf '%s\n' "$updater_state_volume" |
    grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$' ||
    fail "MODEMDECK_UPDATER_STATE_VOLUME is not a valid Docker volume name"

settings_key_file=$(absolute_path "$settings_key_path")
setup_code_file=$(absolute_path "$setup_code_path")
updater_token_file=$(absolute_path "$updater_token_path")
data_dir=$(absolute_path "$data_path")
media_bindings_file=$(absolute_path "$media_bindings_path")
cloudflare_token_file=$(absolute_path "$cloudflare_token_path")

case "$cloudflare_enabled" in
    true|false) ;;
    *) fail "MODEMDECK_CLOUDFLARE_ENABLED must be true or false" ;;
esac
if [ "$disable_cloudflare" = true ]; then
    if [ -n "$cloudflare_token_arg" ] || [ -n "$cloudflare_hostname_arg" ]; then
        fail "--disable-cloudflare cannot be combined with Cloudflare enable options"
    fi
    cloudflare_enabled=false
elif [ -n "$cloudflare_token_arg" ]; then
    cloudflare_enabled=true
fi

validate_cloudflare_hostname() {
    printf '%s\n' "$1" | awk -F. '
        length($0) < 1 || length($0) > 253 || NF < 2 { exit 1 }
        {
            for (part = 1; part <= NF; part++) {
                label = $part
                if (length(label) < 1 || length(label) > 63 ||
                    label !~ /^[A-Za-z0-9-]+$/ ||
                    label ~ /^-/ || label ~ /-$/) {
                    exit 1
                }
            }
        }
    '
}

validate_cloudflare_token_file() {
    token_file=$1
    [ -r "$token_file" ] ||
        fail "Cloudflare Tunnel token file is not readable: $token_file"
    if [ ! -f "$token_file" ] || [ -L "$token_file" ]; then
        fail "Cloudflare Tunnel token must be a regular non-symlink file: $token_file"
    fi
    token_size=$(stat -c %s "$token_file" 2>/dev/null ||
        stat -f %z "$token_file")
    [ "$token_size" -le 4097 ] ||
        fail "Cloudflare Tunnel token file exceeds 4097 bytes"
    awk '
        {
            sub(/\r$/, "")
            if ($0 == "") next
            if (seen || length($0) < 80 || length($0) > 4096 ||
                $0 !~ /^[A-Za-z0-9_-]+$/) {
                exit 1
            }
            seen = 1
        }
        END { if (!seen) exit 1 }
    ' "$token_file" ||
        fail "Cloudflare Tunnel token file does not contain one valid token"
}

cloudflare_token_source=$cloudflare_token_file
if [ -n "$cloudflare_hostname_arg" ]; then
    validate_cloudflare_hostname "$cloudflare_hostname_arg" ||
        fail "--cloudflare-hostname must be a valid DNS hostname"
    warn "--cloudflare-hostname is no longer required; the API hostname is discovered from the active Tunnel ingress"
fi
if [ "$cloudflare_enabled" = true ]; then
    if [ -n "$cloudflare_token_arg" ]; then
        cloudflare_token_source=$(absolute_path "$cloudflare_token_arg")
    fi
    validate_cloudflare_token_file "$cloudflare_token_source"
fi
printf '%s\n' "$cloudflared_version" |
    grep -Eq '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' ||
    fail "MODEMDECK_CLOUDFLARED_VERSION is not a valid Docker tag"
printf '%s\n' "$cloudflared_digest" |
    grep -Eq '^sha256:[0-9a-f]{64}$' ||
    fail "MODEMDECK_CLOUDFLARED_DIGEST is not a valid image digest"

state_dir=${MODEMDECK_INSTALL_STATE_DIR:-/var/lib/modemdeck-installer}
case "$state_dir" in
    /*) ;;
    *) fail "MODEMDECK_INSTALL_STATE_DIR must be absolute" ;;
esac
service_state_file="${state_dir}/host-services.state"
rollback_state_file="${state_dir}/host-services.rollback"

sys_root=${MODEMDECK_HOST_SYS_ROOT:-/sys}
dev_root=${MODEMDECK_HOST_DEV_ROOT:-/dev}
proc_root=${MODEMDECK_HOST_PROC_ROOT:-/proc}
udev_root=${MODEMDECK_HOST_UDEV_ROOT:-/run/udev}
host_dbus_socket=${MODEMDECK_HOST_DBUS_SOCKET:-/run/dbus/system_bus_socket}
for host_directory in "$sys_root" "$dev_root" "$proc_root" "$udev_root"; do
    [ -d "$host_directory" ] ||
        fail "required host view is unavailable: $host_directory"
done
if [ "$mode" = advanced ]; then
    [ -S "$host_dbus_socket" ] ||
        fail "advanced mode requires the host system D-Bus socket: $host_dbus_socket"
fi

validate_assignment() {
    assignment_file=$1
    [ -r "$assignment_file" ] ||
        fail "assignment file is not readable: $assignment_file"
    if [ ! -f "$assignment_file" ] || [ -L "$assignment_file" ]; then
        fail "assignment file must be a regular non-symlink file: $assignment_file"
    fi
    [ -s "$assignment_file" ] ||
        fail "assignment file is empty: $assignment_file"
    assignment_size=$(stat -c %s "$assignment_file" 2>/dev/null ||
        stat -f %z "$assignment_file")
    [ "$assignment_size" -le 1048576 ] ||
        fail "assignment file exceeds 1 MiB: $assignment_file"
    if grep -q 'REPLACE_WITH_' "$assignment_file"; then
        fail "assignment file still contains example placeholders"
    fi
    grep -Eq '"version"[[:space:]]*:[[:space:]]*1' "$assignment_file" ||
        fail "assignment file must declare JSON version 1"
    grep -Eq '"assignments"[[:space:]]*:' "$assignment_file" ||
        fail "assignment file must contain assignments"
}

if [ "$mode" = advanced ]; then
    validate_assignment "$assignment_path"
fi

[ -r "$media_bindings_file" ] ||
    fail "media bindings file is not readable: $media_bindings_file"
if [ ! -f "$media_bindings_file" ] || [ -L "$media_bindings_file" ]; then
    fail "media bindings file must be a regular non-symlink file: $media_bindings_file"
fi
media_bindings_size=$(stat -c %s "$media_bindings_file" 2>/dev/null ||
    stat -f %z "$media_bindings_file")
[ "$media_bindings_size" -le 65536 ] ||
    fail "media bindings file exceeds 64 KiB: $media_bindings_file"

git_command() {
    GIT_OPTIONAL_LOCKS=0 \
        git -c "safe.directory=${repo_dir}" -C "$repo_dir" "$@"
}

vcs_ref=unknown
derived_version=
checkout_dirty=false
if [ "$git_deployment" = true ] && command -v git >/dev/null 2>&1 &&
    git_command rev-parse --is-inside-work-tree >/dev/null 2>&1
then
    vcs_ref=$(git_command rev-parse HEAD)
    derived_version=$(git_command rev-parse --short=8 HEAD)
    if [ -n "$(git_command status --porcelain --untracked-files=normal)" ]; then
        checkout_dirty=true
        if [ "$allow_dirty" != true ]; then
            fail "the Git checkout has uncommitted changes; commit them or pass --allow-dirty"
        fi
        derived_version="${derived_version}-dirty"
    fi
fi

if [ "$git_deployment" = true ]; then
    if [ -n "$version_arg" ]; then
        version=$version_arg
    elif [ -n "${MODEMDECK_VERSION:-}" ]; then
        version=$MODEMDECK_VERSION
    elif [ -n "$derived_version" ]; then
        version=$derived_version
    else
        version="local-$(date -u +%Y%m%d%H%M%S)"
    fi
    printf '%s\n' "$version" |
        grep -Eq '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' ||
        fail "resolved version is not a valid Docker tag: $version"
else
    release_version=$(tr -d '\r\n' <"${repo_dir}/VERSION")
    version=${version_arg:-v${release_version}}
    printf '%s\n' "$version" |
        grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' ||
        fail "published image version must be a stable vX.Y.Z tag: $version"
fi

build_date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/modemdeck-install.XXXXXX")
env_work="${work_dir}/compose.env"
previous_env="${work_dir}/previous.env"
transaction_state="${work_dir}/host-services.before"
changed_paths_file="${work_dir}/changed-paths"

installed_version=$(env_or_default MODEMDECK_VERSION "")

# The updater records the release it applied in its state volume; OTA updates
# change that file and .env but never this checkout's VERSION.
# find_updater_installed_version sets updater_installed_version_file, or fails
# when the volume does not exist yet.
find_updater_installed_version() {
    if ! updater_state_mountpoint=$(docker volume inspect \
        --format '{{.Mountpoint}}' "$updater_state_volume" 2>/dev/null)
    then
        updater_installed_version_file=
        return 1
    fi
    case "$updater_state_mountpoint" in
        /*) ;;
        *) fail "updater state volume has no host mountpoint: $updater_state_volume" ;;
    esac
    [ -d "$updater_state_mountpoint" ] ||
        fail "updater state volume mountpoint is not a directory: $updater_state_mountpoint"
    updater_installed_version_file="${updater_state_mountpoint}/installed-version"
}

# version_is_older A B succeeds when stable release A precedes release B.
version_is_older() {
    awk -v older="${1#v}" -v newer="${2#v}" 'BEGIN {
        split(older, a, ".")
        split(newer, b, ".")
        for (part = 1; part <= 3; part++) {
            if (a[part] + 0 < b[part] + 0) exit 0
            if (a[part] + 0 > b[part] + 0) exit 1
        }
        exit 1
    }'
}

if [ "$git_deployment" != true ]; then
    deployed_release=$installed_version
    if find_updater_installed_version &&
        [ -f "$updater_installed_version_file" ]
    then
        deployed_release=$(tr -d '\r\n' <"$updater_installed_version_file")
    fi
    if [ -z "$version_arg" ] &&
        printf '%s\n' "$deployed_release" |
            grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' &&
        version_is_older "$version" "$deployed_release"
    then
        fail "this checkout's release $version is older than the installed $deployed_release (an update applied it without changing this checkout); update the checkout, or pass --version $version to downgrade deliberately"
    fi
fi
installed_vcs_ref=$(env_or_default MODEMDECK_VCS_REF "")
installed_cloudflare_enabled=$(env_or_default MODEMDECK_CLOUDFLARE_ENABLED false)
previous_source=$(env_or_default MODEMDECK_DEPLOYMENT_SOURCE "$deployment_source")
previous_mode=$(env_or_default MODEMDECK_HARDWARE_MODE "$mode")
# Upgrade-only migration flag; no old token is opened or validated.
installed_turn_configured=false
if [ -n "$(env_or_default MODEMDECK_CLOUDFLARE_TURN_KEY_ID "")" ] ||
    [ -n "$(env_or_default MODEMDECK_CLOUDFLARE_TURN_TOKEN_FILE "")" ]; then
    installed_turn_configured=true
fi
installed_assignment_fingerprint=$(
    env_or_default MODEMDECK_ASSIGNMENT_FINGERPRINT ""
)
installed_media_bindings_fingerprint=$(
    env_or_default MODEMDECK_MEDIA_BINDINGS_FINGERPRINT ""
)
api_version=$(env_or_default MODEMDECK_API_VERSION "$installed_version")
web_version=$(env_or_default MODEMDECK_WEB_VERSION "$installed_version")
hardware_version=$(env_or_default MODEMDECK_HARDWARE_VERSION "$installed_version")
updater_version=$(env_or_default MODEMDECK_UPDATER_VERSION "$installed_version")
api_image_ref=
web_image_ref=
hardware_image_ref=
updater_image_ref=

file_fingerprint() {
    cksum "$1" | awk '{ print $1 ":" $2 }'
}

assignment_fingerprint=
if [ "$mode" = advanced ]; then
    assignment_fingerprint=$(file_fingerprint "$assignment_path")
fi
media_bindings_fingerprint=$(file_fingerprint "$media_bindings_file")

build_api=false
build_web=false
build_hardware=false
selective_images=false

if [ "$git_deployment" = true ]; then
if [ "$rebuild_all" = true ] || [ ! -f "$env_file" ]; then
    build_api=true
    build_web=true
    build_hardware=true
elif printf '%s\n' "$installed_vcs_ref" |
    grep -Eq '^[0-9a-f]{40}$' &&
    printf '%s\n' "$vcs_ref" |
        grep -Eq '^[0-9a-f]{40}$' &&
    git_command cat-file -e "${installed_vcs_ref}^{commit}" 2>/dev/null
then
    selective_images=true
    git_command -c core.quotePath=false diff --no-renames --name-only \
        "$installed_vcs_ref" -- \
        >"$changed_paths_file"
    if [ "$checkout_dirty" = true ]; then
        git_command -c core.quotePath=false ls-files --others --exclude-standard \
            >>"$changed_paths_file"
    fi
    while IFS= read -r changed_path; do
        if modemdeck_path_affects api "$changed_path"; then
            build_api=true
        fi
        if modemdeck_path_affects web "$changed_path"; then
            build_web=true
        fi
        if modemdeck_path_affects hardware "$changed_path"; then
            build_hardware=true
        fi
    done <"$changed_paths_file"
else
    warn "the previous deployed Git revision is unavailable; rebuilding every image"
    build_api=true
    build_web=true
    build_hardware=true
fi

validate_component_version() {
    printf '%s\n' "$1" |
        grep -Eq '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
}

if [ "$build_api" = true ] || ! validate_component_version "$api_version"; then
    api_version=$version
    build_api=true
fi
if [ "$build_web" = true ] || ! validate_component_version "$web_version"; then
    web_version=$version
    build_web=true
fi
if [ "$build_hardware" = true ] ||
    ! validate_component_version "$hardware_version"
then
    hardware_version=$version
    build_hardware=true
fi

if ! docker image inspect "${image_name}:${api_version}" >/dev/null 2>&1; then
    api_version=$version
    build_api=true
fi
if ! docker image inspect "${web_image}:${web_version}" >/dev/null 2>&1; then
    web_version=$version
    build_web=true
fi
if ! docker image inspect \
    "${hardware_image}:${hardware_version}" >/dev/null 2>&1
then
    hardware_version=$version
    build_hardware=true
fi
else
    api_version=$version
    web_version=$version
    hardware_version=$version
    updater_version=$version

    # pin_release_image COMPONENT IMAGE ENV_KEY pulls the digest that the
    # verified release manifest publishes for COMPONENT.
    pin_release_image() {
        pin_image=$2
        pin_digest=$(awk -v component="$1" -v image="$pin_image" '
            $1 == component {
                found = 1
                if ($2 != image || length($3) != 71 || $3 !~ /^sha256:[0-9a-f]+$/) exit 2
                print $3
                exit
            }
            END { if (!found) exit 1 }
        ' "$verified_release_digests") ||
            fail "the signed $version manifest does not publish $1 as $pin_image"
        docker pull "${pin_image}@${pin_digest}" >/dev/null
        pin_previous_ref=$(env_or_default "$3" "")
        case "$pin_previous_ref" in
            "$pin_image"@"$pin_digest"|"$pin_image":*@"$pin_digest")
                # Retain identical content's reference, including older tagged
                # pins, so Compose does not restart an unchanged service.
                printf '%s' "$pin_previous_ref"
                ;;
            *) printf '%s@%s' "$pin_image" "$pin_digest" ;;
        esac
    }

    if [ "$check_only" = true ]; then
        api_image_ref="${image_name}:${api_version}"
        web_image_ref="${web_image}:${web_version}"
        hardware_image_ref="${hardware_image}:${hardware_version}"
        updater_image_ref="${updater_image}:${updater_version}"
    else
        # The signed manifest, not the mutable registry tag, names the images.
        # Node from the digest-pinned build image verifies it, so the host
        # needs no further tools.
        verifier_image=$(sed -n 's/^ARG NODE_IMAGE=//p' "${repo_dir}/Dockerfile")
        printf '%s\n' "$verifier_image" |
            grep -Eq '^[^@[:space:]]+@sha256:[0-9a-f]{64}$' ||
            fail "the Dockerfile does not pin NODE_IMAGE by digest"
        log "Verifying the signed release manifest for $version"
        verified_release_digests="${work_dir}/release-digests"
        docker run --rm -i \
            --read-only \
            --user 65534:65534 \
            --cap-drop ALL \
            --security-opt no-new-privileges \
            --entrypoint node \
            "$verifier_image" \
            --input-type=module - \
            "$version" \
            "$(cat "${repo_dir}/deploy/release-signing-key.pub")" \
            "$release_manifest_url_template" \
            <"${repo_dir}/deploy/verify-release-manifest.mjs" \
            >"$verified_release_digests" ||
            fail "the $version release manifest failed verification; no image was pulled"

        log "Pulling published release images by verified digest"
        api_image_ref=$(pin_release_image api "$image_name" MODEMDECK_API_IMAGE_REF)
        web_image_ref=$(pin_release_image web "$web_image" MODEMDECK_WEB_IMAGE_REF)
        hardware_image_ref=$(pin_release_image hardware "$hardware_image" MODEMDECK_HARDWARE_IMAGE_REF)
        updater_image_ref=$(pin_release_image updater "$updater_image" MODEMDECK_UPDATER_IMAGE_REF)
    fi
fi

if [ -f "$env_file" ]; then
    cp -p -- "$env_file" "$previous_env"
    cp "$previous_env" "$env_work"
else
    printf '%s\n' \
        '# Generated by install.sh; contains local deployment paths, not secrets.' \
        >"$env_work"
fi

upsert_env() {
    upsert_key=$1
    upsert_value=$2
    next_env="${work_dir}/compose.env.next"
    awk -v key="$upsert_key" -v value="$upsert_value" '
        index($0, key "=") == 1 {
            if (!written) {
                print key "=" value
                written = 1
            }
            next
        }
        { print }
        END {
            if (!written) print key "=" value
        }
    ' "$env_work" >"$next_env"
    mv "$next_env" "$env_work"
}

set_updater_image() {
    upsert_env MODEMDECK_UPDATER_IMAGE_REF "$1"
    upsert_env MODEMDECK_UPDATER_SELF_IMAGE "$1"
}

remove_env() {
    remove_key=$1
    next_env="${work_dir}/compose.env.next"
    awk -v key="$remove_key" '
        index($0, key "=") != 1 { print }
    ' "$env_work" >"$next_env"
    mv "$next_env" "$env_work"
}

upsert_env MODEMDECK_HARDWARE_MODE "$mode"
upsert_env MODEMDECK_ASSIGNMENT_FILE "$assignment_path"
upsert_env MODEMDECK_DEPLOYMENT_SOURCE "$deployment_source"
upsert_env MODEMDECK_DEPLOYMENT_DIR "$repo_dir"
upsert_env MODEMDECK_IMAGE "$image_name"
upsert_env MODEMDECK_WEB_IMAGE "$web_image"
upsert_env MODEMDECK_HARDWARE_IMAGE "$hardware_image"
upsert_env MODEMDECK_UPDATER_IMAGE "$updater_image"
upsert_env MODEMDECK_API_IMAGE_REF "$api_image_ref"
upsert_env MODEMDECK_WEB_IMAGE_REF "$web_image_ref"
upsert_env MODEMDECK_HARDWARE_IMAGE_REF "$hardware_image_ref"
set_updater_image "$updater_image_ref"
upsert_env MODEMDECK_VERSION "$version"
upsert_env MODEMDECK_API_VERSION "$api_version"
upsert_env MODEMDECK_WEB_VERSION "$web_version"
upsert_env MODEMDECK_HARDWARE_VERSION "$hardware_version"
upsert_env MODEMDECK_UPDATER_VERSION "$updater_version"
upsert_env MODEMDECK_BUILD_DATE "$build_date"
upsert_env MODEMDECK_VCS_REF "$vcs_ref"
upsert_env MODEMDECK_BIND_ADDRESS "$bind_address"
upsert_env MODEMDECK_PORT "$port"
upsert_env MODEMDECK_TLS_HOSTS "$tls_hosts"
upsert_env MODEMDECK_UID "$app_uid"
upsert_env MODEMDECK_GID "$app_gid"
upsert_env MODEMDECK_AGENT_GID "$agent_gid"
upsert_env MODEMDECK_SETTINGS_KEY_FILE "$settings_key_file"
upsert_env MODEMDECK_SETUP_CODE_FILE "$setup_code_file"
upsert_env MODEMDECK_UPDATER_TOKEN_FILE "$updater_token_file"
upsert_env MODEMDECK_UPDATER_STATE_VOLUME "$updater_state_volume"
if [ "$git_deployment" = true ]; then
    upsert_env MODEMDECK_UPDATER_URL ""
else
    upsert_env MODEMDECK_UPDATER_URL http://updater:8081
fi
upsert_env MODEMDECK_DATA_DIR "$data_dir"
upsert_env MODEMDECK_MEDIA_BINDINGS_FILE "$media_bindings_file"
upsert_env MODEMDECK_ASSIGNMENT_FINGERPRINT "$assignment_fingerprint"
upsert_env MODEMDECK_MEDIA_BINDINGS_FINGERPRINT "$media_bindings_fingerprint"
upsert_env MODEMDECK_SECURE_COOKIES true
upsert_env MODEMDECK_CLOUDFLARE_ENABLED "$cloudflare_enabled"
remove_env MODEMDECK_CLOUDFLARE_HOSTNAME
remove_env MODEMDECK_CLOUDFLARE_PUBLIC_URL
upsert_env MODEMDECK_CLOUDFLARE_TOKEN_FILE "$cloudflare_token_file"
# Retired relay configuration is removed from the new environment; rollback
# preserves the original environment and user-owned token files are untouched.
remove_env MODEMDECK_CLOUDFLARE_TURN_KEY_ID
remove_env MODEMDECK_CLOUDFLARE_TURN_TOKEN_FILE
upsert_env MODEMDECK_CLOUDFLARED_VERSION "$cloudflared_version"
upsert_env MODEMDECK_CLOUDFLARED_DIGEST "$cloudflared_digest"
if [ "$mode" = advanced ]; then
    upsert_env MODEMDECK_HOST_PROC_ROOT "$proc_root"
    upsert_env MODEMDECK_HOST_DBUS_SOCKET "$host_dbus_socket"
fi
compose_ready=true

log "Validating deployment"
printf 'Source:        %s\n' "$repo_dir"
printf 'Deployment:    %s\n' "$deployment_source"
printf 'Mode:          %s\n' "$mode"
printf 'Architecture:  linux/%s\n' "$target_arch"
printf 'Images:        %s:%s, %s:%s, %s:%s' \
    "$image_name" "$api_version" \
    "$web_image" "$web_version" \
    "$hardware_image" "$hardware_version"
if [ "$git_deployment" = true ]; then
    printf '\n'
else
    printf ', %s:%s\n' "$updater_image" "$updater_version"
fi
if [ "$git_deployment" != true ]; then
    printf '%s\n' 'Update plan:   pull the digests of the signed release manifest; retain unchanged digests'
fi

if [ "$rebuild_all" = true ]; then
    printf '%s\n' 'Update plan:   rebuild and recreate every container'
elif [ "$selective_images" = true ]; then
    printf '%s\n' 'Update plan:   rebuild only changed component images'
else
    printf '%s\n' 'Update plan:   full image build (no prior component baseline)'
fi
printf 'Web UI:        https://%s:%s\n' "$bind_address" "$port"
printf '%s\n' 'API origin:    http://modemdeck:7575 (Compose only, non-API paths return 404)'
printf '%s\n' 'Web origin:    http://modemdeck:7576 (Compose only)'
printf '%s\n' 'API upstream:  http://api:8080 (Compose only)'
printf 'Data:          %s\n' "$data_dir"
printf 'Media config:  %s\n' "$media_bindings_file"
if [ "$cloudflare_enabled" = true ]; then
    printf '%s\n' 'Cloudflare:    enabled (ingress managed in Cloudflare)'
else
    printf '%s\n' 'Cloudflare:    disabled (iOS pairing unavailable)'
fi
if [ "$mode" = advanced ]; then
    printf 'Assignments:   %s\n' "$assignment_path"
fi
compose config --quiet

# Snapshot the whole project before changing it, including stopped services
# and containers from a previously enabled profile or override.
previous_container_ids=$(compose ps --all -q)
if [ -n "$previous_container_ids" ]; then
    # An operator's Compose environment can also enable project-wide removal.
    export COMPOSE_REMOVE_ORPHANS=false
fi
existing_hardware_id=
existing_api_id=
existing_web_id=
existing_updater_id=
existing_cloudflared_id=
container_inventory "$previous_container_ids" >"${work_dir}/containers.before"
while read -r service _ running container_id project oneoff; do
    snapshot_project=$project
    case "$oneoff" in True|true) continue ;; esac
    case "$service" in
        hardware) existing_hardware_id=$container_id ;;
        api) existing_api_id=$container_id ;;
        modemdeck) existing_web_id=$container_id ;;
        updater) existing_updater_id=$container_id ;;
        cloudflared) existing_cloudflared_id=$container_id ;;
        *) continue ;;
    esac
    if [ "$running" = true ]; then
        previous_running_services="${previous_running_services} ${service}"
    fi
done <"${work_dir}/containers.before"

if [ "$git_deployment" = true ] && [ -n "$existing_updater_id" ]; then
    retained_ref=$(container_digest_ref "$existing_updater_id")
    [ -z "$retained_ref" ] || set_updater_image "$retained_ref"
fi

service_needs_update() {
    update_service=$1
    update_container_id=$2
    service_was_running "$update_service" || return 0

    current_config_hash=$(docker inspect --format \
        '{{index .Config.Labels "com.docker.compose.config-hash"}}' \
        "$update_container_id" 2>/dev/null || true)
    desired_hash_line=$(compose config --hash "$update_service" 2>/dev/null) ||
        fail "Docker Compose cannot calculate the $update_service configuration hash"
    desired_config_hash=$(printf '%s\n' "$desired_hash_line" |
        awk -v service="$update_service" '
            $1 == service && NF == 2 { print $2; found = 1; exit }
            END { if (!found) exit 1 }
        ') ||
        fail "Docker Compose returned an invalid $update_service configuration hash"
    [ -n "$current_config_hash" ] &&
        [ "$current_config_hash" = "$desired_config_hash" ] &&
        return 1
    return 0
}

update_hardware=$build_hardware
update_api=$build_api
if [ "$installed_turn_configured" = true ]; then
    update_api=true
fi
update_web=$build_web
update_updater=false
update_cloudflared=false
remove_cloudflared=false

if service_needs_update hardware "$existing_hardware_id"; then
    update_hardware=true
fi
if service_needs_update api "$existing_api_id"; then
    update_api=true
fi
if service_needs_update modemdeck "$existing_web_id"; then
    update_web=true
fi
if [ "$git_deployment" != true ] &&
    service_needs_update updater "$existing_updater_id"
then
    update_updater=true
fi
if [ "$cloudflare_enabled" = true ]; then
    if service_needs_update cloudflared "$existing_cloudflared_id"; then
        update_cloudflared=true
    fi
elif [ -n "$existing_cloudflared_id" ]; then
    remove_cloudflared=true
    update_web=true
fi

# File-secret contents and external bind-file contents are not represented in
# Compose's service hash. Explicit replacement options therefore select the
# consumers that must reload those files.
if { [ -n "$installed_assignment_fingerprint" ] &&
        [ "$installed_assignment_fingerprint" != "$assignment_fingerprint" ]; } ||
    { [ -n "$installed_media_bindings_fingerprint" ] &&
        [ "$installed_media_bindings_fingerprint" != "$media_bindings_fingerprint" ]; }
then
    update_hardware=true
fi
[ -z "$cloudflare_token_arg" ] || update_cloudflared=true
if [ "$installed_cloudflare_enabled" != "$cloudflare_enabled" ]; then
    update_api=true
fi
if [ "$rebuild_all" = true ]; then
    update_hardware=true
    update_api=true
    update_web=true
    [ "$cloudflare_enabled" = true ] && update_cloudflared=true
fi

# Only containers this plan can replace or remove need a rollback image.
[ "$update_hardware" != true ] || snapshot_service_image hardware "$existing_hardware_id"
[ "$update_api" != true ] || snapshot_service_image api "$existing_api_id"
[ "$update_web" != true ] || snapshot_service_image modemdeck "$existing_web_id"
[ "$update_updater" != true ] || snapshot_service_image updater "$existing_updater_id"
if [ "$update_cloudflared" = true ] || [ "$remove_cloudflared" = true ]; then
    snapshot_service_image cloudflared "$existing_cloudflared_id"
fi

plan_action() {
    if [ "$1" = true ]; then
        printf '%s' update
    else
        printf '%s' retain
    fi
}

printf 'Containers:    hardware=%s, api=%s, web=%s' \
    "$(plan_action "$update_hardware")" \
    "$(plan_action "$update_api")" \
    "$(plan_action "$update_web")"
if [ "$git_deployment" != true ]; then
    printf ', updater=%s' "$(plan_action "$update_updater")"
fi
if [ "$cloudflare_enabled" = true ]; then
    printf ', cloudflared=%s\n' "$(plan_action "$update_cloudflared")"
elif [ "$remove_cloudflared" = true ]; then
    printf '%s\n' ', cloudflared=remove'
else
    printf '%s\n' ', cloudflared=disabled'
fi

if [ "$cloudflare_enabled" = true ]; then
    legacy_cloudflared_id=$(docker ps -aq \
        --filter 'name=^/modemdeck-cloudflared$' 2>/dev/null |
        sed -n '1p')
    if [ -n "$legacy_cloudflared_id" ]; then
        existing_project=$(docker inspect --format \
            '{{index .Config.Labels "com.docker.compose.project"}}' \
            "$legacy_cloudflared_id" 2>/dev/null || true)
        existing_service=$(docker inspect --format \
            '{{index .Config.Labels "com.docker.compose.service"}}' \
            "$legacy_cloudflared_id" 2>/dev/null || true)
        if [ "$existing_project" = modemdeck ] &&
            [ "$existing_service" = cloudflared ]; then
            legacy_cloudflared_id=
        else
            printf '%s\n' \
                'Tunnel migration: the existing manual connector will remain running until its Compose replacement is healthy.'
        fi
    fi
fi

unit_load_state() {
    systemctl show "$1" --property=LoadState --value 2>/dev/null ||
        printf '%s\n' not-found
}

unit_enabled_state() {
    enabled_output=$(systemctl is-enabled "$1" 2>/dev/null || true)
    [ -n "$enabled_output" ] || enabled_output=disabled
    printf '%s\n' "$enabled_output"
}

unit_is_active() {
    systemctl is-active --quiet "$1" >/dev/null 2>&1
}

unit_is_present() {
    [ "$(unit_load_state "$1")" != not-found ]
}

if [ "$mode" = simple ]; then
    command -v systemctl >/dev/null 2>&1 ||
        fail "simple mode requires systemctl to manage host modem services"
    systemd_runtime_dir=${MODEMDECK_SYSTEMD_RUNTIME_DIR:-/run/systemd/system}
    [ -d "$systemd_runtime_dir" ] ||
        fail "simple mode requires systemd as the host service manager"
    for managed_unit in ModemManager.service modemdeck-agent.service; do
        if unit_is_present "$managed_unit"; then
            printf 'Host service:  %s (%s, %s)\n' \
                "$managed_unit" \
                "$(unit_enabled_state "$managed_unit")" \
                "$(systemctl is-active "$managed_unit" 2>/dev/null || true)"
        fi
    done
fi

port_hex=$(printf '%04X' "$port")
port_is_listening=false
for socket_table in "${proc_root}/net/tcp" "${proc_root}/net/tcp6"; do
    [ -r "$socket_table" ] || continue
    if awk -v suffix=":${port_hex}" '
        NR > 1 && $4 == "0A" &&
        substr($2, length($2) - length(suffix) + 1) == suffix {
            found = 1
        }
        END { exit(found ? 0 : 1) }
    ' "$socket_table"; then
        port_is_listening=true
        break
    fi
done
if [ "$port_is_listening" = true ] &&
    ! service_was_running modemdeck; then
    fail "TCP port $port is already in use by another host process"
fi

if [ "$check_only" = true ]; then
    if [ "$mode" = simple ]; then
        log "Read-only check passed; host services would be stopped, disabled, and masked"
    else
        log "Read-only check passed; host services were not changed"
    fi
    exit 0
fi

create_private_directory_if_missing() {
    [ -d "$1" ] || install -d -o root -g root -m 0700 "$1"
}

prepare_secret() {
    secret_file=$1
    random_bytes=$2
    description=$3
    secret_directory=$(dirname -- "$secret_file")

    create_private_directory_if_missing "$secret_directory"
    if [ -e "$secret_file" ] || [ -L "$secret_file" ]; then
        if [ ! -f "$secret_file" ] || [ -L "$secret_file" ]; then
            fail "$description must be a regular non-symlink file: $secret_file"
        fi
        [ -s "$secret_file" ] || fail "$description is empty: $secret_file"
        chown root:"$app_gid" "$secret_file"
        chmod 0440 "$secret_file"
        return
    fi

    raw_secret="${work_dir}/secret.raw"
    encoded_secret="${work_dir}/secret.encoded"
    dd if=/dev/urandom of="$raw_secret" bs="$random_bytes" count=1 2>/dev/null
    base64 <"$raw_secret" | tr -d '\r\n' >"$encoded_secret"
    printf '\n' >>"$encoded_secret"
    install -o root -g "$app_gid" -m 0440 "$encoded_secret" "$secret_file"
    rm -f -- "$raw_secret" "$encoded_secret"
}

prepare_secret "$settings_key_file" 32 "settings encryption key"
# Quick Start requires this one-time code until an administrator exists.
prepare_secret "$setup_code_file" 24 "Quick Start setup code"
prepare_secret "$updater_token_file" 32 "updater authentication token"

prepare_cloudflare_token() {
    token_source=$1
    token_destination=$2
    token_owner=$3
    token_group=$4
    token_name=$5
    token_directory=$(dirname -- "$token_destination")
    normalized_token="${work_dir}/${token_name}"

    tr -d '\r\n' <"$token_source" >"$normalized_token"
    printf '\n' >>"$normalized_token"
    create_private_directory_if_missing "$token_directory"
    install -o "$token_owner" -g "$token_group" -m 0440 \
        "$normalized_token" \
        "$token_destination"
}

if [ "$cloudflare_enabled" = true ]; then
    prepare_cloudflare_token \
        "$cloudflare_token_source" \
        "$cloudflare_token_file" \
        65532 \
        65532 \
        cloudflare-tunnel-token
fi
if [ "$git_deployment" = true ]; then
    set --
    [ "$build_hardware" != true ] || set -- "$@" hardware
    [ "$build_api" != true ] || set -- "$@" api
    [ "$build_web" != true ] || set -- "$@" modemdeck
    if [ "$#" -gt 0 ]; then
        log "Building selected component images in Docker"
        printf 'Build images:  %s\n' "$*"
        hold_previous_images
        compose build "$@"
    else
        log "No component image rebuild is required"
    fi
else
    log "Published release images are pulled and digest-pinned"
fi
if [ "$mode" = advanced ]; then
    log "Validating advanced device assignments with the hardware image"
    compose run --rm --no-deps \
        --entrypoint /usr/local/bin/modemdeck-device-owner \
        hardware \
        validate \
        --config /etc/modemdeck/device-assignments.json
fi

if [ -L "$data_dir" ]; then
    fail "application data directory must not be a symlink: $data_dir"
fi
if [ "$update_api" = true ]; then
    if service_was_running api; then
        log "Quiescing the application before preparing persistent data"
        api_quiesced=true
        docker stop "$existing_api_id" >/dev/null
    fi
    log "Preparing persistent application data"
    env MODEMDECK_UID="$app_uid" MODEMDECK_GID="$app_gid" \
        "${repo_dir}/scripts/prepare-modemdeck-data.sh" "$data_dir"
    if [ "$api_quiesced" = true ]; then
        restart_quiesced_api || fail "could not restart previous API container $existing_api_id"
        api_quiesced=false
    fi
else
    log "Application image and data configuration are unchanged"
fi

capture_service_state() {
    capture_file=$1
    capture_status=$2
    {
        printf 'version|1\n'
        printf 'status|%s\n' "$capture_status"
        for capture_unit in ModemManager.service modemdeck-agent.service; do
            capture_present=0
            capture_enabled=disabled
            capture_active=0
            capture_masked=0
            if unit_is_present "$capture_unit"; then
                capture_present=1
                capture_enabled=$(unit_enabled_state "$capture_unit")
                if unit_is_active "$capture_unit"; then
                    capture_active=1
                fi
                case "$capture_enabled" in
                    masked|masked-runtime) capture_masked=1 ;;
                esac
            fi
            printf 'unit|%s|%s|%s|%s|%s\n' \
                "$capture_unit" \
                "$capture_present" \
                "$capture_enabled" \
                "$capture_active" \
                "$capture_masked"
        done
    } >"$capture_file"
    chmod 0600 "$capture_file"
}

validate_service_state() {
    validate_file=$1
    if [ ! -f "$validate_file" ] || [ -L "$validate_file" ]; then
        fail "installer service state must be a regular file: $validate_file"
    fi
    [ "$(stat -c %u "$validate_file")" = 0 ] ||
        fail "installer service state must be owned by root: $validate_file"
    [ "$(stat -c %g "$validate_file")" = 0 ] ||
        fail "installer service state must use root group ownership: $validate_file"
    [ "$(stat -c %a "$validate_file")" = 600 ] ||
        fail "installer service state must use mode 0600: $validate_file"
    grep -qx 'version|1' "$validate_file" ||
        fail "installer service state has an unsupported format: $validate_file"
    for validate_unit in ModemManager.service modemdeck-agent.service; do
        grep -q "^unit|${validate_unit}|" "$validate_file" ||
            fail "installer service state is incomplete: $validate_file"
    done
}

state_status() {
    awk -F'|' '$1 == "status" { print $2; exit }' "$1"
}

mark_state_installed() {
    mark_file=$1
    mark_next="${work_dir}/host-services.installed"
    awk -F'|' '
        $1 == "status" { print "status|installed"; next }
        { print }
    ' "$mark_file" >"$mark_next"
    install -o root -g root -m 0600 "$mark_next" "$mark_file"
}

if [ "$mode" = simple ]; then
    create_private_directory_if_missing "$state_dir"
    if [ -e "$rollback_state_file" ]; then
        validate_service_state "$rollback_state_file"
        [ "$(state_status "$rollback_state_file")" = pending ] ||
            fail "installer rollback state is not pending: $rollback_state_file"
        log "Recovering host services from an interrupted deployment"
        restore_service_state "$rollback_state_file" ||
            fail "could not recover host services; retained $rollback_state_file"
        rm -f -- "$rollback_state_file"
    fi
    if [ -e "$service_state_file" ]; then
        validate_service_state "$service_state_file"
        existing_status=$(state_status "$service_state_file")
        case "$existing_status" in
            installed) ;;
            pending)
                log "Recovering host services from an interrupted installation"
                restore_service_state "$service_state_file" ||
                    fail "could not recover host services; retained $service_state_file"
                rm -f -- "$service_state_file"
                ;;
            *)
                fail "installer service state has invalid status: $existing_status"
                ;;
        esac
    fi

    capture_service_state "$transaction_state" pending
    install -o root -g root -m 0600 "$transaction_state" "$rollback_state_file"
    if [ ! -e "$service_state_file" ]; then
        install -o root -g root -m 0600 "$transaction_state" "$service_state_file"
        baseline_created=true
    fi

    services_changed=true
    log "Handing host modem ownership to the hardware container"
    for managed_unit in ModemManager.service modemdeck-agent.service; do
        unit_is_present "$managed_unit" || continue
        systemctl stop "$managed_unit"
        systemctl disable "$managed_unit" >/dev/null 2>&1 || true
        if ! systemctl mask "$managed_unit"; then
            if [ "$managed_unit" = ModemManager.service ]; then
                fail "could not mask $managed_unit; simple mode cannot safely prevent host modem ownership"
            fi
            warn "$managed_unit is stopped and disabled but its local unit file prevents masking"
            continue
        fi
        case "$(unit_enabled_state "$managed_unit")" in
            masked|masked-runtime) ;;
            *) fail "$managed_unit did not enter a masked state" ;;
        esac
        if unit_is_active "$managed_unit"; then
            fail "$managed_unit remained active after stop"
        fi
    done
    systemctl daemon-reload
fi

if [ "$mode" = simple ]; then
    managed_hardware_id=$(compose ps -q hardware 2>/dev/null || true)
    device_conflicts="${work_dir}/device-conflicts"
    : >"$device_conflicts"
    for process_dir in "${proc_root}"/[0-9]*; do
        [ -d "$process_dir/fd" ] || continue
        process_id=${process_dir##*/}
        if [ -n "$managed_hardware_id" ] &&
            [ -r "$process_dir/cgroup" ] &&
            grep -q "$managed_hardware_id" "$process_dir/cgroup"
        then
            continue
        fi
        for descriptor in "$process_dir"/fd/*; do
            [ -e "$descriptor" ] || [ -L "$descriptor" ] || continue
            descriptor_target=$(readlink "$descriptor" 2>/dev/null || true)
            case "$descriptor_target" in
                "$dev_root"/cdc-wdm*|"$dev_root"/ttyUSB*|"$dev_root"/ttyACM*|\
                "$dev_root"/wwan*|"$dev_root"/mhi_*|"$dev_root"/qcqmi*)
                    process_command=$(tr '\000' ' ' <"$process_dir/cmdline" 2>/dev/null || true)
                    printf '%s|%s|%s\n' \
                        "$process_id" "$descriptor_target" "$process_command" \
                        >>"$device_conflicts"
                    ;;
            esac
        done
    done
    if [ -s "$device_conflicts" ]; then
        cat "$device_conflicts" >&2
        fail "cellular device nodes are still open; refusing conflicting ownership"
    fi
fi

wait_for_healthy() {
    health_service=$1
    health_id=$(compose ps -q "$health_service")
    [ -n "$health_id" ] ||
        fail "Docker Compose did not create service: $health_service"
    container_health_wait "$health_id" "$2" && return 0
    compose logs --tail=150 "$health_service" >&2 || true
    fail "$health_service did not become healthy (status: $health_status)"
}

# Record before Compose runs, since a failed up can leave containers behind.
record_service_update() {
    if [ -n "$2" ]; then
        replaced_services="${replaced_services:+${replaced_services} }${1}"
    else
        created_services="${created_services:+${created_services} }${1}"
    fi
}

# selective_update SERVICE EXISTING_CONTAINER_ID
selective_update() {
    selective_service=$1
    record_service_update "$@"
    compose_started=true
    compose up \
        --detach \
        --no-build \
        --no-deps \
        --force-recreate \
        "$selective_service"
    wait_for_healthy "$selective_service" 60
}

if [ "$remove_cloudflared" = true ]; then
    log "Removing the disabled Cloudflare Tunnel connector"
    record_service_update cloudflared "$existing_cloudflared_id"
    compose_started=true
    previous_compose rm --stop --force cloudflared
fi

if [ "$rebuild_all" = true ]; then
    log "Force-recreating the all-Docker deployment"
    record_service_update hardware "$existing_hardware_id"
    record_service_update api "$existing_api_id"
    record_service_update modemdeck "$existing_web_id"
    if [ "$cloudflare_enabled" = true ]; then
        record_service_update cloudflared "$existing_cloudflared_id"
    fi
    compose_started=true
    set -- --detach --no-build --force-recreate
    [ -n "$previous_container_ids" ] || set -- "$@" --remove-orphans
    compose up "$@"
elif [ -z "$previous_container_ids" ]; then
    log "Starting the all-Docker deployment"
    compose_started=true
    compose up --detach --no-build --remove-orphans
else
    log "Applying selected container updates"
    selected_update=false
    if [ "$update_hardware" = true ]; then
        selected_update=true
        selective_update hardware "$existing_hardware_id"
    fi
    if [ "$update_api" = true ]; then
        selected_update=true
        selective_update api "$existing_api_id"
    fi
    if [ "$update_web" = true ]; then
        selected_update=true
        selective_update modemdeck "$existing_web_id"
    fi
    if [ "$cloudflare_enabled" = true ] &&
        [ "$update_cloudflared" = true ]
    then
        selected_update=true
        selective_update cloudflared "$existing_cloudflared_id"
    fi
    if [ "$git_deployment" != true ] && [ "$update_updater" = true ]; then
        selected_update=true
        selective_update updater "$existing_updater_id"
    fi
    if [ "$selected_update" != true ]; then
        printf '%s\n' 'No running container needs replacement.'
    fi
fi

wait_for_healthy hardware 60
wait_for_healthy api 60
wait_for_healthy modemdeck 60
if [ "$cloudflare_enabled" = true ]; then
    wait_for_healthy cloudflared 60
fi
if [ "$git_deployment" != true ]; then
    wait_for_healthy updater 60
fi

if [ -n "$legacy_cloudflared_id" ] &&
    [ "$(docker inspect --format '{{.State.Running}}' \
        "$legacy_cloudflared_id" 2>/dev/null || true)" = true ]; then
    log "Stopping the superseded manual Cloudflare Tunnel connector"
    docker stop --time 20 "$legacy_cloudflared_id" >/dev/null ||
        warn "the superseded manual connector is still running: $legacy_cloudflared_id"
fi

if [ "$git_deployment" != true ]; then
    # Keep the updater's record of the installed release in step with what
    # this invocation deployed, including a deliberate downgrade.
    find_updater_installed_version ||
        fail "updater state volume is unavailable: $updater_state_volume"
    previous_version="${work_dir}/previous.installed-version"
    if [ -e "$updater_installed_version_file" ]; then
        cp -p -- "$updater_installed_version_file" "$previous_version"
    fi
    printf '%s\n' "$version" >"${updater_installed_version_file}.install"
    chmod 0600 "${updater_installed_version_file}.install"
    version_write_started=true
    mv -f -- "${updater_installed_version_file}.install" \
        "$updater_installed_version_file"
fi

repo_uid=$(stat -c %u "$repo_dir")
repo_gid=$(stat -c %g "$repo_dir")
env_write_started=true
install -o "$repo_uid" -g "$repo_gid" -m 0600 "$env_work" "$env_file"

if [ "$mode" = simple ] && [ "$baseline_created" = true ]; then
    mark_state_installed "$service_state_file"
fi
if [ "$mode" = simple ]; then
    rm -f -- "$rollback_state_file"
fi

installation_complete=true
services_changed=false

log "Installation complete"
printf 'Web UI:         https://%s:%s\n' "$bind_address" "$port"
if [ "$cloudflare_enabled" = true ]; then
    printf '%s\n' 'iOS API:        auto-discovered from Tunnel ingress'
fi
printf 'Hardware mode:  %s\n' "$mode"
printf 'First install:  complete Web Quick Start with the setup code in %s\n' \
    "$setup_code_file"
printf '%s\n' \
    '                to create the administrator account (sudo cat that file).'
printf '%s\n' \
    'Application data, Agent ownership state, ModemManager state, and secrets are persistent.'
