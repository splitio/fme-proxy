#!/bin/bash

set -e

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
PROJECT_DIR=$(cd "$(dirname "${SCRIPT_DIR}")/.." &> /dev/null && pwd)
GENCONF="${PROJECT_DIR}/scripts/genconf.sh"

# Test cases

function test_defaults_and_simple_server() {

    local conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 bash "${GENCONF}")
    assert_eq "$(_get_prop "${conf}" "daemon")" "off" "unexpected daemon"
    assert_eq "$(_get_prop "${conf}" "worker_processes")" "4" "unexpected worker_processes"
    assert_eq "$(_get_prop "${conf}" "error_log")" "/var/log/nginx/error.log info" "unexpected error_log"
    assert_eq "$(_get_prop "${conf}" "pid")" "/var/run/nginx/nginx.pid" "unexpected pid"

    local events=$(_get_section "${conf}" "events")
    assert_eq "$(_get_prop "${events}" "worker_connections")" "1024" "unexpected worker_connections"

    local http=$(_get_section "${conf}" "http")
    assert_eq "$(_get_prop "${http}" "include")" "/opt/openresty/conf/mime.types" "unexpected mime.types"
    assert_eq "$(_get_prop "${http}" "default_type")"  "application/octet-stream" "unexpected default_type"
    assert_eq "$(_get_prop "${http}" "access_log")" "/var/log/nginx/access.log extended" "unexpected access_log"
    assert_contain "${http}" "log_format extended" "missing extended log_format"
    assert_contain "${http}" "br=\$upstream_bytes_received" "extended log_format lacks tunnel bytes received"
    assert_not_contain "${http}" "proxy_connect_" "extended log_format uses proxy_connect variables"
    assert_not_contain "${http}" "\$connect_addr" "extended log_format uses proxy_connect variables"
    assert_eq "$(_get_prop "${http}" "client_body_temp_path")" "/tmp/client_body_temp" "unexpected client_body_temp_path"
    assert_eq "$(_get_prop "${http}" "proxy_temp_path")" "/tmp/proxy_temp" "unexpected proxy_temp_path"
    assert_eq "$(_get_prop "${http}" "fastcgi_temp_path")" "/tmp/fastcgi_temp" "unexpected fastcgi_temp_path"
    assert_eq "$(_get_prop "${http}" "uwsgi_temp_path")" "/tmp/uwsgi_temp" "unexpected uwsgi_temp_path"
    assert_eq "$(_get_prop "${http}" "scgi_temp_path")" "/tmp/scgi_temp" "unexpected scgi_temp_path"
    assert_eq "$(_get_prop "${http}" "lua_package_path")" "\"/etc/nginx/lua/?.lua;/opt/openresty/lua/?.lua;;\"" "unexpected scgi_temp_path"

    local lua_init_block=$(_get_section "${http}" "init_by_lua_block")
    assert_contain "$(_get_prop "${lua_init_block}" "require")" "\"host_access_control\"" "missing whitelist validation module"
    assert_contain "$(_get_prop "${lua_init_block}" "require")" "\"host_whitelist_p1\"" "missing whitelist for server1"

    local version="$(_get_named_section "${http}" "server" "version")"
    assert_eq "$(_get_prop "${version}" "listen")" "8080" "unexpected listen"

    local version_location="$(_get_section "${version}" "location /version")"
    assert_eq "$(_get_prop "${version_location}" "default_type")"  "text/plain" "unexpected default_type in version location"
    assert_eq "$(_get_inline_section "${version_location}" "content_by_lua_block")" "ngx.say(\"$(head -n1 "${PROJECT_DIR}/VERSION")\")" "unexpected version content block"

    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "listen")" "3128" "unexpected port"
    assert_eq "$(_get_prop "${p1}" "resolver")" "8.8.8.8 ipv6=off" "unexpected resolver"
    assert_true "$(_property_exists "${p1}" "tunnel_pass")" "tunnel_pass directive not present"
    assert_eq "$(_get_prop "${p1}" "tunnel_connect_timeout")" "10s" "unexpected connect timeout"
    assert_eq "$(_get_prop "${p1}" "tunnel_read_timeout")" "120s" "unexpected read timeout"
    assert_eq "$(_get_prop "${p1}" "tunnel_send_timeout")" "120s" "unexpected send timeout"
    assert_true "$(_property_exists "${http}" "map \$request_port \$fme_allow_port_p1")" "missing port allow map"
    assert_contain "${http}" "80 1;"
    assert_contain "${http}" "443 1;"

    local p1_access="$(_get_section "${p1}" "access_by_lua_block")"
    assert_contain "${p1_access}" "local allowed_hosts = require \"host_whitelist_p1\".whitelist;"
    assert_contain "${p1_access}" "require \"host_access_control\".fail_if_host_not_allowed(allowed_hosts)"
    assert_false "$(_property_exists "${p1}" "location /")" "empty location / would answer CONNECT with 405"
}

