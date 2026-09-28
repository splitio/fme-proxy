local M = {}

function M.fail_if_host_not_allowed(whitelist)
    local target = ngx.req.get_headers()["Host"]
    -- Probes with no Host header (including the HTTP/2 preface) used to
    -- abort here: string.find requires a string.
    if type(target) ~= "string" or string.find(target, ':') == nil then
        local raw_headers = ngx.req.raw_header()
        local request_line = string.sub(raw_headers, 0, string.find(raw_headers, "\\\\r\\\\n"))
        target = string.match(request_line, "CONNECT (.*:%d+) .*")
    end

    for _, v in ipairs(whitelist) do
        if target == v then
            return
        end
    end

    ngx.status = ngx.HTTP_FORBIDDEN;
    ngx.say("-");
    ngx.exit(ngx.HTTP_OK);
end

return M
