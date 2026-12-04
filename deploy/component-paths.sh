# shellcheck shell=sh
#
# The one map from a repository path to the component images whose build
# consumes it. install.sh (--git selective rebuilds) and
# deploy/release-image-plan.sh (release build/retain plan) both source this
# file. Each rule follows the component's Dockerfile COPY instructions, its
# build context's .dockerignore, and the Go packages its binary imports
# (deploy/tests/component-paths-test.sh checks the imports).

# modemdeck_path_affects COMPONENT PATH
# Succeeds when PATH is a build input of COMPONENT (api, web, updater, or
# hardware); fails otherwise.
modemdeck_path_affects() {
    mpa_component=$1
    mpa_path=$2
    case "$mpa_path" in
        .DS_Store|*/.DS_Store|*_test.go)
            return 1
            ;;
    esac
    case "$mpa_component" in
        api)
            case "$mpa_path" in
                Dockerfile|.dockerignore|LICENSE|NOTICE.md|THIRD_PARTY_NOTICES.md|\
                go.mod|go.sum|scripts/docker-entrypoint.sh|scripts/collect-go-licenses.sh|\
                third_party/audio/*|cmd/modemdeck/*.go)
                    return 0
                    ;;
                internal/ota/*)
                    return 1
                    ;;
                internal/*)
                    return 0
                    ;;
            esac
            ;;
        web)
            case "$mpa_path" in
                Dockerfile|.dockerignore|LICENSE|NOTICE.md|THIRD_PARTY_NOTICES.md|\
                scripts/nginx-entrypoint.sh|scripts/build-audio-core.mjs|\
                scripts/audio-core/*|internal/audiocore/native/*|third_party/audio/*|\
                web/index.html|web/nginx.conf|web/package.json|web/package-lock.json|\
                web/.npmrc|web/THIRD_PARTY_NOTICES.md|web/tsconfig.json|\
                web/tsconfig.typescript7.json|web/vite.config.ts|web/public/*|web/src/*)
                    return 0
                    ;;
            esac
            ;;
        updater)
            case "$mpa_path" in
                Dockerfile|.dockerignore|LICENSE|NOTICE.md|THIRD_PARTY_NOTICES.md|\
                go.mod|go.sum|third_party/audio/LICENSES.txt|scripts/collect-go-licenses.sh|\
                cmd/modemdeck-updater/*.go|internal/ota/*|internal/updatecheck/*|\
                internal/jsonrequest/*)
                    return 0
                    ;;
            esac
            ;;
        hardware)
            case "$mpa_path" in
                agent/README.md)
                    return 1
                    ;;
                hardware/Dockerfile|hardware/Dockerfile.dockerignore|hardware/bin/*|\
                hardware/dbus/*|hardware/ownership/*|agent/*|LICENSE|NOTICE.md|\
                THIRD_PARTY_NOTICES.md|scripts/collect-go-licenses.sh)
                    return 0
                    ;;
            esac
            ;;
        *)
            printf 'unknown image component: %s\n' "$mpa_component" >&2
            return 2
            ;;
    esac
    return 1
}