function test_proxy_thru_omits_tunnel_pass() {
    local conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 \
        HP_p1_PROXY_THRU=fme-forward-proxy-outgoing:3128 \
        bash "${GENCONF}")
    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "proxy_thru")" "fme-forward-proxy-outgoing:3128" "unexpected proxy_thru"
    assert_false "$(_property_exists "${p1}" "tunnel_pass")" "front door must not tunnel_pass"
    assert_false "$(_property_exists "${p1}" "proxy_connect")" "proxy_connect must be gone"
    assert_false "$(_property_exists "${p1}" "location /")" "empty location / would answer CONNECT with 405"
}

function test_proxy_thru_restricts_connect_ports() {
    local conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 \
        HP_p1_PROXY_THRU=next:3128 \
        HP_p1_ALLOWED_TARGET_PORTS=443,8443 \
        bash "${GENCONF}")
    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_true "$(_property_exists "${http}" "map \$request_port \$fme_allow_port_p1")" "missing port allow map on PROXY_THRU server"
    assert_contain "${http}" "8443 1;"
    assert_not_contain "${http}" " 80 1;" "default ports must not be allowed when ALLOWED_TARGET_PORTS is set"
    assert_contain "${p1}" "if (\$fme_allow_port_p1 != 1)" "PROXY_THRU server must check CONNECT target ports"
}

function test_proxy_thru_ssl_block() {
    local conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 \
        HP_p1_PROXY_THRU=next:3128 \
        HP_p1_PROXY_THRU_SSL=true \
        HP_p1_PROXY_THRU_CA_CERT=/fixtures/ca.crt \
        bash "${GENCONF}")
    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "proxy_thru_ssl_verify_cert")" "/fixtures/ca.crt" "proxy_thru ssl cert was not rendered"
}

