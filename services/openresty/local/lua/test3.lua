local zhttp = require "http"
local function http_post_client(url, timeout)
    local httpc = zhttp.new()

    timeout = timeout or 30000
    httpc:set_timeout(timeout)

    local res, err_ = httpc:request_uri(url, {
            method = "GET",
            headers = {
                ["Content-Type"] = "application/x-www-form-urlencoded",
            }
    })
    httpc:set_keepalive(5000, 100)
    --httpc:close()
    return res, err_
end

aa = http_post_client('www.baidu.com')
print(aa)