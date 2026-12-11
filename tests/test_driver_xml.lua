-- Struttura di src/driver.xml (nessun parser XML in Lua 5.1: controlli testuali mirati)
local t = require "tests.support.harness"

local function read(path)
	local f = assert(io.open(path, "rb"))
	local s = f:read("*a")
	f:close()
	return s
end

local xml = read("src/driver.xml")

t.test("versione YYMMDDNNN coerente fra <version> e la proprieta' Driver Version", function()
	local v = xml:match("<version>(%d+)</version>")
	t.truthy(v and #v == 9, "<version> deve avere 9 cifre")
	local prop = xml:match("<name>Driver Version</name>%s*<type>STRING</type>%s*<readonly>true</readonly>%s*<default>(%d+)</default>")
	t.eq(prop, v)
end)

t.test("driver_name coincide con il nome del .c4z costruito da build.ps1", function()
	t.eq(xml:match("<driver_name>([^<]+)</driver_name>"), "control4_twinkly")
	t.contains(read("tools/build.ps1"), '$driverName = "control4_twinkly"')
end)

t.test("proxy light_v2 sul binding 5001, con la connessione corrispondente", function()
	t.contains(xml, '<proxy proxybindingid="5001" name="Twinkly">light_v2</proxy>')
	t.contains(xml, "<id>5001</id>")
	t.contains(xml, "<classname>LIGHT_V2</classname>")
end)

t.test("capabilities Light V2: dimmer, Brightness Target, colore pieno, niente CCT, rate colore fisso", function()
	t.contains(xml, "<dimmer>true</dimmer>")
	t.contains(xml, "<supports_target>true</supports_target>")
	-- Advanced Lighting Scenes in versione ridotta: la scena arriva come SET_BRIGHTNESS_TARGET / SET_COLOR_TARGET
	t.contains(xml, "<reduced_als_support>true</reduced_als_support>")
	t.falsy(xml:find("<advanced_scene_support>true", 1, true))
	t.contains(xml, "<supports_color>true</supports_color>")
	t.contains(xml, "<supports_color_correlated_temperature>false</supports_color_correlated_temperature>")
	t.contains(xml, "<color_rate_behavior>0</color_rate_behavior>")
	t.contains(xml, "<color_rate_max>0</color_rate_max>")
	t.contains(xml, "<brightness_rate_max>30000</brightness_rate_max>")
	-- il campo "Ramp Rate" di Programming usa l'intervallo click_rate_min/max (default max = 1: disabilitato)
	t.contains(xml, "<click_rate_min>0</click_rate_min>")
	t.contains(xml, "<click_rate_max>30000</click_rate_max>")
end)

t.test("script non cifrato e senza jit; OS minimo 3.3.0", function()
	t.contains(xml, '<script file="driver.lua" encryption="0"></script>')
	t.falsy(xml:find('jit="1"', 1, true))
	t.contains(xml, "<minimum_os_version>3.3.0</minimum_os_version>")
end)

t.test("proprieta' attese presenti e nomi unici", function()
	local names, seen = {}, {}
	for name in xml:gmatch("<property>%s*<name>([^<]+)</name>") do
		t.falsy(seen[name], "proprieta' duplicata: " .. name)
		seen[name] = true
		names[#names + 1] = name
	end
	for _, expected in ipairs({ "IP Address", "Port", "Poll Interval", "Connection Status", "Device Name", "Model",
		"Firmware", "Generation", "LED Count", "LED Profile", "Device Timer", "Log Level", "Log Mode",
		"Ramp Emulation", "Color Fallback", "Turn On Behavior" }) do
		t.truthy(seen[expected], "manca la proprieta' " .. expected)
	end
	-- nessun token fra le proprieta'
	for _, n in ipairs(names) do t.falsy(n:lower():find("token", 1, true), "proprieta' sospetta: " .. n) end
end)

t.test("comando di programmazione RAMP_BRIGHTNESS dichiarato e gestito", function()
	t.contains(xml, "<name>RAMP_BRIGHTNESS</name>")
	t.contains(read("src/twinkly/commands.lua"), "RAMP_BRIGHTNESS = function")
	t.contains(xml, "<ramp_level>true</ramp_level>")
	t.contains(xml, "<set_level>true</set_level>")
	t.contains(xml, "<on_off>true</on_off>")
	t.contains(xml, "<has_extras>true</has_extras>")   -- scheda Extras (M3b)   -- abilita i comandi On/Off in Programming
end)

t.test("azioni: ogni <command> di un'azione e' gestito da commands.lua", function()
	local src = read("src/twinkly/commands.lua")
	local count = 0
	for cmd in xml:gmatch("<action>.-<command>([^<]+)</command>") do
		count = count + 1
		t.contains(src, cmd .. " = function", "azione senza handler: " .. cmd)
	end
	t.truthy(count >= 3)
end)

t.test("XML ben formato: tag aperti e chiusi in numero uguale", function()
	local opens, closes = {}, {}
	for tag in xml:gmatch("<([%a_][%w_]*)[^>/]*>") do opens[tag] = (opens[tag] or 0) + 1 end
	for tag in xml:gmatch("</([%a_][%w_]*)>") do closes[tag] = (closes[tag] or 0) + 1 end
	for tag, n in pairs(opens) do t.eq(closes[tag] or 0, n, "tag <" .. tag .. ">") end
end)

t.test("eventi, comandi di programmazione, proprieta' Effect (DYNAMIC_LIST) e azioni dichiarati e gestiti", function()
	for _, ev in ipairs({ "Effect Changed", "Device Online", "Device Offline" }) do
		t.contains(xml, "<name>" .. ev .. "</name>")
		t.contains(read("src/driver.lua"), '"' .. ev .. '"')
	end
	local ids = {}
	for id in xml:gmatch("<event>%s*<id>(%d+)</id>") do
		t.falsy(ids[id], "id evento duplicato")
		ids[id] = true
	end
	t.truthy(xml:match("<name>Effect</name>%s*<description>[^<]*</description>%s*<type>DYNAMIC_LIST</type>"))
	-- ogni comando di <commands> e ogni <command> di <actions> ha un gestore in commands.lua
	local cmds = read("src/twinkly/commands.lua")
	local section = xml:match("<commands>(.-)</commands>")
	local count = 0
	for name in section:gmatch("<command>%s*<name>([^<]+)</name>") do
		local key = name:upper():gsub("[%s%-]+", "_")
		t.contains(cmds, key .. " = function", "comando senza gestore: " .. name)
		count = count + 1
	end
	t.truthy(count >= 8, "attesi almeno 8 comandi, trovati " .. count)
	for key in xml:gmatch("<action>%s*<name>[^<]+</name>%s*<command>([^<]+)</command>") do
		t.contains(cmds, key .. " = function", "azione senza gestore: " .. key)
	end
	-- e viceversa: le azioni che i test e la documentazione citano devono essere dichiarate in driver.xml
	for _, key in ipairs({ "REFRESH_STATUS", "RECONNECT", "DUMP_STATE", "DUMP_EXTRAS", "RESEND_EXTRAS", "REFRESH_EFFECTS",
		"NEXT_EFFECT", "PREVIOUS_EFFECT" }) do
		t.contains(xml, "<command>" .. key .. "</command>", "azione non dichiarata in driver.xml: " .. key)
	end
end)

t.finish()