function test_forward_proxy_and_target_verification_are_independent() {
    # PROXY_THRU_SSL validates the forward proxy; LOCATIONS_SSL_VERIFICATION_CERT
    # validates the target. One must never switch the other on.
    local conf http r1

    # forward proxy check on a forward server
    conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 HP_p1_PROXY_THRU=next:3128 \
        HP_p1_PROXY_THRU_SSL=true HP_p1_PROXY_THRU_CA_CERT=/fixtures/ca.crt \
        bash "${GENCONF}")
    http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_true "$(_property_exists "${p1}" "proxy_thru_ssl")" "forward: proxy_thru_ssl not rendered"
    assert_true "$(_property_exists "${p1}" "proxy_thru_ssl_verify")" "forward: proxy_thru_ssl_verify not rendered"
    assert_eq "$(_get_prop "${p1}" "proxy_thru_ssl_verify_cert")" "/fixtures/ca.crt" "forward: proxy CA not rendered"
    assert_false "$(_property_exists "${p1}" "proxy_ssl_verify")" "forward: PROXY_THRU_SSL must not verify a target"

    # forward proxy check on a reverse server, no target verification
    conf=$(HP_PROXIES=r1 HP_r1_TYPE=REVERSE HP_r1_PORT=8080 \
        RP_PRESETS_PATH="${PROJECT_DIR}/rplocations" HP_r1_LOCATIONS="PRESET:fme" \
        HP_r1_PROXY_THRU=next:3128 HP_r1_PROXY_THRU_SSL=true \
        HP_r1_PROXY_THRU_CA_CERT=/fixtures/ca.crt \
        bash "${GENCONF}")
    assert_contain "${conf}" "proxy_thru_ssl_verify_cert /fixtures/ca.crt" "reverse: proxy CA not rendered"
    assert_contain "${conf}" "proxy_thru_ssl_verify;" "reverse: proxy_thru_ssl_verify not rendered"
    assert_not_contain "${conf}" "proxy_ssl_verify" "reverse: PROXY_THRU_SSL must not verify the target"
    assert_not_contain "${conf}" "proxy_ssl_trusted_certificate" "reverse: PROXY_THRU_SSL must not set a target CA"

    # target check only, no forward proxy
    conf=$(HP_PROXIES=r1 HP_r1_TYPE=REVERSE HP_r1_PORT=8080 \
        RP_PRESETS_PATH="${PROJECT_DIR}/rplocations" HP_r1_LOCATIONS="PRESET:fme" \
        HP_r1_LOCATIONS_SSL_VERIFICATION_CERT=/fixtures/target-ca.crt \
        bash "${GENCONF}")
    http=$(_get_section "${conf}" "http")
    r1="$(_get_named_section "${http}" "server" "r1")"
    assert_eq "$(_get_prop "${r1}" "proxy_ssl_verify")" "on" "target: proxy_ssl_verify not rendered"
    assert_eq "$(_get_prop "${r1}" "proxy_ssl_trusted_certificate")" "/fixtures/target-ca.crt" "target: target CA not rendered"
    assert_not_contain "${conf}" "proxy_thru_ssl" "target: LOCATIONS_SSL_VERIFICATION_CERT must not enable forward proxy TLS"
}

function test_allow_all_targets_omits_host_whitelist() {
    local conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 HP_p1_ALLOWED_TARGETS='*' bash "${GENCONF}")
    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_false "$(_property_exists "${p1}" "access_by_lua_block")" "allow-all server must not check a host list"
    assert_false "$(_property_exists "${http}" "init_by_lua_block")" "allow-all server must not require a host list"
    assert_true "$(_property_exists "${p1}" "tunnel_pass")" "allow-all server still tunnel_passes"

    local lua_dir
    lua_dir=$(mktemp -d)
    HP_PROXIES=p1 HP_p1_ALLOWED_TARGETS='*' HP_p1_ALLOWED_TARGET_PORTS=9999 \
        LUA_OUTPUT_PATH="${lua_dir}" bash "${PROJECT_DIR}/scripts/genallowlists.sh"
    assert_eq "$(find "${lua_dir}" -type f | wc -l | tr -d ' ')" "0" "allow-all wrote a host whitelist"
    rm -rf "${lua_dir}"
}

function test_get_var_preserves_glob() {
    # shellcheck disable=SC1091
    source "${PROJECT_DIR}/scripts/commons.sh"
    HP_p1_ALLOWED_TARGETS='*'
    assert_eq "$(get_var p1 ALLOWED_TARGETS)" "*" "get_var expanded ALLOWED_TARGETS"
}

