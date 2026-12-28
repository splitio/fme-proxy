-- Digest module will set 401, but we need 407 for proxy auth.
-- Clients rely on Proxy-Authorization, but the digest module writes WWW-Authenticate.
-- Leave that header in place. Clearing it here (nil or "") segfaults the worker
-- on the Red Hat OpenResty 1.31.1 build. Proxy clients use Proxy-Authenticate.
if ngx.status == 401 then
    ngx.status = 407
    ngx.header["Proxy-Authenticate"] = ngx.header["WWW-Authenticate"]
end
