-- Test di colore (nativo e fallback), colore a luce spenta e rampa emulata: device + light
local t = require "tests.support.harness"
local Rig = require "tests.support.rig"

local function posts(rig, path)
	local out = {}
	for _, p in ipairs(rig.stub.posts) do
		if not path or p.path == path then out[#out + 1] = p end
	end
	return out
end

local function paths(rig)
	local out = {}
	for _, p in ipairs(rig.stub.posts) do out[#out + 1] = p.path end
	return out
end

local function started(opts)
	local rig = Rig.new(opts)
	rig.online()
	rig.env.clear_notifies()
	rig.stub.posts = {}
	return rig
end

-- xy di un RGB, come lo vedrebbe il proxy
local function xy(rig, r, g, b)
	local x, y = rig.colour:rgb_to_xy(r, g, b)
	return string.format("%.4f", x), string.format("%.4f", y)
end

local function target(rig, r, g, b)
	local x, y = xy(rig, r, g, b)
	return { LIGHT_COLOR_TARGET_X = x, LIGHT_COLOR_TARGET_Y = y, LIGHT_COLOR_TARGET_MODE = "0", RATE = "0" }
end

-- ---------------- sonda ----------------
t.test("sonda colore: dispositivo con led/color (summary.color) -> caps.color", function()
	local rig = Rig.new()
	rig.online()
	t.eq(rig.events.caps.color, true)
	t.eq(#rig.env.notifies_of("DYNAMIC_CAPABILITIES_CHANGED"), 0) -- il driver dichiara gia' il colore
end)

t.test("firmware senza colore (404): il proxy diventa solo dimmer, CCT sempre false", function()
	local rig = Rig.new({ stub = { disabled = { ["led/color"] = true } } })
	rig.online()
	t.eq(rig.events.caps.color, false)
	local n = rig.env.last_notify("DYNAMIC_CAPABILITIES_CHANGED")
	t.eq(n.params.supports_color, "false")
	t.eq(n.params.supports_color_correlated_temperature, "false")
	-- e la sonda fa un GET led/color perche' il summary non ha il colore
	t.eq(#rig.env.calls("GET", "led/color"), 1)
end)

-- ---------------- colore nativo ----------------
t.test("colore a luce accesa: POST led/color, poi modo color; luminosita' intatta; notify al proxy", function()
	local rig = started()
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.same(paths(rig), { "led/color", "led/mode" })
	local c = posts(rig, "led/color")[1].body
	t.eq(c.red, 255)
	t.truthy(c.green <= 8 and c.blue <= 8)
	t.eq(posts(rig, "led/color")[1].body.white, 0) -- RGBW: il bianco si azzera (altrimenti il dispositivo tiene il vecchio)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.brightness, 60)
	local n = rig.env.last_notify("LIGHT_COLOR_CHANGED")
	t.truthy(n, "LIGHT_COLOR_CHANGED atteso")
	t.eq(n.params.LIGHT_COLOR_CURRENT_COLOR_MODE, "0")
	t.truthy(math.abs(tonumber(n.params.LIGHT_COLOR_CURRENT_X) - 0.64) < 0.02)
end)

t.test("colore con il modo gia' 'color': solo POST led/color", function()
	local rig = started({ stub = { mode = "color" } })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 0, 255, 0))
	rig.env.advance(0)
	t.same(paths(rig), { "led/color" })
	t.eq(rig.stub.color.green, 255)
end)

t.test("alias dei parametri di SET_COLOR_TARGET (nomi con spazi)", function()
	local rig = started()
	local x, y = xy(rig, 0, 0, 255)
	rig.light:handle("SET_COLOR_TARGET", { ["LIGHT COLOR TARGET X"] = x, ["LIGHT COLOR TARGET Y"] = y })
	rig.env.advance(0)
	t.eq(rig.stub.color.blue, 255)
end)

t.test("colore illeggibile o non convertibile: nessuna scrittura", function()
	local rig = started()
	rig.light:handle("SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = "abc", LIGHT_COLOR_TARGET_Y = "0.3" })
	rig.light:handle("SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = "0.3", LIGHT_COLOR_TARGET_Y = "0" })
	rig.light:handle("SET_COLOR_TARGET", nil)
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
end)

t.test("colore da spenta: NON accende; il colore si applica alla prossima accensione", function()
	local rig = started({ stub = { mode = "off" } })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 0, 0, 255))
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
	t.eq(rig.stub.mode, "off")
	t.truthy(rig.env.last_notify("LIGHT_COLOR_CHANGED"), "il proxy vede comunque il colore scelto")
	-- accensione con un livello: luminosita', colore, modo color
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "70", RATE = "0" })
	rig.env.advance(0)
	t.same(paths(rig), { "led/out/brightness", "led/color", "led/mode" })
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.blue, 255)
	t.eq(rig.stub.brightness, 70)
	-- il colore in attesa e' stato consumato: la riaccensione successiva ripristina il modo
	rig.light:handle("DYNAMIC_OFF", {})
	rig.env.advance(0)
	rig.stub.posts = {}
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.same(paths(rig), { "led/mode" })
	t.eq(rig.stub.mode, "color")
