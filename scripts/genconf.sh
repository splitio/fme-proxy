#!/usr/bin/env bash

############## errors
readonly ERR_NO_SERVERS=100
readonly ERR_NO_PORT=101
readonly ERR_INVALID_PROXY_TYPE=102
readonly ERR_INVALID_CONNECT_DATA_TIMEOUT=103
readonly ERR_INVALID_ACCESS_LOG_FORMAT=104
readonly ERR_SSL_NO_KEY=110
readonly ERR_SSL_NO_CERT=111
readonly ERR_SSL_NO_CLIENT_CERT=112
readonly ERR_AUTH_INVALID_SCHEME=120
readonly ERR_AUTH_NO_BASIC_PASSWD=121
readonly ERR_AUTH_NO_DIGEST_PASSWD=122
readonly ERR_AUTH_NO_BEARER_JWKS=123
readonly ERR_THRU_NO_PROXY_CACERT=130
readonly ERR_RP_INVALID_SCHEME=150
readonly ERR_RP_FILE_NOT_FOUND=151
readonly ERR_RP_NO_VERIFICATION_CERT=152
##############

readonly RP_PRESETS_PATH="${RP_PRESETS_PATH:-/opt/openresty/rppresets}"

############## templates declaration

IFS_BAK=${IFS}
export IFS=''

read -r -d '' BASE_CONF << "EOF"
daemon off;

worker_processes  {{WORKER_PROCESSES}};

error_log /var/log/nginx/error.log {{LOG_LEVEL}};
pid /var/run/nginx/nginx.pid;

events {
    worker_connections  {{WORKER_CONNECTIONS}};
}

http {

    include       /opt/openresty/conf/mime.types;
    default_type  application/octet-stream;

    # "combined" plus CONNECT tunnel diagnostics. For CONNECT requests:
    #   rt / bs          total tunnel lifetime (s) / bytes sent to the client
    #   connect_addr     address dialed by tunnel_pass
    #   connect_t        time to connect to connect_addr (s)
    #   br               bytes that came back through the tunnel; 0 means none ever did
    # The upstream fields come from tunnel_pass. Forward servers with PROXY_THRU
    # tunnel through the proxy_thru module instead and log with extended_thru,
    # where the same fields come from proxy_thru: connect_addr is the next
    # forward proxy, connect_t covers TCP (and TLS) connect plus its CONNECT
    # exchange, and both are "-" when the tunnel never got established.
    log_format extended '$remote_addr - $remote_user [$time_local] "$request" '
                        '$status $body_bytes_sent "$http_referer" "$http_user_agent" '
                        'rt=$request_time bs=$bytes_sent '
                        'connect_addr=$upstream_addr connect_t=$upstream_connect_time '
                        'br=$upstream_bytes_received';
    log_format extended_thru '$remote_addr - $remote_user [$time_local] "$request" '
                        '$status $body_bytes_sent "$http_referer" "$http_user_agent" '
                        'rt=$request_time bs=$bytes_sent '
                        'connect_addr=$proxy_thru_addr connect_t=$proxy_thru_connect_time '
                        'br=$proxy_thru_bytes_received';
    access_log /var/log/nginx/access.log {{ACCESS_LOG_FORMAT}};

    client_body_temp_path /tmp/client_body_temp;
    proxy_temp_path /tmp/proxy_temp;
    fastcgi_temp_path /tmp/fastcgi_temp;
    uwsgi_temp_path /tmp/uwsgi_temp;
    scgi_temp_path /tmp/scgi_temp;

    server_tokens off;
    proxy_hide_header X-Runtime;
    proxy_hide_header X-Powered-By;
    more_clear_headers Server;

    lua_package_path "/etc/nginx/lua/?.lua;/opt/openresty/lua/?.lua;;";
{{TARGET_WHITELIST_INIT_BLOCK}}

    error_page 400 =400 /error.html;
    error_page 402 =402 /error.html;
    error_page 403 =403 /error.html;
    error_page 404 =404 /error.html;
    error_page 405 =405 /error.html;
    error_page 406 =406 /error.html;
    error_page 500 =500 /error.html;
    error_page 501 =501 /error.html;
    error_page 502 =502 /error.html;
    error_page 503 =503 /error.html;

    # version 
    server {
        listen 8080;
        location /version {
            default_type text/plain;
            content_by_lua_block { ngx.say("{{VERSION}}") }
        }

        root /var/www;

    }
{{PORT_ALLOW_MAPS}}
{{SERVER_DEFINITIONS}}

{{STATS_SERVER}}

}
EOF

