-- Test di twinkly/light (mappatura Light V2) e twinkly/commands
local t = require "tests.support.harness"
local Rig = require "tests.support.rig"

local function started(opts)
	local rig = Rig.new(opts)
	rig.online()
	rig.env.clear_notifies()
	return rig
end

t.test("SET_BRIGHTNESS_TARGET con la chiave LIGHT_BRIGHTNESS_TARGET", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "45", RATE = "0" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 45)
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 45)
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").binding, 5001)
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").kind, "NOTIFY")
end)

t.test("SET_BRIGHTNESS_TARGET: alias con spazi, _PERCENT e LEVEL (percorso legacy)", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { ["LIGHT BRIGHTNESS TARGET"] = 11 })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 11)
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET_PERCENT = "22" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 22)
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LEVEL = "33", TIME = "0" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 33)
end)

t.test("SET_BRIGHTNESS_TARGET illeggibile: avviso, nessuna scrittura", function()
	local rig = started()
	rig.stub.posts = {}
	rig.light:handle("SET_BRIGHTNESS_TARGET", { QUALCOSA = "x" })
	rig.light:handle("SET_BRIGHTNESS_TARGET", nil)
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
end)

t.test("parametri grezzi loggati a Trace (per confermare i nomi veri su Composer)", function()
	local rig = started()
	rig.env.printed = {}
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "45", RATE = "250" })
	local found
	for _, l in ipairs(rig.env.printed) do
		if l:find("proxy command SET_BRIGHTNESS_TARGET params: LIGHT_BRIGHTNESS_TARGET=45 RATE=250", 1, true) then found = true end
	end
	t.truthy(found)
end)

-- Advanced Lighting Scenes (reduced_als_support)
t.test("scena che spegne: SET_BRIGHTNESS_TARGET 0 con la durata della scena", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "0", RATE = "0" })
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 0)
end)

t.test("RAMP_SCENE_UP: sale verso 100 e si ferma con STOP_SCENE_RAMP al livello raggiunto", function()
	local rig = started()
	rig.stub.brightness = 20
	rig.device:refresh()
	rig.env.advance(0)
	rig.env.clear_notifies()
	rig.light:handle("RAMP_SCENE_UP", { SCENE_ID = "7" })
	rig.env.advance(2000)
	local mid = rig.stub.brightness
	t.truthy(mid > 20 and mid < 100)
	rig.light:handle("STOP_SCENE_RAMP", { SCENE_ID = "7" })
	rig.env.advance(5000)
	t.truthy(rig.stub.brightness < 100)
	local stopped = rig.stub.brightness
	rig.env.advance(5000)
	t.eq(rig.stub.brightness, stopped)               -- fermo davvero
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, stopped)
end)

t.test("RAMP_SCENE_UP senza STOP arriva a 100", function()
	local rig = started()
	rig.stub.brightness = 20
	rig.device:refresh()
	rig.env.advance(0)
	rig.light:handle("RAMP_SCENE_UP", { SCENE_ID = "7" })
	rig.env.advance(8000)
	t.eq(rig.stub.brightness, 100)
end)