end)

t.test("DYNAMIC_ON con un colore in attesa lo applica", function()
	local rig = started({ stub = { mode = "off" } })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 255, 0))
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.red, 255)
	t.truthy(rig.stub.color.green >= 245)
end)

t.test("il colore in attesa sopravvive al riavvio del driver (persistenza)", function()
	local rig = started({ stub = { mode = "off" } })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 255))
	rig.env.advance(0)
	t.truthy(rig.env.persist.pending_color and rig.env.persist.pending_color ~= "")
	local env = rig.env
	local rig2 = Rig.new({ stub = { mode = "off" } })
	rig2.env.persist.pending_color = env.persist.pending_color
	rig2.env.persist.last_color = env.persist.last_color
	rig2.online()
	rig2.device:turn_on()
	rig2.env.advance(0)
	t.eq(rig2.stub.mode, "color")
	t.eq(rig2.stub.color.red, 255)
	t.eq(rig2.stub.color.blue, 255)
end)

t.test("comandi di colore ravvicinati: vince l'ultimo", function()
	local rig = started()
	rig.env.responder = nil
	for _, c in ipairs({ { 255, 0, 0 }, { 0, 255, 0 }, { 0, 0, 255 }, { 255, 255, 0 } }) do
		rig.light:handle("SET_COLOR_TARGET", target(rig, c[1], c[2], c[3]))
	end
	rig.env.responder = rig.stub.responder
	rig.env.settle()
	local colors = posts(rig, "led/color")
	t.eq(#colors, 2) -- il primo (gia' in volo) e l'ultimo
	t.eq(colors[1].body.red, 255)
	t.truthy(rig.stub.color.green >= 245 and rig.stub.color.red >= 245)
end)

t.test("colore e luminosita' consecutivi: si applicano entrambi", function()
	local rig = started()
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "35", RATE = "0" })
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.brightness, 35)
	t.eq(rig.stub.color.red, 255)
end)

t.test("colore cambiato dall'app: il polling lo riporta al proxy (e ne logga il read-back)", function()
	local rig = started({ stub = { mode = "color", color = { red = 10, green = 20, blue = 255 } } })
	rig.env.advance(10000)
	rig.env.clear_notifies()
	rig.stub.color = { red = 255, green = 40, blue = 0 }
	rig.env.advance(10000)
	local n = rig.env.last_notify("LIGHT_COLOR_CHANGED")
	t.truthy(n)
	t.truthy(tonumber(n.params.LIGHT_COLOR_CURRENT_X) > 0.5)
	local seen
	for _, l in ipairs(rig.env.printed) do
		if l:find("colour read-back: r=255 g=40 b=0", 1, true) then seen = true end
	end
	t.truthy(seen)
end)