function test_connect_data_timeout_override() {

    local conf=$(HP_PROXIES=p1,p2 \
        HP_p1_PORT=3128 \
        HP_p1_CONNECT_DATA_TIMEOUT=300 \
        HP_p2_PORT=3129 \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    local p2="$(_get_named_section "${http}" "server" "p2")"
    assert_eq "$(_get_prop "${p1}" "tunnel_read_timeout")" "300s" "unexpected overridden read timeout"
    assert_eq "$(_get_prop "${p1}" "tunnel_send_timeout")" "300s" "unexpected overridden send timeout"
    assert_eq "$(_get_prop "${p2}" "tunnel_read_timeout")" "120s" "unexpected default read timeout"
    assert_eq "$(_get_prop "${p2}" "tunnel_send_timeout")" "120s" "unexpected default send timeout"
}

function test_connect_data_timeout_with_proxy_thru() {

    local conf=$(HP_PROXIES=p1,p2 \
        HP_p1_PORT=3128 HP_p1_PROXY_THRU=next:3128 HP_p1_CONNECT_DATA_TIMEOUT=300 \
        HP_p2_PORT=3129 HP_p2_PROXY_THRU=next:3128 \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    local p2="$(_get_named_section "${http}" "server" "p2")"
    assert_eq "$(_get_prop "${p1}" "proxy_thru_data_timeout")" "300s" "unexpected overridden proxy_thru data timeout"
    assert_eq "$(_get_prop "${p2}" "proxy_thru_data_timeout")" "120s" "unexpected default proxy_thru data timeout"
    assert_eq "$(_get_prop "${p1}" "tunnel_read_timeout")" "" "tunnel_read_timeout must not be set on a PROXY_THRU server"

    local err rc=0
    err=$(HP_PROXIES=p1 HP_p1_PORT=3128 HP_p1_PROXY_THRU=next:3128 HP_p1_CONNECT_DATA_TIMEOUT=300 \
        bash "${GENCONF}" 2>&1 > /dev/null) || rc=$?
    assert_eq "${rc}" "0" "CONNECT_DATA_TIMEOUT on a PROXY_THRU server must not abort"
    assert_eq "${err}" "" "CONNECT_DATA_TIMEOUT on a PROXY_THRU server must not warn"

    rc=0
    HP_PROXIES=p1 HP_p1_PORT=3128 HP_p1_PROXY_THRU=next:3128 HP_p1_CONNECT_DATA_TIMEOUT=abc \
        bash "${GENCONF}" > /dev/null 2>&1 || rc=$?
    assert_eq "${rc}" "103" "invalid CONNECT_DATA_TIMEOUT must be rejected on PROXY_THRU servers too"
}

function test_connect_data_timeout_rejects_invalid_values() {

    local value rc
    for value in 300s 5m 0 -1 abc "300; x" -n -e -E; do
        rc=0
        HP_PROXIES=p1 HP_p1_PORT=3128 HP_p1_CONNECT_DATA_TIMEOUT="${value}" \
            bash "${GENCONF}" > /dev/null 2>&1 || rc=$?
        assert_eq "${rc}" "103" "CONNECT_DATA_TIMEOUT='${value}' must be rejected"
    done
}

function test_access_log_format() {

    local conf=$(HP_PROXIES=p1 HP_p1_PORT=3128 HP_ACCESS_LOG_FORMAT=combined bash "${GENCONF}")
    local http=$(_get_section "${conf}" "http")
    assert_eq "$(_get_prop "${http}" "access_log")" "/var/log/nginx/access.log combined" "unexpected access_log"

    local rc=0
    HP_PROXIES=p1 HP_p1_PORT=3128 HP_ACCESS_LOG_FORMAT=bogus bash "${GENCONF}" > /dev/null 2>&1 || rc=$?
    assert_eq "${rc}" "104" "invalid HP_ACCESS_LOG_FORMAT must be rejected"

    # forward servers tunnelling through proxy_thru log its tunnel fields
    conf=$(HP_PROXIES=p1,p2 HP_p1_PORT=3128 HP_p2_PORT=3129 HP_p2_PROXY_THRU=next:3128 bash "${GENCONF}")
    assert_contain "${conf}" "log_format extended_thru" "extended_thru log_format missing"
    assert_contain "${conf}" "connect_addr=\$proxy_thru_addr connect_t=\$proxy_thru_connect_time" "extended_thru must use the proxy_thru variables"
    local p1=$(awk '/# p1$/{s=1} /# p2$/{s=0} s' <<< "${conf}")
    local p2=$(awk '/# p2$/{s=1} s' <<< "${conf}")
    assert_not_contain "${p1}" "extended_thru" "plain forward server must keep the http-level access_log"
    assert_contain "${p2}" "access_log /var/log/nginx/access.log extended_thru;" "proxy_thru forward server must log with extended_thru"

    # combined has no tunnel fields to swap
    conf=$(HP_PROXIES=p2 HP_p2_PORT=3129 HP_p2_PROXY_THRU=next:3128 HP_ACCESS_LOG_FORMAT=combined bash "${GENCONF}")
    assert_not_contain "${conf}" "access_log /var/log/nginx/access.log extended_thru;" "combined must not switch proxy_thru servers to extended_thru"
}

function test_invalid_config_aborts() {

    # each case used to log an error and still emit a server: no auth, or
    # direct egress instead of the forward proxy
    local rc err
    local -a cases=(
        "120|invalid AUTH|HP_p1_AUTH=kerberos"
        "121|basic auth without AUTH_BASIC_PASSWD|HP_p1_AUTH=basic"
        "122|digest auth without AUTH_DIGEST_PASSWD|HP_p1_AUTH=digest"
        "123|bearer auth without AUTH_BEARER_JWKS|HP_p1_AUTH=bearer"
        "130|PROXY_THRU_SSL without PROXY_THRU_CA_CERT|HP_p1_PROXY_THRU=next:3128 HP_p1_PROXY_THRU_SSL=true"
        "102|invalid TYPE|HP_p1_TYPE=SIDEWAYS"
    )

    local c expected what vars
    for c in "${cases[@]}"; do
        IFS='|' read -r expected what vars <<< "${c}"
        rc=0
        err=$(env HP_PROXIES=p1 HP_p1_PORT=3128 ${vars} bash "${GENCONF}" 2>&1 > /dev/null) || rc=$?
        assert_eq "${rc}" "${expected}" "${what} must abort"
        assert_contain "${err}" "Aborting" "${what} must say why it aborted"
    done

    # reverse servers
    rc=0
    err=$(HP_PROXIES=r1 HP_r1_TYPE=REVERSE HP_r1_PORT=8080 HP_r1_PROXY_THRU=next:3128 \
        HP_r1_PROXY_THRU_SSL=true HP_r1_LOCATIONS="PRESET:nonexistent" \
        bash "${GENCONF}" 2>&1 > /dev/null) || rc=$?
    assert_eq "${rc}" "130" "reverse: PROXY_THRU_SSL without PROXY_THRU_CA_CERT must abort"

    rc=0
    err=$(HP_PROXIES=r1 HP_r1_TYPE=REVERSE HP_r1_PORT=8080 HP_r1_LOCATIONS="CUSTOM:/nonexistent.jsonl" \
        bash "${GENCONF}" 2>&1 > /dev/null) || rc=$?
    assert_eq "${rc}" "151" "reverse: missing locations file must abort"
    assert_contain "${err}" "/nonexistent.jsonl" "reverse: missing locations file must be named"

    rc=0
    err=$(HP_PROXIES=r1 HP_r1_TYPE=REVERSE HP_r1_PORT=8080 HP_r1_LOCATIONS="FTP:x" \
        bash "${GENCONF}" 2>&1 > /dev/null) || rc=$?
    assert_eq "${rc}" "150" "reverse: unknown location scheme must abort"
    assert_contain "${err}" "unknown scheme 'FTP'" "reverse: unknown location scheme must be named"
}

function test_mtls() {

    local conf=$(HP_PROXIES=p1 \
        HP_p1_PORT=3128 \
        HP_p1_SSL=true \
        HP_p1_SSL_CERTIFICATE=cert.crt \
        HP_p1_SSL_PRIVATE_KEY=pk.key \
        HP_p1_SSL_CLIENT_CERTIFICATE=client_cert.crt \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "listen")" "3128 ssl" "unexpected port or (lack of) ssl directive"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate")" "cert.crt" "unexpected server certificate"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate_key")" "pk.key" "unexpected server certificate key"
    assert_eq "$(_get_prop "${p1}" "ssl_session_cache")" "shared:SSL:1m" "unexpected ssl session cache"
    assert_eq "$(_get_prop "${p1}" "ssl_verify_client")" "on" "unexpected ssl_verify_client value"
    assert_eq "$(_get_prop "${p1}" "ssl_client_certificate")" "client_cert.crt" "unexpected client cert"
}

