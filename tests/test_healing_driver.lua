-- Sul vero src/driver.lua: identita' ricordata, IP che si ripara, discovery UDP, azione Find Twinkly
local t = require "tests.support.harness"
local fake = require "tests.support.fake_c4"
local Stub = require "tests.support.twinkly_stub"

local LIVE = "192.168.1.50"

-- Il Twinkly e' solo a `live_ip`: ogni altro indirizzo non risponde
local function boot(props, live_ip)
	local env = fake.install()
	local stub = Stub.new()
	local state = { live = live_ip or LIVE, probes = 0 }
	env.responder = function(req)
		local ip = req.url:match("^http://([^:/]+)")
		if ip ~= state.live then
			state.probes = state.probes + 1
			return nil, 7, "Couldn't connect to server"
		end
		return stub.responder(req)
	end
	for k, v in pairs(props or {}) do Properties[k] = v end
	for _, name in ipairs({ "OnDriverInit", "OnDriverLateInit", "OnDriverDestroyed", "OnTimerExpired",
		"OnPropertyChanged", "ReceivedFromProxy", "ExecuteCommand", "ReceivedFromNetwork" }) do
		_G[name] = nil
	end
	dofile("src/driver.lua")
	OnDriverInit()
	OnDriverLateInit()
	env.advance(0)
	return env, stub, state
end

local function user_sets_ip(env, ip)
	Properties["IP Address"] = ip
	OnPropertyChanged("IP Address")
	env.advance(0)
end