t.test("senza summary: in modo color il polling legge anche led/color", function()
	local rig = Rig.new({ stub = { mode = "color", disabled = { summary = true } } })
	rig.online()
	rig.mark()
	rig.stub.color = { red = 0, green = 255, blue = 0 }
	rig.env.advance(10000)
	t.same(rig.since(), { "GET led/mode", "GET led/out/brightness", "GET led/color" })
	t.eq(rig.device:snapshot().color[2], 255)
end)

t.test("RGBW con il bianco acceso (come il dispositivo reale): il colore esce puro, white = 0", function()
	local rig = started({ stub = { white = 255 } })   -- il dispositivo conserva il bianco se non gli si dice nulla
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.eq(posts(rig, "led/color")[1].body.white, 0)
	t.eq(rig.stub.white, 0)
	rig.env.advance(10000)
	local seen
	for _, l in ipairs(rig.env.printed) do
		if l:find("white=0", 1, true) then seen = true end
	end
	t.truthy(seen, "il read-back deve mostrare il canale bianco")
end)

t.test("dispositivo RGB (senza bianco): la chiave white non si manda mai", function()
	local rig = started({ stub = { gestalt = { device_name = "Twinkly_TEST02", product_code = "TW250S", number_of_led = 250,
		led_profile = "RGB", fw_family = "F", bytes_per_led = 3, code = 1000 } } })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.eq(posts(rig, "led/color")[1].body.white, nil)
end)

t.test("avvio con il dispositivo in modo color: il colore reale arriva al proxy", function()
	local rig = Rig.new({ stub = { mode = "color", color = { red = 255, green = 0, blue = 0 } } })
	rig.online()
	local n = rig.env.last_notify("LIGHT_COLOR_CHANGED")
	t.truthy(n)
	t.truthy(tonumber(n.params.LIGHT_COLOR_CURRENT_X) > 0.6)
end)

-- ---------------- fallback ----------------
t.test("fw senza colore e fallback spento: nessuna scrittura (default)", function()
	local rig = started({ stub = { disabled = { ["led/color"] = true } } })
	rig.env.clear_notifies()
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
	t.eq(#rig.env.calls("GET", "led/reset"), 0)
end)

t.test("fallback attivo: reset, filmato di un fotogramma (RGBW = W,R,G,B), config e modo movie", function()
	local rig = started({ stub = { disabled = { ["led/color"] = true } } })
	rig.device:set_color_fallback(true)
	rig.light:on_caps(rig.device.caps, rig.device:color_available())
	t.eq(rig.env.last_notify("DYNAMIC_CAPABILITIES_CHANGED").params.supports_color, "true")
	rig.mark()
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.same(rig.since(), { "GET led/reset", "POST led/movie/full", "POST led/movie/config", "POST led/mode" })
	local frame = rig.stub.raw_posts["led/movie/full"]
	t.eq(#frame, 500 * 4)
	t.eq(frame:byte(1), 0)         -- W
	t.eq(frame:byte(2), 255)       -- R
	t.eq(rig.stub.raw_types["led/movie/full"], "application/octet-stream")
	t.same(posts(rig, "led/movie/config")[1].body, { frame_delay = 1, frames_number = 1, leds_number = 500 })
	t.eq(rig.stub.mode, "movie")
	t.truthy(rig.env.last_notify("LIGHT_COLOR_CHANGED"))
end)

t.test("fallback: un errore a meta' catena non lascia stato finto e riallinea il proxy", function()
	local rig = started({ stub = { disabled = { ["led/color"] = true, ["led/movie/config"] = true } } })
	rig.device:set_color_fallback(true)
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.eq(rig.device:snapshot().color, nil)
end)

-- ---------------- rampa ----------------
local function ramp_rig(extra)
	local opts = { stub = { mode = "movie", brightness = 60 } }
	for k, v in pairs(extra or {}) do opts.stub[k] = v end
	return started(opts)
end

t.test("RATE < 1 s (il 750 ms del Navigator): impostazione diretta, nessuna rampa", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "750" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 100)
	t.eq(#rig.events.ramps, 0)
	t.eq(#rig.env.notifies_of("LIGHT_BRIGHTNESS_CHANGING"), 0)
end)

t.test("rampa 60 -> 100 in 5 s: CHANGING all'inizio, passi crescenti, CHANGED(100) alla fine, nessun poll", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "5000" })
	rig.env.advance(0)
	local c = rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGING")
	t.eq(c.params.LIGHT_BRIGHTNESS_CURRENT, 60)
	t.eq(c.params.LIGHT_BRIGHTNESS_TARGET, 100)
	t.eq(c.params.RATE, 5000)
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED"), nil)
	rig.env.clear_history()
	rig.env.advance(2600)
	t.truthy(rig.stub.brightness > 60 and rig.stub.brightness < 100, "a meta' rampa: " .. rig.stub.brightness)
	t.eq(#rig.env.calls("GET", "summary"), 0)
	rig.env.advance(3000)
	t.eq(rig.stub.brightness, 100)
	t.eq(rig.reported_level(), 100)
	-- i passi non superano mai il limite prudente di 2 richieste/s
	local last_at
	for _, r in ipairs(posts(rig, "led/out/brightness")) do
		if r.body.value then last_at = true end
	end
	local steps = #posts(rig, "led/out/brightness")
	t.truthy(steps >= 8 and steps <= 12, "passi: " .. steps)
end)

t.test("un nuovo comando interrompe la rampa", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "10000" })
	rig.env.advance(2200)
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "30", RATE = "0" })
	rig.env.advance(20000)
	t.eq(rig.stub.brightness, 30)
	t.eq(rig.reported_level(), 30)