function test_tls_basic_auth() {

    local conf=$(HP_PROXIES=p1 \
        HP_p1_PORT=3128 \
        HP_p1_SSL=true \
        HP_p1_SSL_CERTIFICATE=cert.crt \
        HP_p1_SSL_PRIVATE_KEY=pk.key \
        HP_p1_AUTH=basic \
        HP_p1_AUTH_BASIC_PASSWD="pepe.passwd" \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "listen")" "3128 ssl" "unexpected port or (lack of) ssl directive"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate")" "cert.crt" "unexpected server certificate"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate_key")" "pk.key" "unexpected server certificate key"
    assert_eq "$(_get_prop "${p1}" "ssl_session_cache")" "shared:SSL:1m" "unexpected ssl session cache"
    assert_eq "$(_get_prop "${p1}" "auth_basic")" "\"harness\"" "unexpected realm for basic auth"
    assert_eq "$(_get_prop "${p1}" "auth_basic_user_file")" "pepe.passwd" "unexpected basic auth passwd file"
    assert_eq "$(_get_prop "${p1}" "rewrite_by_lua_file")" "/opt/openresty/lua/proxy_auth_basic.lua" "unexpected header rewrite file"
}

function test_plain_digest_auth() {

    local conf=$(HP_PROXIES=p1 \
        HP_p1_PORT=3128 \
        HP_p1_AUTH=digest \
        HP_p1_AUTH_DIGEST_PASSWD="pepe2.passwd" \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "listen")" "3128" "unexpected port or (lack of) ssl directive"
    assert_eq "$(_get_prop "${p1}" "auth_digest")" "\"harness\"" "unexpected realm for basic auth"
    assert_eq "$(_get_prop "${p1}" "auth_digest_user_file")" "pepe2.passwd" "unexpected basic auth passwd file"
    assert_eq "$(_get_prop "${p1}" "rewrite_by_lua_file")" "/opt/openresty/lua/proxy_auth_digest.lua" "unexpected header rewrite file"
}

