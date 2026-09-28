#!/usr/bin/env bash
# A request with no Host header must be forbidden, not abort the Lua thread.
# Mounts the repo's host_access_control.lua over the copy in a built image.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
PROJECT_DIR=$(cd "${SCRIPT_DIR}/../.." &> /dev/null && pwd)
IMAGE="${1:-fme-proxy:redhat-$(head -n1 "${PROJECT_DIR}/VERSION")}"
CONTAINER_NAME="fme-proxy-host-access-$$"
PORT="${PORT:-18083}"
FIXTURES_DIR=$(mktemp -d "${PROJECT_DIR}/.host-access.XXXXXX")

cleanup() {
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    rm -rf "${FIXTURES_DIR}"
}
trap cleanup EXIT

command -v docker >/dev/null || {
    echo "docker is required" >&2
    exit 1
}

cat > "${FIXTURES_DIR}/nginx.conf" << 'EOF'
daemon off;
worker_processes 1;
error_log /dev/stderr info;
pid /tmp/nginx.pid;
events { worker_connections 64; }
http {
    lua_package_path "/opt/openresty/lua/?.lua;;";
    access_log /dev/stdout;
    server {
        listen 8080;
        location / {
            access_by_lua_block {
                require("host_access_control").fail_if_host_not_allowed({"allowed.example:443"})
            }
            content_by_lua_block {
                ngx.say("ok")
            }
        }
    }
}
EOF

docker run -d --name "${CONTAINER_NAME}" \
    -p "127.0.0.1:${PORT}:8080" \
    -v "${FIXTURES_DIR}/nginx.conf:/etc/nginx/nginx.conf:ro" \
    -v "${PROJECT_DIR}/lua/host_access_control.lua:/opt/openresty/lua/host_access_control.lua:ro" \
    --entrypoint /opt/openresty/sbin/nginx \
    -e LD_LIBRARY_PATH=/usr/local/lib \
    "${IMAGE}" -c /etc/nginx/nginx.conf >/dev/null

for _ in 1 2 3 4 5 6 7 8 9 10; do
    if python3 -c "import socket; s=socket.create_connection(('127.0.0.1', ${PORT}), 1); s.close()" 2>/dev/null; then
        break
    fi
    sleep 0.3
done

python3 - "${PORT}" << 'PY'
import socket, sys
port = int(sys.argv[1])

def send(payload):
    s = socket.create_connection(("127.0.0.1", port), 3)
    s.sendall(payload)
    data = b""
    s.settimeout(3)
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
    except TimeoutError:
        pass
    s.close()
    return data

# HTTP/1.1 with no Host is rejected by nginx itself (400) before Lua.
# HTTP/1.0 may omit Host and does reach the whitelist check.
missing = send(b"GET / HTTP/1.0\r\n\r\n")
allowed = send(b"GET / HTTP/1.1\r\nHost: allowed.example:443\r\n\r\n")
status = lambda raw: raw.split(b"\r\n", 1)[0].decode()
print("missing-host:", status(missing))
print("allowed-host:", status(allowed))
if b"403" not in missing.split(b"\r\n", 1)[0]:
    sys.exit("missing Host should be forbidden")
if b"200" not in allowed.split(b"\r\n", 1)[0]:
    sys.exit("allowed Host should pass")
PY

logs=$(docker logs "${CONTAINER_NAME}" 2>&1 || true)
if printf '%s\n' "${logs}" | grep -q "bad argument #1 to 'find'"; then
    echo "lua thread aborted on a nil Host header" >&2
    printf '%s\n' "${logs}" >&2
    exit 1
fi

echo "host access control: missing Host is forbidden, allowed Host passes"
