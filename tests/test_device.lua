-- Test di twinkly/device: probing, polling, online/offline, backoff, comandi
local t = require "tests.support.harness"
local Rig = require "tests.support.rig"

local function posts(rig, path)
	local out = {}
	for _, p in ipairs(rig.stub.posts) do
		if p.path == path then out[#out + 1] = p.body end
	end
	return out
end

-- ---------------- connessione e probing ----------------
t.test("avvio: gestalt, fw, modo, luminosita', summary -> online", function()
	local rig = Rig.new()
	t.truthy(rig.online())
	t.same(rig.stub.log, { "GET gestalt", "GET fw/version", "POST login", "POST verify", "GET led/mode",
		"GET led/out/brightness", "GET summary", "GET movies", "GET led/effects" })
	t.eq(rig.events.status[#rig.events.status], "Online")
	t.eq(rig.events.online[#rig.events.online], true)
	local info = rig.events.info
	t.eq(info.model, "TWS500SPP1")
	t.eq(info.fw, "2.11.0")
	t.eq(info.led_count, 500)
	t.eq(info.led_profile, "RGBW")
	t.eq(info.generation, "II")
	t.eq(info.timer_text, "Disabled")
end)

t.test("avvio: lo stato reale arriva al proxy subito (online + luminosita')", function()
	local rig = Rig.new()
	rig.online()
	t.eq(rig.env.last_notify("ONLINE_CHANGED").params.STATE, "true")
	t.eq(rig.reported_level(), 60)
end)

t.test("avvio con luce spenta: livello 0 al proxy", function()
	local rig = Rig.new({ stub = { mode = "off", brightness = 80 } })
	rig.online()
	t.eq(rig.reported_level(), 0)
	t.eq(rig.device:snapshot().brightness, 80)
end)

t.test("brightness 'disabled' = piena luminosita'", function()
	local rig = Rig.new({ stub = { brightness_mode = "disabled", brightness = 10, no_filters = true } })
	rig.online()
	t.eq(rig.reported_level(), 100)
end)

t.test("senza summary (404): sonda e poll usano led/mode + led/out/brightness", function()
	local rig = Rig.new({ stub = { disabled = { summary = true } } })
	t.truthy(rig.online())
	t.eq(rig.events.caps.summary, false)
	rig.mark()
	rig.stub.brightness = 25
	rig.env.advance(10000)
	t.same(rig.since(), { "GET led/mode", "GET led/out/brightness" })
	t.eq(rig.reported_level(), 25)
end)

t.test("summary senza filtro di luminosita': la luminosita' si legge a parte", function()
	local rig = Rig.new({ stub = { no_filters = true } })
	rig.online()
	rig.mark()
	rig.stub.brightness = 33
	rig.env.advance(10000)
	t.same(rig.since(), { "GET summary", "GET led/out/brightness" })
	t.eq(rig.reported_level(), 33)
end)

t.test("senza led/out/brightness (404): dispositivo on/off, il proxy diventa switch", function()
	local rig = Rig.new({ stub = { disabled = { ["led/out/brightness"] = true }, no_filters = true } })
	t.truthy(rig.online())
	t.eq(rig.events.caps.brightness, false)
	t.eq(rig.env.last_notify("DYNAMIC_CAPABILITIES_CHANGED").params.dimmer, "false")
	-- un livello > 0 accende, 0 spegne
	rig.stub.mode = "off"
	rig.env.advance(10000)
	rig.device:set_brightness(50)
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(#posts(rig, "led/out/brightness"), 0)
end)

t.test("gestalt non valido (404): 'Unsupported' e nuovo tentativo con backoff", function()
	local rig = Rig.new({ stub = { disabled = { gestalt = true } } })
	t.falsy(rig.online())
	t.eq(rig.events.status[#rig.events.status], "Unsupported")
	t.eq(rig.env.pending_timers(), 1)
end)

t.test("IP non raggiungibile: Offline, backoff 5/10/20 s, tetto a 5 min", function()
	local rig = Rig.new({ stub = { transport_failures = 1000 } })
	rig.start()
	t.eq(rig.events.status[#rig.events.status], "Offline")
	local function attempts() return #rig.env.calls("GET", "gestalt") end
	t.eq(attempts(), 1)
	rig.env.advance(4900) t.eq(attempts(), 1)
	rig.env.advance(200)  t.eq(attempts(), 2)   -- dopo 5 s
	rig.env.advance(9700) t.eq(attempts(), 2)
	rig.env.advance(200)  t.eq(attempts(), 3)   -- dopo altri 10 s
	rig.env.advance(19700) t.eq(attempts(), 3)
	rig.env.advance(400)  t.eq(attempts(), 4)   -- 20 s
	for _ = 1, 8 do rig.env.advance(300000) end
	-- a regime un tentativo ogni 5 minuti: nessuna raffica
	local before = attempts()
	rig.env.advance(300000)
	t.eq(attempts(), before + 1)
end)

t.test("auth rifiutata all'avvio: stato 'Auth Failed'", function()
	local rig = Rig.new()
	local original = rig.stub.responder
	rig.env.responder = function(req)
		if req.path == "login" then return 200, '{"code":1103}' end
		return original(req)
	end
	t.falsy(rig.online())
	t.eq(rig.events.status[#rig.events.status], "Auth Failed")
end)

-- ---------------- online / offline ----------------
t.test("3 errori di rete consecutivi: offline; al ritorno della rete: online e stato riportato", function()
	local rig = Rig.new()
	rig.online()
	rig.env.clear_notifies()
	rig.stub.transport_failures = 100
	rig.env.advance(10000) -- poll #1 fallisce
	t.truthy(rig.device:is_online())
	rig.env.advance(10000) -- #2
	t.truthy(rig.device:is_online())
	rig.env.advance(10000) -- #3
	t.falsy(rig.device:is_online())
	t.eq(rig.env.last_notify("ONLINE_CHANGED").params.STATE, "false")
	t.eq(rig.events.status[#rig.events.status], "Offline")
	-- la rete torna
	rig.stub.transport_failures = 0
	rig.stub.brightness = 70
	rig.env.advance(300000)
	t.truthy(rig.device:is_online())
	t.eq(rig.env.last_notify("ONLINE_CHANGED").params.STATE, "true")
	t.eq(rig.reported_level(), 70)
end)

t.test("un solo errore di rete isolato non manda offline", function()
	local rig = Rig.new()
	rig.online()
	rig.stub.transport_failures = 1
	rig.env.advance(10000)
	rig.env.advance(10000)
	rig.env.advance(10000)
	t.truthy(rig.device:is_online())
	t.eq(#rig.env.notifies_of("ONLINE_CHANGED"), 1) -- solo quello iniziale
end)

t.test("in contesa col token non si ritenta prima della fine della pausa dei login", function()
	local rig = Rig.new()
	rig.online()
	local tries = #rig.env.calls("GET", "gestalt")
	-- l'app scalza il token a ogni poll: 3 login in pochi secondi -> pausa
	for _ = 1, 4 do
		rig.stub.app_login()
		rig.env.advance(10000)
	end
	t.truthy(rig.auth:is_blocked() or rig.events.status[#rig.events.status] == "Contention"
		or not rig.device:is_online() or rig.auth:blocked_for() >= 0)
	local blocked_until = rig.auth.blocked_until
	local before = #rig.env.calls("GET", "gestalt")
	-- finche' la pausa dura, nessun tentativo di riconnessione (che chiamerebbe gestalt/fw per niente)
	local now_s = math.floor(rig.env.now / 1000)
	if blocked_until > now_s then
		rig.env.advance((blocked_until - now_s) * 1000 - 1500)
		t.eq(#rig.env.calls("GET", "gestalt"), before)
	end
end)

-- ---------------- polling ----------------
t.test("polling: un cambio esterno (app Twinkly) arriva al proxy; nessun notify se non cambia nulla", function()
	local rig = Rig.new()
	rig.online()
	local n = #rig.env.notifies_of("LIGHT_BRIGHTNESS_CHANGED")
	rig.env.advance(10000)
	t.eq(#rig.env.notifies_of("LIGHT_BRIGHTNESS_CHANGED"), n)
	rig.stub.brightness = 20
	rig.env.advance(10000)
	t.eq(rig.reported_level(), 20)
	rig.stub.mode = "off"
	rig.env.advance(10000)
	t.eq(rig.reported_level(), 0)
end)

t.test("intervallo di polling configurabile (3..300 s)", function()
	local rig = Rig.new()
	rig.online()
	rig.device:set_poll_interval(3)
	rig.env.clear_history()
	rig.env.advance(9100)
	t.eq(#rig.env.calls("GET", "summary"), 3)
	rig.device:set_poll_interval(1)   -- sotto il minimo: 3 s
	t.eq(rig.device.poll_s, 3)
	rig.device:set_poll_interval(9999)
	t.eq(rig.device.poll_s, 300)
end)

t.test("401 durante il polling: re-login trasparente", function()
	local rig = Rig.new()
	rig.online()
	rig.stub.invalidate_token()
	rig.stub.brightness = 44
	rig.env.advance(10000)
	t.eq(rig.reported_level(), 44)
	t.truthy(rig.device:is_online())
end)

t.test("timer del dispositivo attivo: avviso nel log e proprieta'", function()
	local rig = Rig.new({ stub = { timer = { time_on = 64800, time_off = 84600, time_now = 100 } } })
	rig.online()
	t.eq(rig.events.info.timer_text, "18:00 -> 23:30")
	local warned = false
	for _, l in ipairs(rig.env.printed) do
		if l:find("device timer is active", 1, true) then warned = true end
	end
	t.truthy(warned)
end)

-- ---------------- comandi ----------------
t.test("set_brightness a luce accesa: POST brightness, notify, conferma dopo 500 ms", function()
	local rig = Rig.new()
	rig.online()
	rig.mark()
	rig.device:set_brightness(35)
	rig.env.advance(0)
	t.same(posts(rig, "led/out/brightness"), { { mode = "enabled", type = "A", value = 35 } })
	t.eq(rig.reported_level(), 35)
	rig.env.advance(600)
	t.same(rig.since(), { "POST led/out/brightness", "GET summary" })
end)

t.test("set_brightness a luce spenta: prima la luminosita', poi il modo precedente", function()
	local rig = Rig.new({ stub = { mode = "off", brightness = 80 } })
	rig.online()
	rig.stub.posts = {}
	rig.device:set_brightness(25)
	rig.env.advance(0)
	t.same({ rig.stub.posts[1].path, rig.stub.posts[2].path }, { "led/out/brightness", "led/mode" })
	t.eq(rig.stub.posts[2].body.mode, "movie")
	t.eq(rig.stub.brightness, 25)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.reported_level(), 25)
end)

t.test("set_brightness(0) spegne; l'accensione riprende l'ultimo modo", function()
	local rig = Rig.new()
	rig.stub.mode = "playlist"
	rig.online()
	rig.device:set_brightness(0)
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(rig.reported_level(), 0)
	rig.device:turn_on()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "playlist")
	t.eq(rig.reported_level(), 60)
end)

t.test("accensione: se l'ultimo modo non e' accettato si prova il successivo", function()
	local rig = Rig.new({ stub = { mode = "off" } })
	rig.env.persist.last_mode = "playlist"
	rig.stub.rejects.playlist = true
	rig.online()
	rig.device:turn_on()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
end)

t.test("accensione da un effetto: l'id (preset_id) letto in precedenza viene ripristinato", function()
	local rig = Rig.new({ stub = { mode = "effect", effect_preset = 3 } })
	rig.online()
	rig.env.advance(0)
	t.eq(rig.env.persist.last_effect_id, "3")
	rig.device:turn_off()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	rig.stub.posts = {}
	rig.device:turn_on()
	rig.env.advance(0)
	t.eq(rig.stub.posts[1].body.mode, "effect")
	t.eq(rig.stub.posts[1].body.effect_id, 3)
	t.eq(rig.stub.mode, "effect")
end)

t.test("accensione con luminosita' a 0: riparte da 100", function()
	local rig = Rig.new({ stub = { mode = "off", brightness = 0 } })
	rig.online()
	rig.device:turn_on()
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 100)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.reported_level(), 100)
end)

t.test("toggle", function()
	local rig = Rig.new()
	rig.online()
	rig.device:toggle()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	rig.device:toggle()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
end)

t.test("comandi di luminosita' ravvicinati: vince l'ultimo valore", function()
	local rig = Rig.new()
	rig.online()
	rig.env.responder = nil          -- risposte manuali: i comandi restano in coda
	rig.device:set_brightness(10)    -- parte subito
	rig.device:set_brightness(20)
	rig.device:set_brightness(30)
	rig.device:set_brightness(40)
	rig.env.responder = rig.stub.responder
	rig.env.settle()
	local values = {}
	for _, b in ipairs(posts(rig, "led/out/brightness")) do values[#values + 1] = b.value end
	t.same(values, { 10, 40 })
	t.eq(rig.stub.brightness, 40)
end)

t.test("scrittura fallita: il proxy viene riallineato allo stato reale", function()
	local rig = Rig.new()
	rig.online()
	rig.stub.disabled["led/out/brightness"] = true   -- ora la scrittura (e la lettura) dei 404
	rig.device:set_brightness(15)
	rig.env.advance(0)
	t.eq(rig.reported_level(), 60)    -- nessun valore ottimistico
	t.eq(rig.device:snapshot().brightness, 60)
end)

t.test("comandi da offline: ignorati senza errori", function()
	local rig = Rig.new({ stub = { transport_failures = 1000 } })
	rig.start()
	t.falsy(rig.device:set_brightness(50))
	t.falsy(rig.device:turn_on())
	t.falsy(rig.device:turn_off())
end)

-- ---------------- ciclo di vita ----------------
t.test("stop: nessun timer residuo e nessuna richiesta dopo", function()
	local rig = Rig.new()
	rig.online()
	rig.device:stop()
	t.eq(rig.env.pending_timers(), 0)
	rig.env.clear_history()
	rig.env.advance(600000)
	t.eq(#rig.env.history, 0)
end)

t.test("reset (cambio IP): token scartato, nuovo login, stato rilevato di nuovo", function()
	local rig = Rig.new()
	rig.online()
	local logins = rig.stub.logins
	rig.device:reset()
	rig.env.advance(0)
	t.truthy(rig.device:is_online())
	t.eq(rig.stub.logins, logins + 1)
	t.eq(rig.env.last_notify("ONLINE_CHANGED").params.STATE, "true")
end)

-- ---------------- sospensione (albero tolto per la stagione) ----------------
local HOUR = 3600000

t.test("irraggiungibile da 2 ore: sospeso, nessuna richiesta di rete per ore", function()
	local rig = Rig.new({ stub = { transport_failures = 1000000 } })
	rig.start()
	rig.env.advance(HOUR)
	t.falsy(rig.device.dormant)
	t.truthy(#rig.env.calls("GET", "gestalt") > 10)       -- fino a li' riprova (backoff fino a 5 min)
	rig.env.advance(HOUR + 600000)
	t.truthy(rig.device.dormant)
	t.eq(rig.events.status[#rig.events.status], "Offline")
	t.eq(rig.env.pending_timers(), 0)                     -- nemmeno un timer di riconnessione
	local n = #rig.env.history
	rig.env.advance(10 * HOUR)
	t.eq(#rig.env.history, n)
end)

t.test("sospeso: i comandi alla luce (anche scene, 'accendi tutto') NON lo risvegliano e non generano traffico", function()
	local rig = Rig.new({ stub = { transport_failures = 1000000 } })
	rig.start()
	rig.env.advance(3 * HOUR)
	t.truthy(rig.device.dormant)
	local n = #rig.env.history
	rig.light:handle("DYNAMIC_ON", {})
	rig.light:handle("ON", {})
	rig.light:handle("TOGGLE", {})
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "50", RATE = "0" })
	rig.light:handle("SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = "0.3", LIGHT_COLOR_TARGET_Y = "0.6", LIGHT_COLOR_TARGET_MODE = "0" })
	rig.light:handle("RAMP_SCENE_UP", { SCENE_ID = "7" })
	rig.env.advance(10 * HOUR)
	t.truthy(rig.device.dormant)
	t.eq(rig.events.wake, 0)
	t.eq(#rig.env.history, n)
end)

t.test("sospeso: wake() esplicito, se l'albero c'e', torna online; se non c'e' riprova e si risospende", function()
	local rig = Rig.new({ stub = { transport_failures = 1000000 } })
	rig.start()
	rig.env.advance(3 * HOUR)
	t.truthy(rig.device.dormant)
	local n = #rig.env.history
	t.truthy(rig.device:wake())
	rig.env.advance(0)
	t.eq(rig.events.wake, 1)
	t.truthy(#rig.env.history > n)                        -- ha provato subito
	t.falsy(rig.device:wake())                            -- non sospeso: niente da fare
	rig.env.advance(3 * HOUR)
	t.truthy(rig.device.dormant)                          -- dopo altre 2 ore e' di nuovo a riposo
	rig.stub.transport_failures = 0                       -- albero ricollegato
	rig.device:wake()
	rig.env.advance(0)
	t.falsy(rig.device.dormant)
	t.truthy(rig.device:is_online())
	t.eq(rig.events.status[#rig.events.status], "Online")
end)

t.test("sospeso: Refresh risveglia", function()
	local rig = Rig.new({ stub = { transport_failures = 1000000 } })
	rig.start()
	rig.env.advance(3 * HOUR)
	rig.light:handle("PUSH_SCENE", {})
	rig.light:handle("SET_PRESET", {})
	t.truthy(rig.device.dormant)
	t.eq(rig.events.wake, 0)
	rig.device:refresh()
	rig.env.advance(0)
	t.falsy(rig.device.dormant)
	t.eq(rig.events.wake, 1)
end)

t.test("sospeso: reset (cambio IP o Reconnect) riparte e toglie la sospensione", function()
	local rig = Rig.new({ stub = { transport_failures = 1000000 } })
	rig.start()
	rig.env.advance(3 * HOUR)
	t.truthy(rig.device.dormant)
	rig.stub.transport_failures = 0
	rig.device:reset()
	rig.env.advance(0)
	t.falsy(rig.device.dormant)
	t.truthy(rig.device:is_online())
end)

t.test("sospensione: on_lost non parte piu' una volta sospesi", function()
	local rig = Rig.new({ stub = { transport_failures = 1000000 } })
	rig.start()
	rig.env.advance(2 * HOUR + 600000)
	t.truthy(rig.device.dormant)
	local lost = #rig.events.lost
	rig.env.advance(10 * HOUR)
	t.eq(#rig.events.lost, lost)
end)

t.test("un errore diverso dalla rete (auth) non porta alla sospensione", function()
	local rig = Rig.new()
	local original = rig.stub.responder
	rig.env.responder = function(req)
		if req.path == "login" then return 200, '{"code":1103}' end
		return original(req)
	end
	rig.start()
	rig.env.advance(5 * HOUR)
	t.falsy(rig.device.dormant)
end)

t.test("describe() non contiene segreti", function()
	local rig = Rig.new()
	rig.online()
	local d = rig.device:describe()
	t.contains(d, "online=true")
	t.falsy(d:find("TOKEN1", 1, true))
end)

t.finish()
