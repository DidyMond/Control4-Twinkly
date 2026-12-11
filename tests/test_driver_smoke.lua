-- Smoke test del vero src/driver.lua: callback Director, proprieta', variabili, proxy
local t = require "tests.support.harness"
local fake = require "tests.support.fake_c4"
local Stub = require "tests.support.twinkly_stub"

local function boot(props)
	local env = fake.install()
	local stub = Stub.new()
	env.responder = stub.responder
	for k, v in pairs(props or {}) do Properties[k] = v end
	-- driver.lua definisce le callback come globali
	for _, name in ipairs({ "OnDriverInit", "OnDriverLateInit", "OnDriverDestroyed", "OnTimerExpired",
		"OnPropertyChanged", "ReceivedFromProxy", "ExecuteCommand" }) do
		_G[name] = nil
	end
	dofile("src/driver.lua")
	OnDriverInit()
	OnDriverLateInit()
	env.advance(0)
	return env, stub
end

t.test("Driver Version: dopo un aggiornamento il valore vecchio della proprieta' viene sostituito dalla versione vera", function()
	local env = fake.install()
	env.driver_version = "261211001"
	env.responder = Stub.new().responder
	Properties["Driver Version"] = "261130002"           -- valore rimasto nel progetto di Composer
	for _, name in ipairs({ "OnDriverInit", "OnDriverLateInit", "OnDriverDestroyed", "OnTimerExpired",
		"OnPropertyChanged", "ReceivedFromProxy", "ExecuteCommand" }) do
		_G[name] = nil
	end
	dofile("src/driver.lua")
	OnDriverInit()
	OnDriverLateInit()
	env.advance(0)
	t.eq(Properties["Driver Version"], "261211001")
end)