function test_tls_bearer_auth() {

    local conf=$(HP_PROXIES=p1 \
        HP_p1_PORT=3128 \
        HP_p1_SSL=true \
        HP_p1_SSL_CERTIFICATE=cert.crt \
        HP_p1_SSL_PRIVATE_KEY=pk.key \
        HP_p1_AUTH=bearer \
        HP_p1_AUTH_BEARER_JWKS="my.jwks" \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "listen")" "3128 ssl" "unexpected port or (lack of) ssl directive"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate")" "cert.crt" "unexpected server certificate"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate_key")" "pk.key" "unexpected server certificate key"
    assert_eq "$(_get_prop "${p1}" "ssl_session_cache")" "shared:SSL:1m" "unexpected ssl session cache"
    assert_eq "$(_get_prop "${p1}" "auth_jwt")" "\"all\"" "unexpected valule for jwt auth"
    assert_eq "$(_get_prop "${p1}" "auth_jwt_key_file")" "my.jwks" "unexpected basic auth jwks file"
    assert_eq "$(_get_prop "${p1}" "rewrite_by_lua_file")" "/opt/openresty/lua/proxy_auth_bearer.lua" "unexpected header rewrite file"
}

function test_reverse_proxy() {

    local conf=$(HP_PROXIES=p1 \
        RP_PRESETS_PATH="${PROJECT_DIR}/rplocations" \
        HP_p1_PORT=3128 \
        HP_p1_SSL=true \
        HP_p1_SSL_CERTIFICATE=cert.crt \
        HP_p1_SSL_PRIVATE_KEY=pk.key \
        HP_p1_TYPE=REVERSE \
        HP_p1_LOCATIONS="PRESET:fme" \
        HP_p1_LOCATIONS_SSL_VERIFICATION_CERT="ca.crt" \
        bash "${GENCONF}")

    local http=$(_get_section "${conf}" "http")
    local p1="$(_get_named_section "${http}" "server" "p1")"
    assert_eq "$(_get_prop "${p1}" "listen")" "3128 ssl" "unexpected port or (lack of) ssl directive"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate")" "cert.crt" "unexpected server certificate"
    assert_eq "$(_get_prop "${p1}" "ssl_certificate_key")" "pk.key" "unexpected server certificate key"
    assert_eq "$(_get_prop "${p1}" "ssl_session_cache")" "shared:SSL:1m" "unexpected ssl session cache"
    assert_eq "$(_get_prop "${p1}" "proxy_ssl_verify")" "on" "unexpected ssl verify value"
    assert_eq "$(_get_prop "${p1}" "proxy_ssl_trusted_certificate")" "ca.crt" "unexpected proxy ssl trusted cert"

    local sdk="$(_get_section "${http}" 'location "/fme/sdk"')"
    assert_eq "$(_get_prop "${sdk}" "rewrite")" '^/fme/sdk(.*)$ $1 break' "unexpected rewrite"
    assert_eq "$(_get_prop "${sdk}" "proxy_ssl_server_name")" 'on' "unexpected proxy_ssl_server_name"
    assert_eq "$(_get_prop "${sdk}" "proxy_read_timeout")" '30s' "unexpected proxy read timeout"
    assert_eq "$(_get_prop "${sdk}" "proxy_pass")" 'https://sdk.split.io' "unexpected proxy_pass"

    local events="$(_get_section "${http}" 'location "/fme/events"')"
    assert_eq "$(_get_prop "${events}" "rewrite")" '^/fme/events(.*)$ $1 break' "unexpected rewrite"
    assert_eq "$(_get_prop "${events}" "proxy_ssl_server_name")" 'on' "unexpected proxy_ssl_server_name"
    assert_eq "$(_get_prop "${events}" "proxy_read_timeout")" '30s' "unexpected proxy read timeout"
    assert_eq "$(_get_prop "${events}" "proxy_pass")" 'https://events.split.io' "unexpected proxy_pass"


    local auth="$(_get_section "${http}" 'location "/fme/auth"')"
    assert_eq "$(_get_prop "${auth}" "rewrite")" '^/fme/auth(.*)$ $1 break' "unexpected rewrite"
    assert_eq "$(_get_prop "${auth}" "proxy_ssl_server_name")" 'on' "unexpected proxy_ssl_server_name"
    assert_eq "$(_get_prop "${auth}" "proxy_read_timeout")" '30s' "unexpected proxy read timeout"
    assert_eq "$(_get_prop "${auth}" "proxy_pass")" 'https://auth.split.io' "unexpected proxy_pass"


    local streaming="$(_get_section "${http}" 'location "/fme/streaming"')"
    assert_eq "$(_get_prop "${streaming}" "rewrite")" '^/fme/streaming(.*)$ $1 break' "unexpected rewrite"
    assert_eq "$(_get_prop "${streaming}" "proxy_ssl_server_name")" 'on' "unexpected proxy_ssl_server_name"
    assert_eq "$(_get_prop "${streaming}" "proxy_read_timeout")" '120s' "unexpected proxy read timeout"
    assert_eq "$(_get_prop "${streaming}" "proxy_buffering")" 'off' "unexpected proxy read timeout"
    assert_eq "$(_get_prop "${streaming}" "proxy_pass")" 'https://streaming.split.io' "unexpected proxy_pass"


    local telemetry="$(_get_section "${http}" 'location "/fme/telemetry"')"
    assert_eq "$(_get_prop "${telemetry}" "rewrite")" '^/fme/telemetry(.*)$ $1 break' "unexpected rewrite"
    assert_eq "$(_get_prop "${telemetry}" "proxy_ssl_server_name")" 'on' "unexpected proxy_ssl_server_name"
    assert_eq "$(_get_prop "${telemetry}" "proxy_read_timeout")" '30s' "unexpected proxy read timeout"
    assert_eq "$(_get_prop "${telemetry}" "proxy_pass")" 'https://telemetry.split.io' "unexpected proxy_pass"


}

