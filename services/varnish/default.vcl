# new 4.0 format.
vcl 4.0;

# Default backend definition. Set this to point to your content server.
backend default {
    .host = "127.0.0.1";
    .port = "80";
}

sub vcl_recv {
	
	     if (req.http.User-Agent ~ "iPad" ||
           req.http.User-Agent ~ "iPhone" ||
           req.http.User-Agent ~ "Android") {
           set req.http.X-UA-Device = "mobile";
        } else {
           set req.http.X-UA-Device = "desktop";
        }	
        

      	if (req.method == "PURGE") {
      	    set req.hash_always_miss = true;
            return (purge);
      	}

    	if (req.method == "BAN") {
    	   if(req.http.url == "*"){
                  ban("req.http.host == " + req.http.host);
    	   }else{
           ban("req.http.host == " + req.http.host + " && req.url == " + req.http.url);
         }
         return(synth(200, "Ban added" + req.http.X-UA));
      }

    	unset req.http.Cookie;
    	return (hash);
}


sub vcl_backend_response {
	
    if (bereq.http.X-UA-Device) {
        if (!beresp.http.Vary) { # no Vary at all
            set beresp.http.Vary = "X-UA-Device";
        } elseif (beresp.http.Vary !~ "X-UA-Device") { # add to existing Vary
            set beresp.http.Vary = beresp.http.Vary + ", X-UA-Device";
        }
    }
    set beresp.http.X-UA-Device = beresp.http.X-UA;


    if (beresp.http.X-UA) {
        if (!beresp.http.Vary) { # no Vary at all
            set beresp.http.Vary = "X-UA";
        } elseif (beresp.http.Vary !~ "X-UA-Device") { # add to existing Vary
            set beresp.http.Vary = beresp.http.Vary + ", X-UA";
        }
    }



	unset beresp.http.Set-Cookie;
	unset beresp.http.Expires;
	if (beresp.status != 200 ) {
            set beresp.ttl = 1s;
        }else{
	    set beresp.ttl = 86400s;
	}
}


sub vcl_deliver {
	unset resp.http.Via;
	unset resp.http.X-Varnish;
#	set resp.http.HK-Cache-Hit = obj.hits;
	if (obj.hits>0) {
		set resp.http.HK-Cache = "HIT "+obj.hits;
	} else {
		set resp.http.HK-Cache = "MISS";
	}

}
