# Migrating from fme-proxy 1.x to 2.0

2.0 moves the image from OpenResty 1.27.1 (nginx 1.27.1) to OpenResty 1.31.1.1 (nginx 1.31.1) and replaces the
third-party CONNECT module with nginx `tunnel_pass` and the `proxy_thru` module. The `HP_<server_name>_*`
environment variables keep their names and meaning, the exposed ports are unchanged, and a configuration that was
correct on 1.x keeps working. What can break is a configuration that 1.x accepted by mistake, and anything that
reads the proxy's logs, status codes or exit codes.

Go through the checks below before rolling 2.0 out. The full list of changes is in `CHANGES`.

## 1. Access log parsers (breaking)

The extended access log changes, because nginx 1.31 has no `proxy_connect` variables.

| 1.x field | 2.0 |
|---|---|
| `first_byte_t` | removed. Use `br` (bytes received from upstream through the tunnel, `0` when nothing came back) |
| `resolve_t` | removed |
| `connect_t` | kept, now the TCP connect time reported by `tunnel_pass` |
| `connect_addr` | kept |

On servers with `PROXY_THRU` (forward servers chained to another proxy), the log uses an `extended_thru` format
where `connect_addr`, `connect_t` and `br` describe the next proxy: its address, the time to connect to it and get its
`200` to CONNECT, and the bytes that came back through it (`-` when it never accepted the tunnel). Reverse servers
with `PROXY_THRU` log `-` for those three fields.

What to do: update any parser, dashboard or alert that reads `first_byte_t` or `resolve_t`. A tunnel that used to log
`first_byte_t=-` now logs `br=0`.

## 2. Configurations that now stop the container (breaking)

`genconf` used to log these errors but lose the exit code, so the proxy started anyway: without authentication, or
tunnelling to the next proxy in plain text. It now exits non-zero and the container does not start for:

- an invalid `AUTH` value (exit 120)
- `AUTH=basic` without `AUTH_BASIC_PASSWD` (121), `AUTH=digest` without `AUTH_DIGEST_PASSWD` (122),
  `AUTH=bearer` without `AUTH_BEARER_JWKS` (123)
- `PROXY_THRU_SSL` without `PROXY_THRU_CA_CERT`
- an invalid `TYPE`
- a missing `CUSTOM` locations file
- an unknown `LOCATIONS` scheme

The digest exit code changes from 123 to 122, because it used to share 123 with bearer.

What to do: start every configuration once in a test environment and fix what it reports. If a supervisor or
orchestrator reads exit codes, update the digest one.

## 3. Certificate checks are stricter (breaking)

- **Forward proxy (`PROXY_THRU_SSL`)**: the forward proxy's certificate must verify against `PROXY_THRU_CA_CERT`
  and must match the forward proxy's host name. A certificate that fails either check now stops the request.
  Make sure the certificate names the host used in the `PROXY_THRU` address, not only an IP or an internal alias.
- **Reverse locations (`LOCATIONS_SSL_VERIFICATION_CERT`)**: the target's certificate is now checked against the
  target host name. On 1.x any certificate signed by the trusted CA was accepted for any target. If you set a
  verification CA, the targets must present certificates that match their names.

`PROXY_THRU_SSL` validates only the forward proxy. It does not make reverse locations verify their targets.

## 4. Status codes and log messages (behavior change)

Update alerts and tests that match on them.

- Reverse `PROXY_THRU` locations return `502` instead of `500` when the exchange with the forward proxy fails.
  Timeouts stay `504`.
- A `504` from the next proxy is passed on as `504` instead of `502`.
- A next proxy that closes the connection mid-response, or without answering, now fails at once with `502`. It used to
  wait for the connect timeout and return `504`.
- Idle tunnel timeouts are logged as `upstream timed out ... while proxying upgraded connection` on servers without
  `PROXY_THRU`, and as `proxy_thru: tunnel idle for <ms> ms, closing` (info level) on `PROXY_THRU` servers. The old
  `proxy_connect: connection timed out` line is gone.
- Failed CONNECT exchanges with the next proxy now log its name and the target, for example
  `proxy_thru: forward proxy "<url>" answered CONNECT with "407" (target "<host>:<port>")`.

## 5. Timeouts (behavior change)

- Connecting to the next proxy plus its TLS and CONNECT handshake is bounded at 60 seconds on `PROXY_THRU` forward
  servers. After that the client gets a `504`.
- `CONNECT_DATA_TIMEOUT` applies to `PROXY_THRU` servers as well as to the others. Tunnels that used to stay open
  without ever timing out, or that hung after `200 Connection Established`, now time out.

`ALLOWED_TARGET_PORTS` (default `80,443`) and `CONNECT_DATA_TIMEOUT` are enforced as on 1.x.

## 6. Custom nginx configuration

Only relevant if you mount your own nginx configuration instead of using the generated one. The `proxy_connect`,
`proxy_connect_allow`, `proxy_connect_data_timeout` and related directives no longer exist, so nginx fails to load a
configuration that uses them. Use `tunnel_pass` (and its `tunnel_*` directives), or the `proxy_thru` directives
for chained proxies.

## Checklist

1. Update log parsers and dashboards (section 1).
2. Start each configuration in a test environment and fix any startup error (section 2).
3. Check that forward proxy and target certificates match their host names (section 3).
4. Update alerts that match on status codes or log lines (section 4).
5. Roll out and watch for `502` and `504` rates and for startup failures.