read -r -d '' FORWARD_PROXY_SERVER_DEFINITION <<"EOF"
    # {{NAME}}
    server {
        listen                         {{PORT}} {{SSL}};

        root /var/www;

{{SSL_BLOCK}}
{{AUTH_BLOCK}}

        # dns resolver used by forward proxying
        resolver                       {{RESOLVER}} ipv6=off;
    
        # forward proxy for CONNECT requests
{{CONNECT_BLOCK}}
{{PROXY_THRU_BLOCK}}
{{HOST_WHITELIST_BLOCK}}

        location = /error.html {
            internal;
        }

    }
EOF

# ALLOWED_TARGET_PORTS check for CONNECT, used with tunnel_pass and, on
# PROXY_THRU servers, in front of the proxy_thru module's CONNECT handler
read -r -d '' CONNECT_PORT_CHECK_BLOCK <<"EOF"
        if ($fme_allow_port_{{NAME}} != 1) {
            return 403;
        }
EOF

read -r -d '' TUNNEL_PASS_BLOCK <<"EOF"
{{CONNECT_PORT_CHECK_BLOCK}}
        tunnel_connect_timeout  10s;
        tunnel_read_timeout     {{CONNECT_DATA_TIMEOUT}}s;
        tunnel_send_timeout     {{CONNECT_DATA_TIMEOUT}}s;
        tunnel_pass;
EOF

read -r -d '' PROXY_THRU_CONNECT_BLOCK <<"EOF"
{{CONNECT_PORT_CHECK_BLOCK}}
        proxy_thru_data_timeout {{CONNECT_DATA_TIMEOUT}}s;
EOF

read -r -d '' REVERSE_PROXY_SERVER_DEFINITION <<"EOF"
    # {{NAME}}
    server {
        listen                         {{PORT}} {{SSL}};

        root /var/www;

{{SSL_BLOCK}}

        # dns resolver used by forward proxying
        resolver                       {{RESOLVER}} ipv6=off;

{{PROXY_THRU_BLOCK}}

{{TARGET_HOST_SSL_VERIFICATION_BLOCK}}

        # reverse proxy locations
{{LOCATIONS}}


        location / {
        }

        location = /error.html {
            internal;
        }

    }
EOF

read -r -d '' SSL_BLOCK <<"EOF"
        # TLS setup
        ssl_certificate                {{SERVER_CERTIFICATE}};
        ssl_certificate_key            {{SERVER_PRIVATE_KEY}};
        ssl_session_cache              shared:SSL:1m;
{{CLIENT_VALIDATION_BLOCK}}\n
EOF

read -r -d '' CLIENT_VALIDATION_BLOCK <<"EOF"
        ssl_client_certificate         {{CLIENT_VALIDATION_CERTIFICATE}};
        ssl_verify_client              on;
EOF

read -r -d '' BASIC_AUTH_BLOCK <<"EOF"
        # Authentication setup
        auth_basic                      "harness";
        auth_basic_user_file            {{BASIC_AUTH_PASSWD}};
        rewrite_by_lua_file             /opt/openresty/lua/proxy_auth_basic.lua;
EOF

read -r -d '' DIGEST_AUTH_BLOCK <<"EOF"
        # Authentication setup
        auth_digest                     "harness";
        auth_digest_user_file           {{DIGEST_AUTH_PASSWD}};
        rewrite_by_lua_file             /opt/openresty/lua/proxy_auth_digest.lua;
        header_filter_by_lua_file       /opt/openresty/lua/proxy_auth_digest_status.lua;\n
EOF

read -r -d '' BEARER_AUTH_BLOCK <<"EOF"
        # Authentication setup
        auth_jwt                        "all";
        auth_jwt_key_file               {{BEARER_AUTH_JWKS}};
        rewrite_by_lua_file             /opt/openresty/lua/proxy_auth_bearer.lua;

EOF

read -r -d '' TARGET_WHITELIST_INIT_BLOCK << "EOF"
    init_by_lua_block {
        require "host_access_control"
{{REQUIRE_LIST}}
    }
EOF

