-- Test di twinkly/auth e twinkly/client (token, 401, anti ping-pong, serializzazione, watchdog)
local t = require "tests.support.harness"
local Rig = require "tests.support.rig"

local function get(rig, path, extra)
	local result
	local req = { method = "GET", path = path }
	for k, v in pairs(extra or {}) do req[k] = v end
	rig.client:request(req, function(res) result = res end)
	rig.env.advance(0)
	return result
end

t.test("login + verify: challenge da 32 byte in base64, token nei richieste autenticate", function()
	local rig = Rig.new()
	local res = get(rig, "led/mode")
	t.eq(res.kind, "ok")
	t.same(rig.stub.log, { "POST login", "POST verify", "GET led/mode" })
	local login_body = require("lib.json").decode(rig.env.history[1].body)
	t.eq(#login_body.challenge, 44)
	t.eq(rig.env.history[3].headers["X-Auth-Token"], "TOKEN1")
	t.eq(rig.env.history[1].headers["Content-Type"], "application/json")
	t.eq(rig.env.history[1].options.fail_on_error, false)
end)

t.test("il token non compare mai nei log", function()
	local rig = Rig.new()
	get(rig, "led/mode")
	get(rig, "led/out/brightness")
	for _, line in ipairs(rig.env.printed) do
		t.falsy(line:find("TOKEN1", 1, true), "token nel log: " .. line)
		t.falsy(line:find("0123456789abcdef", 1, true), "challenge-response nel log: " .. line)
	end
end)

t.test("richieste senza token (gestalt) non fanno login", function()
	local rig = Rig.new()
	local res = get(rig, "gestalt", { authed = false })
	t.eq(res.kind, "ok")
	t.same(rig.stub.log, { "GET gestalt" })
end)

t.test("401: un solo re-login e un solo retry", function()
	local rig = Rig.new()
	get(rig, "led/mode")
	rig.stub.invalidate_token()
	local res = get(rig, "led/mode")
	t.eq(res.kind, "ok")
	t.same(rig.stub.log, { "POST login", "POST verify", "GET led/mode", "GET led/mode", "POST login", "POST verify", "GET led/mode" })
end)

t.test("401 persistente: dopo il retry la richiesta fallisce, niente ciclo", function()
	local rig = Rig.new()
	get(rig, "led/mode")
	-- un 'client' che invalida il token ad ogni richiesta autenticata
	local original = rig.stub.responder
	local denied = 0
	rig.env.responder = function(req)
		if req.path == "led/mode" then denied = denied + 1 return 401, "Invalid Token" end
		return original(req)
	end
	local res = get(rig, "led/mode")
	t.eq(res.kind, "unauthorized")
	t.eq(denied, 2) -- tentativo + retry, non di piu'
end)

t.test("anti ping-pong: l'app scalza il token, dopo 2 re-login in 30 s il driver si ferma", function()
	local rig = Rig.new()
	get(rig, "led/mode")                       -- login #1
	local blocked
	for i = 1, 3 do
		rig.stub.app_login()                  -- l'app fa login: il nostro token e' invalido
		local res = get(rig, "led/mode")
		if res.kind == "auth_failed" then blocked = res break end
	end
	t.truthy(blocked, "atteso un blocco per contesa")
	t.eq(blocked.err, "contention")
	t.truthy(rig.auth:is_blocked())
	local logins = rig.stub.logins
	-- durante il blocco: nessun login
	rig.stub.app_login()
	local res = get(rig, "led/mode")
	t.eq(res.kind, "auth_failed")
	t.eq(rig.stub.logins, logins)
	-- a blocco finito si riprova
	rig.env.advance(31000)
	local after = get(rig, "led/mode")
	t.eq(after.kind, "ok")
end)

t.test("il blocco raddoppia se la contesa continua", function()
	local rig = Rig.new()
	get(rig, "led/mode")
	local function churn()
		for _ = 1, 4 do
			rig.stub.app_login()
			local res = get(rig, "led/mode")
			if res.kind == "auth_failed" then return end
		end
	end
	churn()
	t.truthy(rig.auth:blocked_for() >= 30)
	rig.env.advance(31000)
	churn()
	t.truthy(rig.auth:blocked_for() > 30, "il secondo blocco deve essere piu' lungo")
end)

t.test("rinnovo proattivo: token piu' vecchio di 3,5 ore si rinnova alla richiesta successiva", function()
	local rig = Rig.new()
	get(rig, "led/mode")
	rig.env.advance(12700 * 1000)
	local before = rig.stub.logins
	local res = get(rig, "led/mode")
	t.eq(res.kind, "ok")
	t.eq(rig.stub.logins, before + 1)
end)

t.test("verify con la chiave 'challenge_response' come ripiego", function()
	local rig = Rig.new({ stub = { verify_underscore_only = true } })
	local res = get(rig, "led/mode")
	t.eq(res.kind, "ok")
	t.same(rig.stub.log, { "POST login", "POST verify", "POST verify", "GET led/mode" })
end)

t.test("login rifiutato o rete giu': auth_failed con il motivo", function()
	local rig = Rig.new()
	rig.stub.transport_failures = 1
	local res = get(rig, "led/mode")
	t.eq(res.kind, "auth_failed")
	t.eq(res.err, "transport")

	local rig2 = Rig.new()
	local original = rig2.stub.responder
	rig2.env.responder = function(req)
		if req.path == "login" then return 200, '{"code":1103}' end
		return original(req)
	end
	local res2 = get(rig2, "led/mode")
	t.eq(res2.kind, "auth_failed")
	t.eq(res2.err, "login")
end)

t.test("coda: una sola richiesta in volo alla volta", function()
	local rig = Rig.new()
	rig.env.responder = nil -- risposte manuali
	local done = {}
	for i = 1, 3 do
		rig.client:request({ method = "GET", path = "gestalt", authed = false }, function() done[#done + 1] = i end)
	end
	t.eq(#rig.env.requests, 1)
	rig.env.respond(rig.env.requests[1], 200, '{"code":1000}')
	t.eq(#rig.env.requests, 1)
	rig.env.respond(rig.env.requests[1], 200, '{"code":1000}')
	rig.env.respond(rig.env.requests[1], 200, '{"code":1000}')
	t.same(done, { 1, 2, 3 })
end)

t.test("coda: chiave uguale = vince l'ultima, la sostituita riceve 'dropped'", function()
	local rig = Rig.new()
	rig.env.responder = nil
	local results = {}
	local function req(name, key)
		rig.client:request({ method = "GET", path = "gestalt", authed = false, key = key },
			function(res) results[name] = res.kind end)
	end
	req("first")                 -- in volo
	req("old", "poll")
	req("new", "poll")
	t.eq(results.old, "dropped")
	rig.env.respond(rig.env.requests[1], 200, '{"code":1000}')
	rig.env.respond(rig.env.requests[1], 200, '{"code":1000}')
	t.eq(results.new, "ok")
end)

t.test("errore di rete: kind transport; watchdog se OnDone non arriva mai", function()
	local rig = Rig.new()
	rig.stub.transport_failures = 1
	t.eq(get(rig, "gestalt", { authed = false }).kind, "transport")

	local rig2 = Rig.new()
	rig2.env.responder = nil
	local result
	rig2.client:request({ method = "GET", path = "gestalt", authed = false }, function(res) result = res end)
	t.eq(result, nil)
	rig2.env.advance(11000)          -- 8 s di timeout + 4 s di margine
	t.eq(result, nil)
	rig2.env.advance(2000)
	t.eq(result.kind, "transport")
	-- una risposta tardiva non richiama la callback una seconda volta
	local count = 0
	rig2.client:request({ method = "GET", path = "gestalt", authed = false }, function() count = count + 1 end)
	local late = rig2.env.requests[1]
	rig2.env.advance(13000)
	t.eq(count, 1)
	rig2.env.respond(late, 200, '{"code":1000}')
	t.eq(count, 1)
end)

t.test("la callback di una richiesta e' chiamata sempre e una sola volta anche se lancia", function()
	local rig = Rig.new()
	local calls = 0
	rig.client:request({ method = "GET", path = "gestalt", authed = false }, function() calls = calls + 1 error("boom") end)
	rig.env.advance(0)
	t.eq(calls, 1)
	-- la coda non si e' bloccata
	t.eq(get(rig, "fw/version", { authed = false }).kind, "ok")
end)

t.finish()