# Internal config parsing functions

function _get_section() {
    local context="${1}"
    local section="${2}"

    awk -v section"=${section} {" \
        'BEGIN { nested=0; }
        $0 ~ section {s=1; nested=1; next}
        $0 ~ /\{/ && s == 1 { nested++; }
        $0 ~ /\}/ { nested--; if (nested == 0) { s=0; } }
        s == 1 && nested > 0
' <<< "${context}"
}

function _get_named_section() {
    local context="${1}"
    local section="${2}"
    local name="${3}"

    # nested: numeric count of nested blocks (between curly braces)
    # n: numeric bool representing whether the name of this section matches the input name
    # s: numeric bool representing whether the current section matches the input one
    awk -v section"=${section} {" -v name="# ${name}" \
        'BEGIN { nested=0; s=0; n=0; }
        $0 ~ /\{/ && n > 0 { nested++; }
        $0 ~ /\}/ {
            if (n == 1) { nested--; }
            if (nested == 0) { s=0; n=0; }
        }
        s == 1 && n == 1 && nested > 0
        $0 ~ name {n=1}
        $0 ~ section {s=1}
        ' <<< "${context}"
}

function _get_inline_section() {
    local context="${1}"
    local section="${2}"

    awk -v re="[[:space:]]*${section}[[:space:]]*{" \
        '$0 ~ re {
            sub(re, "");
            sub(/[[:space:]]*\};{0,1}/, "")
            gsub(/^[ \t]+/,"",$0);
            gsub(/[ \t]+$/,"",$0);
            print $0;
        }' <<< "${context}"
}

