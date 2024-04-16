local cache_ngx = ngx.shared.host_cache
local cjson = require("cjson")
local redis = require "resty.redis"
local host = ngx.var.host
local i=cache_ngx:get(host)
--ngx.header['X-Ctype']=i
if i==nil then
	local cache = redis.new()
	cache:set_timeout(60000)
	local ok, err = cache.connect(cache, '127.0.0.1', 8982)
	if not ok then
	    ngx.say("failed to connect:", err)
	end
	cache:auth('zhendao_zhendao123')
	i = cache:hget("host",host)
	if (i==nil) or (i==ngx.null) then
	--ngx.exit(401)
		ngx.exec("@ydyl")
		return
	end
--	cache_ngx:set(host,i)
	ngx.header['X-Ctype']='redis'
--	ngx.header['Set-Cookie'] = 'realhost=12122; path=/;SameSite=None; Secure'
end
if i==1 then
ngx.exit(403)
end
if i=="2" then
	ngx.exec("@web2")
elseif i=="3" then
	ngx.exec("@web3")
elseif i=="4" then
	ngx.exec("@ydyl")
else
ngx.exit(403)
end
ngx.say(host)
ngx.exit(405)