t.test("avvio: variabili create, online, proprieta' di sola lettura aggiornate", function()
	local env = boot()
	local added = {}
	for _, n in ipairs(env.added) do added[n] = true end
	t.truthy(added.ONLINE and added.LED_MODE and added.NUMBER_OF_LEDS and added.FIRMWARE)
	t.eq(env.variables.ONLINE, "1")
	t.eq(Properties["Connection Status"], "Online")
	t.eq(Properties["Model"], "TWS500SPP1")
	t.eq(Properties["Firmware"], "2.11.0")
	t.eq(Properties["LED Count"], "500")
	t.eq(Properties["LED Profile"], "RGBW")
	t.eq(Properties["Device Timer"], "Disabled")
	t.eq(env.variables.FIRMWARE, "2.11.0")
	t.eq(env.variables.NUMBER_OF_LEDS, "500")
	-- il proxy sa subito lo stato reale
	local first = env.notifies_of("ONLINE_CHANGED")
	t.eq(first[1].params.STATE, "false")        -- all'avvio
	t.eq(first[#first].params.STATE, "true")    -- poi online
end)

t.test("le richieste usano IP e porta delle proprieta'", function()
	local env = boot({ ["IP Address"] = " http://10.0.0.9/ ", ["Port"] = "8123" })
	t.eq(env.history[1].url, "http://10.0.0.9:8123/xled/v1/gestalt")
end)

t.test("senza IP: nessuna richiesta, stato che lo spiega; impostato l'IP parte il collegamento", function()
	local env = boot({ ["IP Address"] = "" })
	t.eq(#env.history, 0)
	t.eq(Properties["Connection Status"], "Set the IP Address")
	Properties["IP Address"] = "192.168.1.60"
	OnPropertyChanged("IP Address")
	env.advance(0)
	t.eq(Properties["Connection Status"], "Online")
end)

t.test("comandi dal proxy 5001 e da un binding sconosciuto", function()
	local env, stub = boot()
	ReceivedFromProxy(5001, "SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "30" })
	env.advance(0)
	t.eq(stub.brightness, 30)
	ReceivedFromProxy(9999, "SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "99" })
	env.advance(0)
	t.eq(stub.brightness, 30)
end)

t.test("da spento, un livello > 0 riaccende anche se nessun modo/effetto e' mai stato salvato (regressione hardware)", function()
	local env, stub = boot()
	ReceivedFromProxy(5001, "SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "750" })
	env.advance(0)
	t.eq(stub.mode, "off")
	env.persist.last_effect_id = nil
	ReceivedFromProxy(5001, "SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "100", RATE = "750" })
	env.advance(0)
	t.eq(stub.mode, "movie")
	t.eq(env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 100)
	for _, line in ipairs(env.printed) do
		t.falsy(line:find("error in request callback", 1, true), line)
	end
end)

t.test("OnTimerExpired con id sconosciuto non lancia; un errore in una callback non esce da Director", function()
	local env = boot()
	OnTimerExpired(99999)
	-- una callback che lancia (proprieta' con valore assurdo) viene assorbita da safe()
	local ok = pcall(OnPropertyChanged, "Poll Interval")
	t.truthy(ok)
	local ok2 = pcall(ReceivedFromProxy, 5001, "SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = {} })
	t.truthy(ok2)
end)

t.test("proprieta' Log Level / Log Mode applicate subito", function()
	local env = boot()
	Properties["Log Mode"] = "Off"
	OnPropertyChanged("Log Mode")
	env.printed = {}
	ReceivedFromProxy(5001, "TOGGLE", {})
	env.advance(0)
	t.eq(#env.printed, 0)
end)

t.test("Ramp Emulation e Color Fallback: si applicano senza riavviare", function()
	local env = boot()
	Properties["Ramp Emulation"] = "Off"
	OnPropertyChanged("Ramp Emulation")
	t.eq(env.last_notify("DYNAMIC_CAPABILITIES_CHANGED").params.brightness_rate_max, "0")
	Properties["Ramp Emulation"] = "On"
	OnPropertyChanged("Ramp Emulation")
	t.eq(env.last_notify("DYNAMIC_CAPABILITIES_CHANGED").params.brightness_rate_max, "30000")
	Properties["Color Fallback"] = "On"
	OnPropertyChanged("Color Fallback")        -- con colore nativo non cambia nulla per il proxy
	local without_extras = 0   -- has_extras (M3b) e' una capability a parte, dichiarata una volta
	for _, n in ipairs(env.notifies_of("DYNAMIC_CAPABILITIES_CHANGED")) do
		if n.params.has_extras == nil and n.params.HAS_EXTRAS == nil then without_extras = without_extras + 1 end
	end
	t.eq(without_extras, 2)
end)

t.test("colore dal proxy con le vere conversioni C4 (mock): SET_COLOR_TARGET arriva al Twinkly", function()
	local env, stub = boot()
	ReceivedFromProxy(5001, "SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_X = "0.3000", LIGHT_COLOR_TARGET_Y = "0.6000",
		LIGHT_COLOR_TARGET_MODE = "0" })
	env.advance(0)
	t.eq(stub.mode, "color")
	t.truthy(stub.color.green == 255 and stub.color.red < 120)
end)

t.test("Poll Interval cambiato: si applica al polling", function()
	local env = boot()
	Properties["Poll Interval"] = "3"
	OnPropertyChanged("Poll Interval")
	env.clear_history()
	env.advance(9100)
	t.eq(#env.calls("GET", "summary"), 3)
end)

t.test("OnDriverDestroyed ferma tutto", function()
	local env = boot()
	OnDriverDestroyed()
	t.eq(env.pending_timers(), 0)
	env.clear_history()
	env.advance(120000)
	t.eq(#env.history, 0)
end)

t.test("ExecuteCommand: azione Dump State", function()
	local env = boot()
	env.printed = {}
	ExecuteCommand("LUA_ACTION", { ACTION = "DUMP_STATE" })
	t.contains(env.printed[#env.printed], "online=true")
end)

t.test("effetti: lista della proprieta' Effect, variabili CURRENT_EFFECT_*, evento Device Online", function()
	local env = boot()
	t.eq(env.lists["Effect"], ",Rotor,Snow,Peachy,Effect 1,Effect 2,Effect 3")
	t.eq(env.variables.CURRENT_EFFECT_NAME, "Rotor")
	t.eq(env.variables.CURRENT_EFFECT_ID, "00000000-0000-0000-0000-000000000001")
	t.eq(Properties["Effect"], "Rotor")
	local added = {}
	for _, n in ipairs(env.added) do added[n] = true end
	t.truthy(added.CURRENT_EFFECT_NAME and added.CURRENT_EFFECT_ID)
	t.same(env.fired, { "Device Online" })   -- all'avvio nessun "Device Offline" e nessun "Effect Changed"
end)

t.test("scegliere un valore della proprieta' Effect lo suona; l'evento Effect Changed parte una volta", function()
	local env, stub = boot()
	Properties["Effect"] = "Snow"
	OnPropertyChanged("Effect")
	env.advance(0)
	t.eq(stub.movie.name, "Snow")
	t.eq(env.variables.CURRENT_EFFECT_NAME, "Snow")
	local changed = 0
	for _, e in ipairs(env.fired) do if e == "Effect Changed" then changed = changed + 1 end end
	t.eq(changed, 1)
	-- il driver riscrive la proprieta' con la voce corrente: non deve rilanciare la selezione
	local before = #stub.posts
	OnPropertyChanged("Effect")
	env.advance(0)
	t.eq(#stub.posts, before)
end)

t.test("GetCommandParamList da' l'elenco per Select Effect; i comandi con spazi arrivano a ExecuteCommand", function()
	local env, stub = boot()
	t.same(GetCommandParamList("Select Effect", "Effect"),
		{ "Rotor", "Snow", "Peachy", "Effect 1", "Effect 2", "Effect 3" })
	t.falsy(GetCommandParamList("Altro", "Effect"))
	ExecuteCommand("Select Effect", { Effect = "Peachy" })
	env.advance(0)
	t.eq(stub.movie.name, "Peachy")
	ExecuteCommand("Next Effect", {})
	env.advance(0)
	t.eq(env.variables.CURRENT_EFFECT_NAME, "Effect 1")
end)

t.test("Show Built-in Effects = No: la lista contiene solo i movies", function()
	local env = boot()
	Properties["Show Built-in Effects"] = "No"
	OnPropertyChanged("Show Built-in Effects")
	t.eq(env.lists["Effect"], ",Rotor,Snow,Peachy")
end)

t.test("eventi Device Offline / Device Online quando il Twinkly sparisce e torna", function()
	local env, stub = boot()
	env.fired = {}
	stub.transport_failures = 1000
	env.advance(10000 * 4)
	t.eq(env.fired[1], "Device Offline")
	stub.transport_failures = 0
	env.advance(400000)
	t.same(env.fired, { "Device Offline", "Device Online" })
end)

t.test("Extras: has_extras e scheda Effects inviati al proxy; i comandi Extras e GET_EXTRAS_SETUP", function()
	local env, stub = boot()
	t.eq(env.last_notify("DYNAMIC_CAPABILITIES_CHANGED") ~= nil, true)
	local setups = env.notifies_of("EXTRAS_SETUP_CHANGED")
	t.truthy(#setups >= 1)
	t.contains(setups[#setups].params.XML, '<item text="Snow"')
	-- il proxy chiede la configurazione: la riceve come notify e come valore di ritorno
	local xml = ReceivedFromProxy(5001, "GET_EXTRAS_SETUP", {})
	t.contains(xml, "<extras_setup>")
	-- scelta nella lista del Navigator
	local snow = env.notifies_of("EXTRAS_SETUP_CHANGED")[1].params.XML:match('<item text="Snow" value="([^"]+)"')
	t.falsy(ReceivedFromProxy(5001, "EXTRAS_EFFECT", { id = "effect", value = snow }))
	env.advance(0)
	t.eq(stub.movie.name, "Snow")
	t.eq(env.variables.CURRENT_EFFECT_NAME, "Snow")
	-- l'azione di diagnostica non lancia
	env.proxy_caps = "<DynamicCapabilities><has_extras>True</has_extras></DynamicCapabilities>"
	env.printed = {}
	ExecuteCommand("LUA_ACTION", { ACTION = "DUMP_EXTRAS" })
	local seen = false
	for _, line in ipairs(env.printed) do
		if line:find("variable 6661: <DynamicCapabilities><has_extras>True", 1, true) then seen = true end
	end
	t.truthy(seen, "il dump deve mostrare la variabile 6661 del proxy")
	-- "Resend Extras": rimanda has_extras, configurazione e stato
	local before = #env.notifies_of("EXTRAS_SETUP_CHANGED")
	ExecuteCommand("LUA_ACTION", { ACTION = "RESEND_EXTRAS" })
	t.eq(#env.notifies_of("EXTRAS_SETUP_CHANGED"), before + 1)
	t.eq(env.last_notify("EXTRAS_STATE_CHANGED") ~= nil, true)
end)

t.test("proprieta' Movie On Turn On: ogni accensione suona un movie salvato diverso", function()
	local env, stub = boot()
	Properties["Movie On Turn On"] = "Next Saved Movie"
	OnPropertyChanged("Movie On Turn On")
	ReceivedFromProxy(5001, "DYNAMIC_OFF", {})
	env.advance(0)
	ReceivedFromProxy(5001, "DYNAMIC_ON", {})
	env.advance(0)
	t.eq(stub.movie.name, "Snow")
	t.eq(env.variables.CURRENT_EFFECT_NAME, "Snow")
	ExecuteCommand("Random Movie", {})
	env.advance(0)
	t.eq(stub.mode, "movie")
end)

t.finish()