function _get_prop() {
    local section="${1}"
    local prop="${2}"

    awk -v re="^[[:space:]]*${prop}[[:space:]]+" \
        'BEGIN { nested = 0; }
        $0 ~ /\{/ { nested++; }
        $0 ~ /\}/ { nested--; }
        $0 ~ re && nested == 0 { 
            $1="";
            sub(/;([[:space:]]*#.*){0,1}$/, "");
            gsub(/^[ \t]+/,"",$0);
            gsub(/[ \t]+$/,"",$0);
            print $0 
        }' <<< "${section}"
}

function _property_exists() {
    local section="${1}"
    local prop="${2}"
    # Fixed-string prefix match so names with '$' (e.g. map $request_port ...) work.
    # Accepts flag directives (prop;) and block openers (prop {).
    awk -v prop="${prop}" \
        'BEGIN { found=0 }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            if (index(line, prop) == 1) {
                rest = substr(line, length(prop) + 1)
                if (rest ~ /^[[:space:]]*;/ || rest ~ /^[[:space:]]*\{/) found = 1
            }
        }
        END { if (found) print "true"; else print "false"; }' <<< "${section}"
}

# make version available to all tests
export HP_VERSION_FILE="${PROJECT_DIR}/VERSION"

# import assert
source "${SCRIPT_DIR}/assert.sh"

test_defaults_and_simple_server
test_proxy_thru_omits_tunnel_pass
test_proxy_thru_restricts_connect_ports
test_proxy_thru_ssl_block
test_forward_proxy_and_target_verification_are_independent
test_connect_data_timeout_override
test_connect_data_timeout_rejects_invalid_values
test_connect_data_timeout_with_proxy_thru
test_access_log_format
test_invalid_config_aborts
test_tls_basic_auth
test_plain_digest_auth
test_mtls
test_tls_bearer_auth
test_reverse_proxy
test_allow_all_targets_omits_host_whitelist
test_get_var_preserves_glob
