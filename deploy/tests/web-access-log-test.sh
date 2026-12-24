#!/bin/sh

# Serves requests with the pinned nginx image and web/nginx.conf, then reads the
# access log an operator sees in `docker logs`.

set -eu

tests_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "${tests_dir}/../.." && pwd)
test_root=$(mktemp -d)

cleanup() {
    rm -rf -- "$test_root"
}
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'web-access-log-test: %s\n' "$*" >&2
    cat "${test_root}/access.log" >&2
    exit 1
}

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -keyout "${test_root}/modemdeck-web-key.pem" \
    -out "${test_root}/modemdeck-web-cert.pem" 2>/dev/null
printf 'listen 7575 default_server;\n' >"${test_root}/modemdeck-origin-7575.conf"
printf 'listen 7576 default_server;\n' >"${test_root}/modemdeck-origin-7576.conf"
: >"${test_root}/modemdeck-http3.conf"
chmod 0755 "$test_root"
chmod 0644 "$test_root"/*

docker run --rm --network none \
    --mount type=bind,source="${repo_dir}/web/nginx.conf",target=/etc/nginx/nginx.conf,readonly \
    --mount type=bind,source="$test_root",target=/fixture,readonly \
    --entrypoint /bin/sh \
    "$(sed -n 's/^ARG NGINX_IMAGE=//p' "${repo_dir}/Dockerfile")" \
    -ec '
        cp /fixture/modemdeck-* /tmp/
        nginx
        wget -q -O /dev/null -U probe-agent \
            --header "Referer: https://deck.test/messages?peer=%2B15550100&q=referer-words" \
            --header "X-Forwarded-For: 192.0.2.7" \
            "http://127.0.0.1:7576/messages?peer=%2B15550100&q=search-words"
        wget -q -O /dev/null -U plain-agent \
            --header "Referer: https://deck.test/contacts" \
            http://127.0.0.1:7576/contacts
    ' >"${test_root}/access.log" 2>/dev/null

if grep -Eq '15550100|search-words|referer-words' "${test_root}/access.log"; then
    fail "the access log contains a query string"
fi
# Path, status, referring page, client and forwarded address stay in the log.
grep -Eq '"GET /messages HTTP/1\.1" 200 [0-9]+ "https://deck\.test/messages" "probe-agent" "192\.0\.2\.7"$' \
    "${test_root}/access.log" || fail "the access log lost request details"
grep -Eq '"GET /contacts HTTP/1\.1" 200 [0-9]+ "https://deck\.test/contacts" "plain-agent" "-"$' \
    "${test_root}/access.log" || fail "a request without a query is not logged unchanged"

printf '%s\n' "web-access-log-test: ok"