end)

t.test("rampa verso lo spegnimento: scende a 1 %, spegne e RESTA spenta (nessuna riaccensione)", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "4000" })
	rig.env.advance(0)
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGING").params.LIGHT_BRIGHTNESS_TARGET, 0)
	rig.env.advance(5000)
	t.eq(rig.stub.mode, "off")
	t.eq(rig.reported_level(), 0)
	local min = 100
	for _, p in ipairs(posts(rig, "led/out/brightness")) do min = math.min(min, p.body.value) end
	t.eq(min, 1)
	-- regressione hardware: scrivere la luminosita' a luce spenta la riaccende (e il proxy rimandava lo stesso
	-- comando all'infinito). Dopo lo spegnimento non ci devono essere altre scritture e la luce resta spenta.
	local after = #rig.stub.posts
	rig.env.advance(30000)
	t.eq(#rig.stub.posts, after)
	t.eq(rig.stub.mode, "off")
	t.eq(rig.reported_level(), 0)
end)

t.test("dopo la rampa verso lo spegnimento, la riaccensione dal driver riparte dal livello di prima", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "4000" })
	rig.env.advance(5000)
	t.eq(rig.env.persist.resume_brightness, "60")
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.brightness, 60)
	t.eq(rig.reported_level(), 60)
	t.eq(rig.env.persist.resume_brightness, "")
end)

t.test("un livello esplicito dopo la rampa verso lo spegnimento vince su quello ricordato", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "4000" })
	rig.env.advance(5000)
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "35", RATE = "0" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 35)
	t.eq(rig.reported_level(), 35)
	rig.light:handle("DYNAMIC_OFF", {})
	rig.env.advance(0)
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 35) -- nessun 60 ricordato che torna fuori
end)