read -r -d '' TARGET_WHITELIST_BLOCK << "EOF"
        access_by_lua_block {
            local allowed_hosts = require "host_whitelist_{{NAME}}".whitelist;
            require "host_access_control".fail_if_host_not_allowed(allowed_hosts)
        }
EOF

read -r -d '' PROXY_THRU_BLOCK <<"EOF"
        proxy_thru      {{NEXT_PROXY_HOST}};
{{PROXY_THRU_SSL_BLOCK}}

EOF

read -r -d '' PROXY_THRU_SSL_BLOCK << "EOF"
        proxy_thru_ssl;
        proxy_thru_ssl_verify;
        proxy_thru_ssl_verify_cert {{PROXY_THRU_SSL_CERT}};

EOF

read -r -d '' STATS_BLOCK << "EOF"
    server {
        listen {{PORT}};
        location /stats {
            stub_status;
        }
    }

EOF

read -r -d '' LOCATION_BLOCK << "EOF"
        location "{{PATH}}" {
            rewrite ^{{PATH}}(.*)$ $1 break;
            {{SNI_SEND_LINE}}
            {{READ_TIMEOUT_LINE}}
            {{BUFFER_LINE}}
            proxy_pass {{TARGET}} {{PROXY_THRU}};
        }
    
EOF

read -r -d '' TARGET_HOST_SSL_VERIFICATION_BLOCK << "EOF"
        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate {{CERT}};
EOF


IFS=${IFS_BAK}


############## internal functions

# Generates the forward proxy server block of server `${1}`.
# Returns its results through globals, not stdout: it appends to `port_allow_maps` and sets
# `__fp_section`. Call it directly, never through $(...): a subshell would silently lose both.
function gen_fp_server_section() {
    local id="${1}"

    local port=$(get_var ${id} PORT)
    [ -z "${port}" ] && log_error "Server '${id}' is missing port, which is mandatory. Aborting" && return "${ERR_NO_PORT}"

    local target_ports="80 443"
    local tpr=$(get_var ${id} ALLOWED_TARGET_PORTS)
    if [ ! -z "${tpr}" ]; then
        target_ports=$(tr ',' ' ' <<< "${tpr}")
    fi

    local target_whitelist_block=""
    local target_whitelist_raw=$(get_var "${id}" ALLOWED_TARGETS)
    if [[ "${target_whitelist_raw}" != "*" ]]; then
        target_whitelist_block=$(${AWK} -v name="${id}" '{ sub("{{NAME}}", name); };1' <<< "${TARGET_WHITELIST_BLOCK}")
    fi

    local ssl
    local ssl_block
    if [[ $(get_var ${id} SSL) == "true" ]]; then
        ssl="ssl"
        ssl_block=$(gen_ssl_block ${id}); ret=${?}
        if [ ${ret} -ne 0 ]; then
            return "${ret}"
        fi
    fi

    # declare first: in "local x=$(f)", $? is the status of local, always 0,
    # so a failing generator used to be ignored and the server came out
    # without auth (or without proxy_thru)
    local auth_block
    auth_block=$(gen_auth_block ${id}); ret=${?}
    if [ ${ret} -ne 0 ]; then
        return "${ret}"
    fi

    local proxy_thru_block
    proxy_thru_block=$(gen_proxy_thru_block "${id}"); ret=${?}
    if [ ${ret} -ne 0 ]; then
        return "${ret}"
    fi

    local resolver=$(get_var "${id}" RESOLVER_IP)
    if [ -z "${resolver}" ]; then
        resolver="8.8.8.8"
    fi

    local connect_data_timeout=$(get_var "${id}" CONNECT_DATA_TIMEOUT)
    connect_data_timeout="${connect_data_timeout:-120}"
    if [[ ! "${connect_data_timeout}" =~ ^[1-9][0-9]*$ ]]; then
        log_error "Server '${id}' has invalid CONNECT_DATA_TIMEOUT '${connect_data_timeout}': must be a positive integer number of seconds. Aborting"
        return "${ERR_INVALID_CONNECT_DATA_TIMEOUT}"
    fi

    local port_check_block=$(${AWK} -v name="${id}" '{ sub("{{NAME}}", name); };1' <<< "${CONNECT_PORT_CHECK_BLOCK}")

    local connect_block=""
    if [ -z "${proxy_thru_block}" ]; then
        connect_block=$(${AWK} -v connect_data_timeout="${connect_data_timeout}" -v port_check="${port_check_block}" \
            '{ sub("{{CONNECT_PORT_CHECK_BLOCK}}", port_check); gsub("{{CONNECT_DATA_TIMEOUT}}", connect_data_timeout); };1' <<< "${TUNNEL_PASS_BLOCK}")
    else
        # The proxy_thru module answers CONNECT here itself: it has no port
        # restriction of its own (proxy_connect_allow did this on 1.27), and
        # proxy_thru_data_timeout replaces proxy_connect_data_timeout
        connect_block=$(${AWK} -v connect_data_timeout="${connect_data_timeout}" -v port_check="${port_check_block}" \
            '{ sub("{{CONNECT_PORT_CHECK_BLOCK}}", port_check); gsub("{{CONNECT_DATA_TIMEOUT}}", connect_data_timeout); };1' <<< "${PROXY_THRU_CONNECT_BLOCK}")
    fi

    local map_entries=""
    local p
    for p in ${target_ports}; do
        map_entries="${map_entries}        ${p} 1;\n"
    done
    # Append to caller's accumulator (must not be invoked via command substitution)
    port_allow_maps="${port_allow_maps}\n    map \$request_port \$fme_allow_port_${id} {\n${map_entries}    }\n"

    # Forward servers that tunnel through proxy_thru log its tunnel fields
    # instead of tunnel_pass's, which would always be "-" there
    if [ -n "${proxy_thru_block}" ] && [ "${access_log_format}" = "extended" ]; then
        proxy_thru_block="${proxy_thru_block}
        access_log /var/log/nginx/access.log extended_thru;"
    fi

    __fp_section=$(${AWK} -v id="${id}" -v port="${port}" -v ssl="${ssl}" -v ssl_block="${ssl_block}" -v auth_block="${auth_block}" \
        -v proxy_thru_block="${proxy_thru_block}" -v resolver="${resolver}" \
        -v connect_block="${connect_block}" \
        -v target_whitelist_block="${target_whitelist_block}" \
        '{
            sub("{{NAME}}", id);
            sub("{{PORT}}", port);
            sub("{{SSL}}", ssl);
            sub("{{SSL_BLOCK}}", ssl_block);
            sub("{{AUTH_BLOCK}}", auth_block);
            sub("{{CONNECT_BLOCK}}", connect_block);
            sub("{{PROXY_THRU_BLOCK}}", proxy_thru_block);
            sub("{{RESOLVER}}", resolver);
            sub("{{HOST_WHITELIST_BLOCK}}", target_whitelist_block);
        };1' <<< "${FORWARD_PROXY_SERVER_DEFINITION}")
}

