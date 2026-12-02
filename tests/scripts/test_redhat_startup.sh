#!/usr/bin/env bash
# Startup smoke for the Red Hat image with the production 7-server topology.
# Gate is nginx workers starting (or a glibc abort) — not genconf-only.
# Requires a pre-built image: make docker-build OS=redhat (needs OpenResty deps).

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
PROJECT_DIR=$(cd "${SCRIPT_DIR}/../.." &> /dev/null && pwd)
IMAGE="${1:-fme-proxy:redhat-$(head -n1 "${PROJECT_DIR}/VERSION")}"
SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-15}"
CONTAINER_NAME="fme-proxy-redhat-smoke-$$"
FIXTURES_DIR=$(mktemp -d "${PROJECT_DIR}/.redhat-smoke.XXXXXX")

cleanup() {
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    rm -rf "${FIXTURES_DIR}"
}
trap cleanup EXIT

command -v docker >/dev/null || {
    echo "docker is required" >&2
    exit 1
}
command -v openssl >/dev/null || {
    echo "openssl is required to generate smoke-test certificates" >&2
    exit 1
}
command -v python3 >/dev/null || {
    echo "python3 is required to encode the smoke-test JWKS" >&2
    exit 1
}

if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    echo "image not found: ${IMAGE}" >&2
    echo "build first: make docker-build OS=redhat" >&2
    exit 1
fi

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=fme-proxy-smoke" \
    -keyout "${FIXTURES_DIR}/proxy.key" \
    -out "${FIXTURES_DIR}/proxy.crt" >/dev/null 2>&1
cp "${FIXTURES_DIR}/proxy.crt" "${FIXTURES_DIR}/ca.crt"
printf 'smoke:%s\n' "$(openssl passwd -apr1 smoke)" > "${FIXTURES_DIR}/basic.passwd"
printf 'smoke:harness:%s\n' "$(printf '%s' 'smoke:harness:smoke' | openssl md5 | awk '{print $NF}')" \
    > "${FIXTURES_DIR}/digest.passwd"
openssl genrsa -out "${FIXTURES_DIR}/jwt.pem" 2048 >/dev/null 2>&1
python3 - "${FIXTURES_DIR}" <<'PY'
import base64, binascii, json, subprocess, sys
fixtures = sys.argv[1]
modulus = subprocess.check_output(
    ["openssl", "rsa", "-in", f"{fixtures}/jwt.pem", "-noout", "-modulus"],
    stderr=subprocess.DEVNULL,
    text=True,
).strip().split("=", 1)[1]
n = base64.urlsafe_b64encode(binascii.unhexlify(modulus)).rstrip(b"=").decode()
with open(f"{fixtures}/keys.jwks", "w", encoding="utf-8") as fh:
    json.dump({"keys": [{"kty": "RSA", "kid": "smoke", "e": "AQAB", "n": n}]}, fh)
    fh.write("\n")
PY

echo "Build/runtime OpenSSL details for ${IMAGE}:"
docker run --rm --entrypoint /bin/bash "${IMAGE}" -c \
    'export LD_LIBRARY_PATH=/usr/local/lib; /opt/openresty/sbin/nginx -V 2>&1; cat /.openssl-libs.nevra'

# Mirrors the seven-server production shape (proxy_thru on each server).
# Final gate remains a docker run / cluster pod with real upstream + credentials.
docker run -d --name "${CONTAINER_NAME}" \
    -v "${FIXTURES_DIR}:/fixtures:ro" \
    -e HP_PROXIES=plain,tls,mtls,basic,digest,bearer,reverse \
    -e HP_WORKER_PROCESSES=1 \
    -e HP_LOG_LEVEL=info \
    -e HP_plain_PORT=3127 \
    -e HP_plain_PROXY_THRU=127.0.0.1:8888 \
    -e HP_tls_PORT=3128 \
    -e HP_tls_SSL=true \
    -e HP_tls_SSL_CERTIFICATE=/fixtures/proxy.crt \
    -e HP_tls_SSL_PRIVATE_KEY=/fixtures/proxy.key \
    -e HP_tls_PROXY_THRU=127.0.0.1:8888 \
    -e HP_mtls_PORT=3129 \
    -e HP_mtls_SSL=true \
    -e HP_mtls_SSL_CERTIFICATE=/fixtures/proxy.crt \
    -e HP_mtls_SSL_PRIVATE_KEY=/fixtures/proxy.key \
    -e HP_mtls_SSL_CLIENT_CERTIFICATE=/fixtures/ca.crt \
    -e HP_mtls_PROXY_THRU=127.0.0.1:8888 \
    -e HP_basic_PORT=3130 \
    -e HP_basic_AUTH=basic \
    -e HP_basic_AUTH_BASIC_PASSWD=/fixtures/basic.passwd \
    -e HP_basic_PROXY_THRU=127.0.0.1:8888 \
    -e HP_digest_PORT=3132 \
    -e HP_digest_AUTH=digest \
    -e HP_digest_AUTH_DIGEST_PASSWD=/fixtures/digest.passwd \
    -e HP_digest_PROXY_THRU=127.0.0.1:8888 \
    -e HP_bearer_PORT=3131 \
    -e HP_bearer_AUTH=bearer \
    -e HP_bearer_AUTH_BEARER_JWKS=/fixtures/keys.jwks \
    -e HP_bearer_PROXY_THRU=127.0.0.1:8888 \
    -e HP_reverse_PORT=8000 \
    -e HP_reverse_TYPE=REVERSE \
    -e HP_reverse_LOCATIONS=PRESET:fme-stage \
    -e HP_reverse_PROXY_THRU=127.0.0.1:8888 \
    "${IMAGE}" >/dev/null

for ((second = 1; second <= SMOKE_TIMEOUT; second++)); do
    logs=$(docker logs "${CONTAINER_NAME}" 2>&1 || true)
    if printf '%s\n' "${logs}" | grep -Eq \
        'Fatal glibc|malloc\.c:|_int_malloc|malloc\(\):|free\(\):|corrupted|double free|Aborted|SIGABRT'; then
        printf '%s\n' "${logs}" >&2
        echo "glibc abort detected during Red Hat startup" >&2
        exit 1
    fi
    if printf '%s\n' "${logs}" | grep -Eq 'start worker process|start worker processes'; then
        printf '%s\n' "${logs}"
        echo "Red Hat production-topology startup smoke test passed"
        exit 0
    fi
    if [ "$(docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}")" != "true" ]; then
        printf '%s\n' "${logs}" >&2
        echo "container exited before starting an nginx worker" >&2
        exit 1
    fi
    sleep 1
done

docker logs "${CONTAINER_NAME}" >&2 || true
echo "no nginx worker-start message after ${SMOKE_TIMEOUT}s" >&2
exit 1