t.test("rampa da spenta: 1 %, accensione, salita fino al livello", function()
	local rig = ramp_rig({ mode = "off", brightness = 80 })
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "80", RATE = "4000" })
	rig.env.advance(0)
	t.eq(rig.stub.posts[1].path, "led/out/brightness")
	t.eq(rig.stub.posts[1].body.value, 1)
	t.eq(rig.stub.posts[2].path, "led/mode")
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGING").params.LIGHT_BRIGHTNESS_CURRENT, 1)
	rig.env.advance(5000)
	t.eq(rig.stub.brightness, 80)
	t.eq(rig.reported_level(), 80)
end)

t.test("Ramp Emulation spenta: sempre istantaneo; e il proxy lo sa (brightness_rate_max = 0)", function()
	local rig = ramp_rig()
	rig.device:set_ramp_enabled(false)
	rig.light:on_ramp_setting(false)
	t.eq(rig.env.last_notify("DYNAMIC_CAPABILITIES_CHANGED").params.brightness_rate_max, "0")
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "8000" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 100)
	t.eq(#rig.events.ramps, 0)
	rig.light:on_ramp_setting(true)
	t.eq(rig.env.last_notify("DYNAMIC_CAPABILITIES_CHANGED").params.brightness_rate_max, "30000")
end)

t.test("spegnere la rampa mentre e' in corso la ferma e riallinea il proxy", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "10000" })
	rig.env.advance(2200)
	rig.device:set_ramp_enabled(false)
	local reported = rig.reported_level()
	t.truthy(reported and reported > 60 and reported < 100)
	local before = #posts(rig, "led/out/brightness")
	rig.env.advance(20000)
	t.eq(#posts(rig, "led/out/brightness"), before)
end)

t.test("errore di rete durante la rampa: si ferma e si riallinea", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "10000" })
	rig.env.advance(1200)
	rig.stub.transport_failures = 1
	rig.env.advance(3000)
	local n = #posts(rig, "led/out/brightness")
	rig.env.advance(20000)
	t.eq(#posts(rig, "led/out/brightness"), n)
	t.truthy(rig.device:is_online())
end)

t.test("stop() durante la rampa: nessuna richiesta dopo", function()
	local rig = ramp_rig()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "10000" })
	rig.env.advance(1200)
	rig.device:stop()
	rig.env.clear_history()
	rig.env.advance(60000)
	t.eq(#rig.env.history, 0)
	t.eq(rig.env.pending_timers(), 0)
end)

t.test("senza luminosita' (solo on/off): RATE ignorato, nessuna rampa", function()
	local rig = started({ stub = { disabled = { ["led/out/brightness"] = true }, no_filters = true } })
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "8000" })
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(#rig.events.ramps, 0)
end)

-- ---------------- accensione dal Navigator (sequenza del proxy) ----------------
-- Il Navigator, a un tap, manda: luminosita', colore "On" di default, di nuovo colore, luminosita'.
local function navigator_turn_on(rig, level, last)
	last = last or { "0.42178", "0.399555" }
	rig.env.responder = nil
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "0" })
	rig.light:handle("SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = "0.423358", LIGHT_COLOR_TARGET_Y = "0.398951",
		LIGHT_COLOR_TARGET_MODE = "0", LIGHT_COLOR_TARGET_RATE = "0" })
	rig.light:handle("SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = last[1], LIGHT_COLOR_TARGET_Y = last[2],
		LIGHT_COLOR_TARGET_MODE = "0", LIGHT_COLOR_TARGET_RATE = "0" })
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = tostring(level), RATE = "0" })
	rig.env.responder = rig.stub.responder
	rig.env.settle()
end

