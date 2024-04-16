local redis = require "resty.redis"
local http = require "resty.http"
local headers = ngx.req.get_headers()
local host = ngx.var.host
local xtoken = headers['dhr-token']

if type(xtoken) == 'string' then
	token = xtoken
elseif type(xtoken) == 'table' then
	token = xtoken[2]
end


if host == "www.zzpsiteprod.cc" then
	apiconsole = "http://api.71360.com/api/app/obor-nginx-php/tweb_test/Home/getHeader"
	redis_host ='61.155.161.124'
else
	apiconsole = "https://preportal.dhrforce.com/api/site-admin-api/admin_test/Home/getHeader"
	redis_host ='172.31.253.81'
end


if headers['x-token'] ~= '' then
	local cache = redis.new()
	cache:set_timeout(60000)
	local ok, err = cache.connect(cache, redis_host, 6379)
	if not ok then
	    ngx.say("failed to connect:", err)
	end
	cache:auth('adl1_aaaaJz0HlOdVSDXcZ1f')

	local account, err = cache:hget("zsite_x_token", token)
	if account == ngx.null then
		local httpc = http.new()
		local res, err = httpc:request_uri(apiconsole, {
		    method = "GET",
		    headers = {
		        ["Dhr-Token"] = token,
		    },
		})
		if res.status == ngx.HTTP_OK then
			if res.body == '{"code":401,"message":"用户未登录","success":false}' then
				ngx.say('用户未登录2')
		    	ngx.exit(res.status)
			else	
		    	account = res.body
			end
		else
		    ngx.exit(res.status)
		end
	end

	ngx.req.set_header('x-account', account)

end