t.test("RAMP_SCENE_DOWN scende fino a 1 % senza spegnere; da spenta non fa nulla", function()
	local rig = started()
	rig.light:handle("RAMP_SCENE_DOWN", { SCENE_ID = "7" })
	rig.env.advance(8000)
	t.eq(rig.stub.brightness, 1)
	t.eq(rig.stub.mode, "movie")
	rig.light:handle("OFF", {})
	rig.env.advance(0)
	rig.stub.posts = {}
	rig.light:handle("RAMP_SCENE_DOWN", { SCENE_ID = "7" })
	rig.env.advance(2000)
	t.eq(#rig.stub.posts, 0)
	t.eq(rig.stub.mode, "off")
end)

t.test("STOP_RAMP_SCENE (nome alternativo) e altri comandi di scena: senza errori", function()
	local rig = started()
	rig.stub.posts = {}
	rig.light:handle("STOP_RAMP_SCENE", { SCENE_ID = "1" })       -- nessuna rampa in corso
	rig.light:handle("ACTIVATE_SCENE", { SCENE_ID = "1" })
	rig.light:handle("PUSH_SCENE", { SCENE_ID = "1" })
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
end)

t.test("OFF / ON (comandi On/Off di Programming, capability on_off)", function()
	local rig = started()
	rig.light:handle("OFF", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 0)
	rig.light:handle("ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 60)
end)

t.test("DYNAMIC_OFF / DYNAMIC_ON / TOGGLE", function()
	local rig = started()
	rig.light:handle("DYNAMIC_OFF", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 0)
	rig.light:handle("DYNAMIC_ON", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "movie")
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGED").params.LIGHT_BRIGHTNESS_CURRENT, 60)
	rig.light:handle("TOGGLE", {})
	rig.env.advance(0)
	t.eq(rig.stub.mode, "off")
end)

t.test("nessun LIGHT_LEVEL e nessuna notifica ridondante", function()
	local rig = started()
	rig.light:handle("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = "45" })
	rig.env.advance(0)
	rig.env.advance(10000)
	t.eq(#rig.env.notifies_of("LIGHT_LEVEL"), 0)
	t.eq(#rig.env.notifies_of("LIGHT_LEVEL_CHANGED"), 0)
	t.eq(#rig.env.notifies_of("LIGHT_BRIGHTNESS_CHANGED"), 1) -- il poll non ripete lo stesso valore
end)

t.test("riconnessione: ONLINE_CHANGED e luminosita' vengono riportati di nuovo", function()
	local rig = started()
	rig.stub.transport_failures = 100
	rig.env.advance(30000)
	t.eq(rig.env.last_notify("ONLINE_CHANGED").params.STATE, "false")
	rig.stub.transport_failures = 0
	rig.env.clear_notifies()
	rig.env.advance(300000)
	t.eq(rig.env.last_notify("ONLINE_CHANGED").params.STATE, "true")
	t.eq(#rig.env.notifies_of("LIGHT_BRIGHTNESS_CHANGED"), 1) -- anche se il valore e' lo stesso di prima
end)

t.test("comandi non applicabili (CCT, preset, click rate, sconosciuti): ignorati senza errori", function()
	local rig = started()
	rig.stub.posts = {}
	rig.light:handle("SET_COLOR_TARGET", { LIGHT_COLOR_TARGET_MODE = "1", LIGHT_COLOR_TARGET_COLOR_CORRELATED_TEMPERATURE = "2700" })
	rig.light:handle("SET_CLICK_RATE_UP", { RATE = 1000 })
	rig.light:handle("BUTTON_ACTION", {})
	rig.light:handle("QUALCOSA_DI_NUOVO", nil)
	rig.env.advance(0)
	t.eq(#rig.stub.posts, 0)
end)

t.test("RAMP_TO_LEVEL (alias difensivo del comando legacy) = SET_BRIGHTNESS_TARGET con LEVEL/TIME", function()
	local rig = started()
	rig.light:handle("RAMP_TO_LEVEL", { LEVEL = "20", TIME = "0" })
	rig.env.advance(0)
	t.eq(rig.stub.brightness, 20)
end)

t.test("comando di programmazione RAMP_BRIGHTNESS: rampa a passi verso il livello", function()
	local rig = started()
	local Commands = require "twinkly.commands"
	local cmd = Commands.new({ device = rig.device })
	t.truthy(cmd.execute("RAMP_BRIGHTNESS", { Level = "100", Seconds = "5" }))
	rig.env.advance(0)
	t.eq(rig.env.last_notify("LIGHT_BRIGHTNESS_CHANGING").params.RATE, 5000)
	rig.env.advance(6000)
	t.eq(rig.stub.brightness, 100)
	t.eq(rig.reported_level(), 100)
	rig.env.printed = {}
	cmd.execute("RAMP_BRIGHTNESS", { Level = "x" })
	t.contains(rig.env.printed[#rig.env.printed], "needs numeric")
end)

t.test("azioni: LUA_ACTION e nomi diretti", function()
	local rig = started()
	local Commands = require "twinkly.commands"
	local cmd = Commands.new({ device = rig.device })
	rig.env.clear_history()
	t.truthy(cmd.execute("LUA_ACTION", { ACTION = "REFRESH_STATUS" }))
	rig.env.advance(0)
	t.eq(#rig.env.calls("GET", "summary"), 1)
	rig.env.printed = {}
	t.truthy(cmd.execute("DUMP_STATE", {}))
	t.contains(rig.env.printed[#rig.env.printed], "online=true")
	t.falsy(cmd.execute("LUA_ACTION", { ACTION = "NON_ESISTE" }))
	t.falsy(cmd.execute("LUA_ACTION", nil))
	local logins = rig.stub.logins
	t.truthy(cmd.execute("RECONNECT", {}))
	rig.env.advance(0)
	t.eq(rig.stub.logins, logins + 1)
	t.truthy(rig.device:is_online())
end)

t.finish()