function get_loc_fn() {
    local loc_definition="${1}"
    local loc_scheme=$(awk -F':' '{ print $1 }' <<<"${loc_definition}")
    local loc_value=$(awk -F':' '{ print $2 }' <<<"${loc_definition}")

    case "${loc_scheme}" in
        CUSTOM)
            printf "%s\n" "${loc_value}"
            ;;
        PRESET)
            printf "%s\n" "${RP_PRESETS_PATH}/${loc_value}.jsonl"
            ;;
        *)
            log_error "Location '${loc_definition}' has an unknown scheme '${loc_scheme}': must be CUSTOM:<file> or PRESET:<name>. Aborting"
            return "${ERR_RP_INVALID_SCHEME}"
            ;;
    esac

}

function gen_rp_server_section() {
    local id="${1}"

    local port=$(get_var ${id} PORT)
    [ -z "${port}" ] && log_error "Server '${id}' is missing port, which is mandatory. Aborting" && return "${ERR_NO_PORT}"

    local ssl
    local ssl_block
    if [[ $(get_var ${id} SSL) == "true" ]]; then
        ssl="ssl"
        ssl_block=$(gen_ssl_block ${id}); ret=${?}
        if [ ${ret} -ne 0 ]; then
            return "${ret}"
        fi
    fi

    local proxy_thru_block
    proxy_thru_block=$(gen_proxy_thru_block "${id}"); ret=${?}
    if [ ${ret} -ne 0 ]; then
        return "${ret}"
    fi

    local resolver=$(get_var "${id}" RESOLVER_IP)
    if [ -z "${resolver}" ]; then
        resolver="8.8.8.8"
    fi

    local locations_raw=$(get_var ${id} LOCATIONS)
    local locations=""
    while read -r -d ',' loc_raw; do
        loc_fn=$(get_loc_fn "${loc_raw}"); ret=${?}
        if [ ${ret} -ne 0 ]; then
            return "${ret}"
        fi

        locations="${locations}\n$(gen_loc_list "${loc_fn}" "${proxy_thru_block}")"; ret=${?}
        if [ ${ret} -ne 0 ]; then
            return "${ret}"
        fi

    done <<< "${locations_raw},"

    verif=$(gen_target_ssl_verify_block); ret=${?}
    if [ ${ret} -ne 0 ]; then
        return "${ret}"
    fi
    
    ${AWK} -v id="${id}" -v port="${port}" -v ssl="${ssl}" -v ssl_block="${ssl_block}" -v proxy_thru_block="${proxy_thru_block}" \
        -v resolver="${resolver}" -v locations="${locations}" -v ssl_verify_block="${verif}" \
        '{
            sub("{{NAME}}", id);
            sub("{{PORT}}", port);
            sub("{{SSL}}", ssl);
            sub("{{SSL_BLOCK}}", ssl_block);
            sub("{{PROXY_THRU_BLOCK}}", proxy_thru_block);
            sub("{{RESOLVER}}", resolver);
            sub("{{LOCATIONS}}", locations);
            sub("{{TARGET_HOST_SSL_VERIFICATION_BLOCK}}", ssl_verify_block);
        };1' <<< "${REVERSE_PROXY_SERVER_DEFINITION}"

}