local function steps(env, name)
	local out = {}
	for _, n in ipairs(env.net) do if n[1] == name then out[#out + 1] = n end end
	return out
end

-- Avanza finche' il driver non ha mandato la richiesta UDP (o scade il tempo)
local function until_udp_sent(env, limit_ms)
	local waited = 0
	while #steps(env, "SendToNetwork") == 0 and waited < (limit_ms or 60000) do
		env.advance(500)
		waited = waited + 500
	end
	return #steps(env, "SendToNetwork") > 0
end

local function reply_from(ip_a, ip_b, ip_c, ip_d, name)
	return string.char(ip_d, ip_c, ip_b, ip_a) .. "OK" .. name .. "\0"
end

t.test("online: l'identita' (hw_id/MAC) e l'ultimo IP buono si ricordano", function()
	local env = boot()
	t.eq(Properties["Connection Status"], "Online")
	t.eq(env.persist.device_id, "00000000")
	t.eq(env.persist.last_ip, LIVE)
end)

t.test("un altro Twinkly allo stesso IP: l'identita' nuova sostituisce la vecchia, con un avviso", function()
	local env, stub = boot()
	stub.gestalt.hw_id = "1234abcd"
	ExecuteCommand("LUA_ACTION", { ACTION = "RECONNECT" })
	env.advance(0)
	t.eq(env.persist.device_id, "1234abcd")
	local warned = false
	for _, l in ipairs(env.printed) do if l:find("different Twinkly", 1, true) then warned = true end end
	t.truthy(warned)
end)

t.test("IP cambiato: dopo 3 tentativi il driver cerca per identita' (UDP poi scansione) e aggiorna IP Address", function()
	local env, stub, state = boot()
	-- il router ha dato un altro indirizzo a un altro host: la proprieta' ora punta nel vuoto
	state.live = "192.168.1.77"
	user_sets_ip(env, "192.168.1.50")
	t.truthy(until_udp_sent(env))
	-- datagramma di discovery giusto, sul binding giusto, con la porta sorgente uguale alla destinazione
	t.eq(steps(env, "CreateNetworkConnection")[1][2], 6001)
	t.eq(steps(env, "CreateNetworkConnection")[1][3], "255.255.255.255")
	t.eq(steps(env, "NetPortOptions")[1][3], 5555)
	t.truthy(steps(env, "NetPortOptions")[1][5].MIRROR_UDP_PORT)
	t.eq(steps(env, "SendToNetwork")[1][4], "\1discover")
	-- nessuna risposta UDP: parte la scansione e lo trova
	env.advance(60000)
	t.eq(Properties["IP Address"], "192.168.1.77")
	t.eq(Properties["Connection Status"], "Online")
	t.eq(env.persist.last_ip, "192.168.1.77")
end)

t.test("IP cambiato: la risposta UDP giusta evita la scansione", function()
	local env, stub, state = boot()
	state.live = "192.168.1.77"
	user_sets_ip(env, "192.168.1.50")
	t.truthy(until_udp_sent(env))
	local before = state.probes
	ReceivedFromNetwork(6001, 5555, reply_from(192, 168, 1, 77, "Twinkly_TEST01"))
	env.advance(10000)
	t.eq(Properties["IP Address"], "192.168.1.77")
	t.eq(Properties["Connection Status"], "Online")
	-- in questo scenario le sonde fallite sono solo quelle di connessione del driver principale, non 254 della scansione
	t.truthy(state.probes - before < 20)
end)

t.test("discovery UDP che non funziona (errore nella creazione del binding): resta la scansione", function()
	local env, stub, state = boot()
	env.net_fail.CreateNetworkConnection = true
	state.live = "192.168.1.77"
	user_sets_ip(env, "192.168.1.50")
	env.advance(60000)
	t.eq(Properties["IP Address"], "192.168.1.77")
	t.eq(#steps(env, "SendToNetwork"), 0)
end)

t.test("anche se NetPortOptions o SendToNetwork falliscono non si rompe nulla", function()
	local env, stub, state = boot()
	env.net_fail.NetPortOptions = true
	env.net_fail.SendToNetwork = true
	state.live = "192.168.1.77"
	user_sets_ip(env, "192.168.1.50")
	env.advance(60000)
	t.eq(Properties["IP Address"], "192.168.1.77")
end)

t.test("Auto Find IP = No: nessuna ricerca", function()
	local env, stub, state = boot({ ["Auto Find IP"] = "No" })
	state.live = "192.168.1.77"
	user_sets_ip(env, "192.168.1.50")
	env.advance(120000)
	t.eq(Properties["IP Address"], "192.168.1.50")
	t.eq(#env.net, 0)
end)

t.test("mai stato online (nessuna identita'): nessuna ricerca automatica", function()
	local env, stub, state = boot({ ["IP Address"] = "192.168.1.50" }, "192.168.1.77")
	env.advance(120000)
	t.eq(Properties["IP Address"], "192.168.1.50")
	t.eq(#env.net, 0)
end)

t.test("datagrammi UDP estranei o fuori da una ricerca sono ignorati senza errori", function()
	local env = boot()
	ReceivedFromNetwork(6001, 5555, "garbage")
	ReceivedFromNetwork(6001, 5555, nil)
	ReceivedFromNetwork(6001, 5555, reply_from(192, 168, 1, 9, "Twinkly_X"))   -- nessuna ricerca in corso
	ReceivedFromNetwork(1234, 5555, reply_from(192, 168, 1, 9, "Twinkly_X"))   -- altro binding
	t.eq(Properties["IP Address"], LIVE)
	t.eq(#env.errorlog, 0)
end)

t.test("azione Find Twinkly con IP vuoto: UDP, il Twinkly trovato viene verificato e adottato", function()
	local env, stub, state = boot({ ["IP Address"] = "" })
	env.controller_ip = "192.168.1.2"
	state.live = "192.168.1.50"
	ExecuteCommand("LUA_ACTION", { ACTION = "FIND_TWINKLY" })
	env.advance(0)
	t.eq(#steps(env, "SendToNetwork"), 1)
	ReceivedFromNetwork(6001, 5555, reply_from(192, 168, 1, 50, "Twinkly_TEST01"))
	env.advance(10000)
	t.eq(Properties["Discovered Devices"], "Twinkly_TEST01 192.168.1.50")
	t.eq(Properties["IP Address"], "192.168.1.50")
	t.eq(Properties["Connection Status"], "Online")
end)

t.test("azione Find Twinkly con IP vuoto e UDP muto: scansione della sottorete del controller", function()
	local env, stub, state = boot({ ["IP Address"] = "" })
	env.controller_ip = "192.168.1.2"
	ExecuteCommand("LUA_ACTION", { ACTION = "FIND_TWINKLY" })
	env.advance(60000)
	t.eq(Properties["IP Address"], "192.168.1.50")
	t.eq(Properties["Connection Status"], "Online")
end)

t.test("azione Find Twinkly senza alcuna sottorete e senza UDP: non fa danni", function()
	local env = boot({ ["IP Address"] = "" })
	env.net_fail.CreateNetworkConnection = true
	ExecuteCommand("LUA_ACTION", { ACTION = "FIND_TWINKLY" })
	env.advance(10000)
	t.eq(Properties["IP Address"], "")
end)

t.test("azione Find Twinkly da online: riconferma l'indirizzo e non lo cambia", function()
	local env = boot()
	ExecuteCommand("LUA_ACTION", { ACTION = "FIND_TWINKLY" })
	env.advance(60000)
	t.eq(Properties["IP Address"], LIVE)
	t.eq(Properties["Connection Status"], "Online")
end)

-- Albero tolto: dopo 2 ore il driver tace; "accendi tutto" non lo sveglia, il pulsante Find degli Extras si'
t.test("albero via per giorni: silenzio totale, i comandi alla luce non lo svegliano, Extras > Find Twinkly si", function()
	local env, stub, state = boot()
	local real_time = os.time
	local t0 = real_time()
	os.time = function() return t0 + math.floor(env.now / 1000) end
	state.live = nil                                    -- l'albero viene staccato
	env.advance(4 * 3600000)                            -- ricerche automatiche, poi sospensione
	env.advance(10 * 3600000)
	local quiet = #env.history
	local udp = #steps(env, "SendToNetwork")
	-- "Alexa, accendi tutte le luci" (e scene, e programmazione)
	ReceivedFromProxy(5001, "DYNAMIC_ON", {})
	ReceivedFromProxy(5001, "SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "80", RATE = "0" })
	ReceivedFromProxy(5001, "SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = "0.3", LIGHT_COLOR_TARGET_Y = "0.6",
		LIGHT_COLOR_TARGET_MODE = "0" })
	env.advance(30 * 24 * 3600000)                      -- un mese
	t.eq(#env.history, quiet)
	t.eq(#steps(env, "SendToNetwork"), udp)
	t.eq(tonumber(env.variables.ONLINE), 0)
	-- l'albero e' tornato: pulsante Find Twinkly nella scheda Extras
	state.live = LIVE
	ReceivedFromProxy(5001, "EXTRAS_FIND", { id = "find" })
	env.advance(120000)
	os.time = real_time
	t.eq(tonumber(env.variables.ONLINE), 1)
	t.eq(Properties["Connection Status"], "Online")
end)

t.finish()