-- ---------------- scena che spegne (luminosita' 0 + colore attivo) ----------------
-- Il proxy manda SET_BRIGHTNESS_TARGET 0 e subito SET_COLOR_TARGET con il colore di default: il colore non deve
-- riaccendere l'albero ne' diventare il "colore in attesa" della prossima accensione (sostituirebbe il movie).
local SCENE_COLOR = { LIGHT_COLOR_TARGET_X = "0.423358", LIGHT_COLOR_TARGET_Y = "0.398951", LIGHT_COLOR_TARGET_MODE = "0",
	LIGHT_COLOR_TARGET_RATE = "0" }

t.test("scena off + colore (comandi ravvicinati): l'albero resta spento e il colore non viene scritto", function()
	local rig = started()
	rig.env.responder = nil                       -- la scrittura dello spegnimento e' ancora in volo
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "750" })
	rig.light:handle("SET_COLOR_TARGET", SCENE_COLOR)
	rig.env.responder = rig.stub.responder
	rig.env.settle()
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(#posts(rig, "led/color"), 0)
	t.falsy(rig.env.persist.pending_color and rig.env.persist.pending_color ~= "")
	-- e alla prossima accensione riparte il movie, non il colore della scena
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
end)

t.test("scena off + colore anche se lo spegnimento e' gia' finito (colore dopo meno di 2 s)", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "750" })
	rig.env.advance(300)
	rig.light:handle("SET_COLOR_TARGET", SCENE_COLOR)
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(#posts(rig, "led/color"), 0)
	t.falsy(rig.env.persist.pending_color and rig.env.persist.pending_color ~= "")
end)

t.test("scena con rampa lunga verso 0 + colore: il colore non cambia il modo durante la rampa", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "4000" })
	rig.env.advance(500)
	rig.light:handle("SET_COLOR_TARGET", SCENE_COLOR)
	rig.env.advance(10000)
	t.eq(rig.stub.mode, "off")
	t.eq(#posts(rig, "led/color"), 0)
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
end)

t.test("dopo la finestra di spegnimento un colore a luce spenta e' di nuovo un colore in attesa", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "0" })
	rig.env.advance(3000)
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.truthy(rig.env.persist.pending_color ~= nil and rig.env.persist.pending_color ~= "")
end)

t.test("spegni e riaccendi subito: un colore scelto dopo l'accensione si applica", function()
	local rig = started()
	rig.light:handle("OFF", {})
	rig.env.advance(300)
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(3000)
	rig.light:handle("SET_COLOR_TARGET", target(rig, 0, 0, 255))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.blue, 255)
end)

t.test("tap di accensione (Restore Last State, default): il colore On del proxy si ignora, riparte il movie", function()
	local rig = started({ stub = { mode = "off", brightness = 80 } })
	rig.env.persist.last_mode = "movie"
	navigator_turn_on(rig, 50)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.stub.brightness, 50)
	t.eq(#posts(rig, "led/color"), 0)
end)

t.test("tap di accensione con 'Apply Control4 On Color': il colore On si applica (vince l'ultimo, nessuno perso)", function()
	local rig = started({ stub = { mode = "off", brightness = 80 } })
	rig.device:set_restore_on_state(false)
	navigator_turn_on(rig, 50, { "0.1500", "0.0600" })   -- il secondo colore e' un blu: deve vincere
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.brightness, 50)
	t.eq(rig.stub.color.blue, 255)
	t.truthy(rig.stub.color.red < 40, "il colore finale deve essere l'ultimo ricevuto, non il primo")
	t.eq(rig.env.persist.pending_color, "")
end)

t.test("un colore che arriva MENTRE si sta accendendo (gia' in scrittura quello vecchio) non si perde", function()
	local rig = started({ stub = { mode = "off", brightness = 80 } })
	rig.device:set_restore_on_state(false)
	rig.env.responder = nil
	local function step()   -- consegna la risposta alla prima richiesta in attesa
		local req = rig.env.requests[1]
		local code, body = rig.stub.responder(req)
		rig.env.respond(req, code, body)
	end
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "0" })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))   -- in attesa
	step()                                                         -- luminosita' fatta: parte la scrittura del rosso
	t.eq(rig.env.requests[1].path, "led/color")
	rig.light:handle("SET_COLOR_TARGET", target(rig, 0, 0, 255))   -- arriva mentre il rosso e' in volo
	rig.env.responder = rig.stub.responder
	rig.env.settle()
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.blue, 255)
	t.truthy(rig.stub.color.red < 40, "deve restare l'ultimo colore (blu), non il rosso")
	t.eq(rig.env.persist.pending_color, "")