function gen_ssl_block() {
    id="${1}"
    [ -z $(get_var ${id} SSL) ] && return 0 # should not happen but just in case
    
    private_key=$(get_var "${id}" SSL_PRIVATE_KEY)
    [ -z "${private_key}" ] && log_error "server '${id}' has ssl enabled but no private key was provided" && return "${ERR_SSL_NO_KEY}"

    certificate=$(get_var "${id}" SSL_CERTIFICATE)
    [ -z "${certificate}" ] && log_error "server '${id}' has ssl enabled but no certificate was provided" && return "${ERR_SSL_NO_CERT}"

    local client_validation_cert="$(get_var ${id} SSL_CLIENT_CERTIFICATE)"
    if [ ! -z ${client_validation_cert} ]; then
        local client_validation_block=$(${AWK} -v client_validation_cert="${client_validation_cert}" \
            '{ sub("{{CLIENT_VALIDATION_CERTIFICATE}}", client_validation_cert); };1' \
            <<< "${CLIENT_VALIDATION_BLOCK}")
    fi

    ${AWK} -v certificate="${certificate}" -v private_key="${private_key}" -v cv_block="${client_validation_block}" \
    '{
        sub("{{SERVER_CERTIFICATE}}", certificate);
        sub("{{SERVER_PRIVATE_KEY}}", private_key);
        sub("{{CLIENT_VALIDATION_BLOCK}}", cv_block);
    };1' <<< "${SSL_BLOCK}"
}

function gen_proxy_thru_block() {
    local id="${1}"

    [[ -z $(get_var "${id}" PROXY_THRU) ]] && return 0
    local proxy_url=$(get_var "${id}" PROXY_THRU)
    local proxy_thru_ssl_block
    if [ ! -z $(get_var "${id}" PROXY_THRU_SSL) ]; then
        proxy_thru_ssl_block=$(gen_proxy_thru_ssl_block "${id}"); ret=${?}
        if [ ${ret} -ne 0 ]; then
            return "${ret}"
        fi
    fi
    
   ${AWK} -v proxy_url="${proxy_url}" -v pcssl="${proxy_thru_ssl_block}" \
   '{
       sub("{{NEXT_PROXY_HOST}}", proxy_url);
       sub("{{PROXY_THRU_SSL_BLOCK}}", pcssl);
   };1' <<< "${PROXY_THRU_BLOCK}"
}

function gen_proxy_thru_ssl_block() {
    id="${1}"
    [[ -z $(get_var "${id}" PROXY_THRU_CA_CERT) ]] && \
        log_error "Server '${id}' has PROXY_THRU_SSL enabled but no PROXY_THRU_CA_CERT to verify the forward proxy. Aborting" && \
        return "${ERR_THRU_NO_PROXY_CACERT}"

    ssl_cert=$(get_var "${id}" PROXY_THRU_CA_CERT)
    ${AWK} -v certificate="${ssl_cert}" \
        '{ sub("{{PROXY_THRU_SSL_CERT}}", certificate); };1' \
        <<< "${PROXY_THRU_SSL_BLOCK}"
}

function gen_auth_block() {
    id="${1}"
    scheme="$(get_var ${id} AUTH)"
    case "${scheme}" in
        basic)
            fn="$(get_var ${id} AUTH_BASIC_PASSWD)"
            [ -z "${fn}" ] && log_error "Server '${id}' uses basic auth but has no AUTH_BASIC_PASSWD file. Aborting" && return "${ERR_AUTH_NO_BASIC_PASSWD}"
            ${AWK} -v fn="${fn}" '{sub("{{BASIC_AUTH_PASSWD}}", fn)};1' <<< "${BASIC_AUTH_BLOCK}"
            ;;
        digest)
            fn="$(get_var ${id} AUTH_DIGEST_PASSWD)"
            [ -z "${fn}" ] && log_error "Server '${id}' uses digest auth but has no AUTH_DIGEST_PASSWD file. Aborting" && return "${ERR_AUTH_NO_DIGEST_PASSWD}"
            ${AWK} -v fn="${fn}" '{sub("{{DIGEST_AUTH_PASSWD}}", fn)};1' <<< "${DIGEST_AUTH_BLOCK}"
            ;;
        bearer)
            fn="$(get_var ${id} AUTH_BEARER_JWKS)"
            [ -z "${fn}" ] && log_error "Server '${id}' uses bearer auth but has no AUTH_BEARER_JWKS file. Aborting" && return "${ERR_AUTH_NO_BEARER_JWKS}"
            ${AWK} -v fn="${fn}" '{sub("{{BEARER_AUTH_JWKS}}", fn)};1' <<< "${BEARER_AUTH_BLOCK}"
            ;;
        "")
            # No auth scheme, empty string is fine
            ;;
        *)
            log_error "Server '${id}' has invalid AUTH '${scheme}': must be basic, digest or bearer. Aborting" && return "${ERR_AUTH_INVALID_SCHEME}"
    esac
}

function gen_target_whitelist_init_block() {
    local statements=""
    while read -r -d ',' sid; do
        local allowed_targets=$(get_var "${sid}" ALLOWED_TARGETS)
        if [ "${allowed_targets}" != "*" ]; then
            statements="${statements}        require \"host_whitelist_${sid}\"\n"
        fi
    done <<< "${HP_PROXIES},"

    if [ ! -z "${statements}" ]; then
        ${AWK} -v stmts="${statements}" '{sub("{{REQUIRE_LIST}}", stmts)};1' <<< "${TARGET_WHITELIST_INIT_BLOCK}"
    fi
}

function gen_stats_block() {
    if [ ! -z "${HP_STATS_PORT}" ]; then
        ${AWK} -v port="${HP_STATS_PORT}" '{sub("{{PORT}}", port)};1' <<< "${STATS_BLOCK}"
    fi
}

function gen_target_ssl_verify_block() {
    cert=$(get_var "${id}" LOCATIONS_SSL_VERIFICATION_CERT)
    if [ -z "${cert}" ]; then
        return
    fi

    ${AWK} -v cert="${cert}" '{sub("{{CERT}}", cert)};1' <<< "${TARGET_HOST_SSL_VERIFICATION_BLOCK}"

}