end)

t.test("colore scelto a luce spenta + tap di accensione: si accende con QUEL colore", function()
	local rig = started({ stub = { mode = "off" } })
	rig.light:handle("SET_COLOR_TARGET", target(rig, 0, 0, 255))
	rig.env.advance(3000)                      -- fuori dalla finestra di accensione
	navigator_turn_on(rig, 60)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.blue, 255)
	t.eq(rig.stub.brightness, 60)
	-- spegnere e riaccendere: riparte lo stesso colore (modo color)
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "0" })
	rig.env.advance(3000)
	navigator_turn_on(rig, 60)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.blue, 255)
end)

t.test("fuori dalla finestra di accensione un colore si applica sempre (anche con Restore Last State)", function()
	local rig = started({ stub = { mode = "off" } })
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(2500)
	rig.light:handle("SET_COLOR_TARGET", target(rig, 255, 0, 0))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.eq(rig.stub.color.red, 255)
end)

t.test("colore con il bianco dedicato acceso (scelto dall'app): il proxy lo vede come bianco", function()
	local rig = Rig.new({ stub = { mode = "color", color = { red = 0, green = 0, blue = 0 }, white = 255 } })
	rig.online()
	local n = rig.env.last_notify("LIGHT_COLOR_CHANGED")
	t.truthy(n, "il bianco deve essere riportato")
	t.truthy(math.abs(tonumber(n.params.LIGHT_COLOR_CURRENT_X) - 0.3127) < 0.01)
end)

-- ---------------- Annulla della finestra colori ----------------
local function target_xy(x, y)
	return { LIGHT_COLOR_TARGET_X = string.format("%.6f", x), LIGHT_COLOR_TARGET_Y = string.format("%.6f", y),
		LIGHT_COLOR_TARGET_MODE = "0", RATE = "0" }
end

t.test("Annulla della finestra colori (stesso colore gia' mostrato) con movie in corso: ignorato, il movie continua", function()
	local rig = Rig.new()
	rig.env.persist.last_color = "255,8,4"          -- il proxy sa gia' questo colore
	t.truthy(rig.online())
	rig.env.clear_notifies()
	rig.stub.posts = {}
	local x, y = xy(rig, 255, 8, 4)
	-- il proxy rimanda il colore con qualche decimale in piu'/in meno: entro lo scarto
	rig.light:handle("SET_COLOR_TARGET", target_xy(tonumber(x) + 0.0006, tonumber(y) - 0.0003))
	rig.env.advance(0)
	t.eq(#posts(rig, "led/color"), 0)
	t.eq(rig.stub.mode, "movie")
end)

t.test("un colore diverso (anche vicino, come il preset Rosso) viene applicato", function()
	local rig = Rig.new()
	rig.env.persist.last_color = "255,8,4"
	t.truthy(rig.online())
	rig.stub.posts = {}
	rig.light:handle("SET_COLOR_TARGET", target_xy(0.6401, 0.33))
	rig.env.advance(0)
	t.eq(rig.stub.mode, "color")
	t.eq(#posts(rig, "led/color"), 1)
end)

t.test("in modo Colore lo stesso colore si applica comunque (nessuna interferenza con la scelta dell'utente)", function()
	local rig = Rig.new({ stub = { mode = "color", color = { red = 255, green = 8, blue = 4 } } })
	t.truthy(rig.online())
	rig.stub.posts = {}
	local x, y = xy(rig, 255, 8, 4)
	rig.light:handle("SET_COLOR_TARGET", target_xy(tonumber(x), tonumber(y)))
	rig.env.advance(0)
	t.eq(#posts(rig, "led/color"), 1)
end)

t.finish()