function gen_loc_list() {

    local locations_fn="${1}"

    if [ ! -f "${locations_fn}" ]; then
        log_error "Locations file '${locations_fn}' not found. Aborting"
        return "${ERR_RP_FILE_NOT_FOUND}"
    fi

    local pthru="${2}"
    if [ ! -z "${pthru}" ]; then
        pthru="proxy_thru"
    fi

    regex_path="\"path\":[[:space:]]+\"([^\"]+)\""
    regex_target="\"target\":[[:space:]]+\"([^\"]+)\""
    regex_read_timeout="\"read_timeout\":[[:space:]]*([0-9]+)"
    regex_buffer="\"buffer\":[[:space:]]*(true|false)"
    https_regex="^https://"

    while read line ; do
        path=""
        target=""
        timeout="30"
        buffer="true"
        if [[ $line =~ $regex_path ]]; then
            path="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ $regex_target ]]; then
            target="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ $regex_read_timeout ]]; then
            timeout="${BASH_REMATCH[1]}"
        fi
        if [[ $line =~ $regex_buffer ]]; then
            buffer="${BASH_REMATCH[1]}"
        fi

        local sni_line=""
        if [[ $target =~ $https_regex ]]; then
            # TODO(mredolatti) add check for pthru == "". otherwise this is unnecessary
            sni_line="proxy_ssl_server_name on;"
        fi

        local buffer_line=""
        if [[ ${buffer} == "false" ]]; then
            buffer_line="proxy_buffering off;"
        fi

        rt_line="proxy_read_timeout ${timeout}s;"

        awk -v path="${path}" -v target="${target}" -v pthru="${pthru}" -v sni_line="${sni_line}" \
            -v rt_line="${rt_line}" -v buffer_line="${buffer_line}" \
            '{
                sub("{{PATH}}", path);
                sub("{{TARGET}}", target);
                sub("{{PROXY_THRU}}", pthru);
                sub("{{SNI_SEND_LINE}}", sni_line);
                sub("{{BUFFER_LINE}}", buffer_line);
                sub("{{READ_TIMEOUT_LINE}}", rt_line);
            };1' <<<"${LOCATION_BLOCK}"
    done <"${locations_fn}"
}

############## main execution flow

HP_VERSION_FILE="${HP_VERSION_FILE:-/.version}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
source "${SCRIPT_DIR}/commons.sh"

# ensure minimal config is supplied
[ -z "${HP_PROXIES}" ] && log_error "HP_PROXIES is mandatory and must be a comma-separated list of proxy server names/identifiers" && exit "${ERR_NO_SERVERS}"

server_definitions=""
port_allow_maps=""
# validated before the servers: forward servers pick their log format from it
access_log_format="${HP_ACCESS_LOG_FORMAT:-extended}"
case "${access_log_format}" in
    extended|combined) ;;
    *)
        log_error "HP_ACCESS_LOG_FORMAT must be 'extended' or 'combined', got '${access_log_format}'. Aborting"
        exit "${ERR_INVALID_ACCESS_LOG_FORMAT}"
        ;;
esac

while read -r -d ',' sid; do
    case $(get_var ${sid} TYPE) in
        FORWARD|"") # default
            # Call directly (not via $()) so port_allow_maps accumulator persists
            __fp_section=""
            gen_fp_server_section ${sid}; ret=${?}
            server_definitions="${server_definitions}\n${__fp_section}"
            ;;
        REVERSE)
            server_definitions="${server_definitions}\n$(gen_rp_server_section ${sid})"; ret=${?}
            ;;
        *)
            log_error "Server '${sid}' has invalid TYPE '$(get_var ${sid} TYPE)': must be FORWARD or REVERSE. Aborting"
            exit ${ERR_INVALID_PROXY_TYPE}
            ;;
    esac
    if [ ${ret} -ne 0 ]; then
        exit ${ret}
    fi
done <<< "${HP_PROXIES},"

whitelist_init=$(gen_target_whitelist_init_block)
if [ ${ret} -ne 0 ]; then
    exit ${ret}
fi

${AWK} \
    -v version="$(head -n1 ${HP_VERSION_FILE})" \
    -v processes="${HP_WORKER_PROCESSES:-4}" \
    -v connections="${HP_WORKER_CONNECTIONS:-1024}" \
    -v servers="${server_definitions}" \
    -v port_maps="${port_allow_maps}" \
    -v whinit="${whitelist_init}" \
    -v loglevel="${HP_LOG_LEVEL:-info}" \
    -v access_log_format="${access_log_format}" \
    -v stats_block="$(gen_stats_block)" \
    '{
        sub("{{VERSION}}",version);
        sub("{{WORKER_PROCESSES}}",processes);
        sub("{{WORKER_CONNECTIONS}}",connections);
        sub("{{PORT_ALLOW_MAPS}}", port_maps);
        sub("{{SERVER_DEFINITIONS}}",servers);
        sub("{{TARGET_WHITELIST_INIT_BLOCK}}", whinit); 
        sub("{{LOG_LEVEL}}", loglevel);
        sub("{{ACCESS_LOG_FORMAT}}", access_log_format);
        sub("{{STATS_SERVER}}", stats_block);
    };1' \
    <<< "${BASE_CONF}"
