-- ============================================================
-- driver.lua - ENTRY POINT
-- Twinkly - driver DriverWorks per Control4 (proxy light_v2, API REST locale)
--
-- Solo handler Director e wiring: la logica sta in lib/ e twinkly/.
-- ============================================================

local log = require "lib.log"
local timer = require "lib.timer"
local util = require "lib.util"
local Http = require "twinkly.http"
local Auth = require "twinkly.auth"
local Client = require "twinkly.client"
local Device = require "twinkly.device"
local Light = require "twinkly.light"
local Color = require "twinkly.color"
local Commands = require "twinkly.commands"
local ExtrasUI = require "twinkly.extras_ui"
local protocol = require "twinkly.protocol"
local discovery = require "twinkly.discovery"
local Finder = require "twinkly.finder"
local Healing = require "twinkly.healing"

local TAG = "DRIVER"
local LIGHT_BINDING = 5001
local UDP_BINDING = 6001          -- rete dinamica UDP per la discovery (esperimento su OS 3.x)
local UDP_WAIT_MS = 3000

-- ------------------------------------------------------------
-- Esegue fn in pcall e logga l'errore invece di lasciarlo salire a
-- Director, che interromperebbe in silenzio quella catena di esecuzione
-- (es. il polling si fermerebbe fino al reload del driver).
-- ------------------------------------------------------------
local function safe(context, fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then
		log.unhandled(TAG, "unhandled error in " .. context .. " -> " .. tostring(err))
	end
	return ok
end

local function set_property(name, value)
	value = (value == nil) and "" or tostring(value)
	if Properties[name] ~= value then
		C4:UpdateProperty(name, value)
	end
end

local function set_variable(name, value)
	C4:SetVariable(name, tostring(value))
end

-- Solo l'host: tollera "http://192.168.1.50/" e spazi incollati.
local function clean_host(raw)
	local host = util.trim(raw)
	host = host:gsub("^%a+://", ""):gsub("[/?#].*$", "")
	if host == "" then return nil end
	return host
end

local function base_url()
	local host = clean_host(Properties["IP Address"])
	if not host then return nil end
	local port = util.to_number(Properties["Port"]) or 80
	if host:find(":", 1, true) then
		return "http://" .. host .. "/xled/v1/"       -- l'utente ha scritto host:porta
	end
	return string.format("http://%s:%d/xled/v1/", host, port)
end

local function now_ms() return os.time() * 1000 end

local function fire_event(name)
	C4:FireEvent(name)
	log.debug(TAG, "event fired: " .. name)
end

-- Voce corrente della galleria e stato online per gli eventi: servono per non generare eventi doppi
local current_effect_label = ""
local last_online = nil
local gallery_labels = {}

-- ------------------------------------------------------------
-- Composizione
-- ------------------------------------------------------------
local healing -- ritrova il Twinkly se cambia IP (creato dopo il device)

local http = Http.new({ base = base_url })
local auth = Auth.new({ http = http, clock = os.time })
local client = Client.new({ http = http, auth = auth, now = now_ms })

-- Le conversioni xy <-> RGB sono quelle di Control4 (OS >= 3.3.0): scala 255, gamut sRGB
local colour = Color.new({
	xy_to_rgb = function(x, y) return C4:ColorXYtoRGB(x, y, 255, "srgb") end,
	rgb_to_xy = function(r, g, b) return C4:ColorRGBtoXY(r, g, b, 255, "srgb") end,
})

local light -- creato dopo il device (si riferiscono a vicenda)
local extras_ui -- scheda Extras del Navigator (usa la galleria del device)

local device = Device.new({
	client = client,
	auth = auth,
	now = now_ms,
	persist = {
		-- PersistGetValue per una chiave mai scritta non restituisce NIENTE (zero valori, non nil):
		-- passato direttamente a tonumber() darebbe "bad argument #1 (value expected)"
		get = function(key)
			local value = C4:PersistGetValue(key)
			return value
		end,
		set = function(key, value) C4:PersistSetValue(key, value) end,
	},
	handlers = {
		on_status = function(text)
			set_property("Connection Status", text)
			log.info(TAG, "status -> " .. text)
		end,
		on_online = function(online)
			set_variable("ONLINE", online and 1 or 0)
			if online then
				if healing then healing:on_online() end
				-- ultimo indirizzo buono: dice in quale sottorete cercare se la proprieta' si svuota
				local host = clean_host(Properties["IP Address"])
				if host and C4:PersistGetValue("last_ip") ~= host then C4:PersistSetValue("last_ip", host) end
			end
			if light then light:on_online(online) end
			local was = last_online
			last_online = online
			-- il primo stato "offline" e' quello di partenza, non una transizione
			if was ~= online and not (was == nil and online == false) then
				fire_event(online and "Device Online" or "Device Offline")
			end
		end,
		-- la galleria (movies + effetti) e' cambiata: aggiorna la lista della proprieta' "Effect"
		on_gallery = function(entries)
			gallery_labels = {}
			for i, e in ipairs(entries) do gallery_labels[i] = e.label end
			-- come negli esempi ufficiali: voce vuota in testa, elementi separati da virgola
			C4:UpdatePropertyList("Effect", "," .. table.concat(gallery_labels, ","))
			if current_effect_label ~= "" then set_property("Effect", current_effect_label) end
			log.debug(TAG, "Effect list updated: " .. #gallery_labels .. " entries")
			if extras_ui then extras_ui:on_gallery() end
		end,
		-- il modo (movie, playlist, colore...) e' cambiato: aggiorna la scheda Extras
		on_mode = function()
			if extras_ui then extras_ui:on_effect() end
		end,
		-- la voce corrente e' cambiata (anche da fuori: app Twinkly, programmazione)
		on_effect = function(entry, announce)
			current_effect_label = entry and entry.label or ""
			set_variable("CURRENT_EFFECT_NAME", current_effect_label)
			set_variable("CURRENT_EFFECT_ID", entry and entry.key or "")
			if entry then set_property("Effect", entry.label) end
			if announce and entry then fire_event("Effect Changed") end
			if extras_ui then extras_ui:on_effect() end
		end,
		on_state = function(snapshot, forced)
			set_variable("LED_MODE", snapshot.mode or "")
			if light then light:on_state(snapshot, forced) end
		end,
		on_info = function(info)
			set_property("Device Name", info.name)
			set_property("Model", info.model)
			set_property("Firmware", info.fw)
			set_property("Generation", info.generation)
			set_property("LED Count", info.led_count)
			set_property("LED Profile", info.led_profile)
			set_property("Device Timer", info.timer_text)
			if info.led_count then set_variable("NUMBER_OF_LEDS", info.led_count) end
			if info.fw then set_variable("FIRMWARE", info.fw) end
		end,
		on_caps = function(caps, color_available)
			if light then light:on_caps(caps, color_available) end
		end,
		on_ramp = function(from, to, duration_ms)
			if light then light:on_ramp(from, to, duration_ms) end
		end,
		-- da piu' tentativi nessuna risposta: l'IP e' forse cambiato
		on_lost = function(streak)
			if healing then healing:on_lost(streak) end
		end,
		-- risvegliato dalla sospensione (comando alla luce, Refresh...): la ricerca dell'IP riparte da capo
		on_wake = function()
			if healing then healing:reset_cooldown() end
		end,
	},
})

light = Light.new({
	device = device,
	color = colour,
	send = function(command, params)
		C4:SendToProxy(LIGHT_BINDING, command, params, "NOTIFY")
	end,
})

extras_ui = ExtrasUI.new({
	effects = device.effects,
	find = function() if healing then healing:find_now() end end,
	send = function(command, params)
		C4:SendToProxy(LIGHT_BINDING, command, params, "NOTIFY")
	end,
})

-- Diagnostica: le capability dinamiche che il proxy ha davvero in questo momento (variabile 6661, XML "per le UI").
-- Se qui has_extras e' False dopo il nostro notify, il proxy non l'ha accettata.
local function proxy_capabilities()
	local proxy_id = C4:GetProxyDevicesById(C4:GetDeviceID())
	if not proxy_id then return "no proxy device found" end
	local xml = C4:GetDeviceVariable(proxy_id, 6661)
	return string.format("proxy device %s variable 6661: %s", tostring(proxy_id), tostring(xml))
end

-- ------------------------------------------------------------
-- Ricerca in rete: sonda HTTP, discovery UDP sperimentale, auto-riparazione dell'IP
-- ------------------------------------------------------------
-- Sonda un indirizzo con gestalt (senza token, nessuna scrittura). cb(info | nil)
local function probe_twinkly(ip, cb)
	local port = util.to_number(Properties["Port"]) or 80
	local h = Http.new({
		base = function() return string.format("http://%s:%d/xled/v1/", ip, port) end,
		timeout = 3, connect_timeout = 1,
	})
	h:send({ method = "GET", path = "gestalt" }, function(res)
		if res.kind == "ok" and type(res.data) == "table" then
			local info = protocol.parse_gestalt(res.data)
			if discovery.identity(info) then return cb(info) end
		end
		cb(nil)
	end)
end

-- Discovery UDP (porta 5555) tramite un binding di rete dinamico con la porta sorgente uguale a quella di
-- destinazione, cosi' la risposta unicast del Twinkly rientra qui. Su OS 3.x e' un ESPERIMENTO (nessuna doc
-- dice che un indirizzo di broadcast sia ammesso): ogni passo e' protetto e, se non funziona, resta la scansione.
local udp_created = false
local udp_replies = nil

local function udp_step(name, fn)
	local ok, err = pcall(fn)
	if not ok then log.warn(TAG, "UDP discovery step '" .. name .. "' failed: " .. tostring(err)) end
	return ok
end

local function udp_discover(cb)
	if not udp_created then
		if not udp_step("CreateNetworkConnection", function()
			C4:CreateNetworkConnection(UDP_BINDING, "255.255.255.255", "UDP")
		end) then return cb({}) end
		udp_step("NetPortOptions", function()
			C4:NetPortOptions(UDP_BINDING, discovery.PORT, "UDP", { MIRROR_UDP_PORT = true, SUPPRESS_CONNECTION_EVENTS = true })
		end)
		udp_step("NetConnect", function() C4:NetConnect(UDP_BINDING, discovery.PORT, "UDP") end)
		udp_created = true
	end
	local replies = {}
	udp_replies = replies
	if not udp_step("SendToNetwork", function()
		C4:SendToNetwork(UDP_BINDING, discovery.PORT, discovery.REQUEST)
	end) then
		udp_replies = nil
		return cb({})
	end
	timer.after(UDP_WAIT_MS, function()
		udp_replies = nil
		cb(replies)
	end)
end

-- IP nuovo trovato: si aggiorna la proprieta' e si riparte da capo (come se l'avesse scritto l'utente)
local function adopt_ip(ip)
	set_property("IP Address", ip)
	device:reset()
	if base_url() then device:start() end
end

healing = Healing.new({
	device = device,
	finder = Finder.new({ probe = probe_twinkly, udp = udp_discover }),
	enabled = function() return Properties["Auto Find IP"] ~= "No" end,
	current_ip = function() return clean_host(Properties["IP Address"]) end,
	-- da dove ricavare la sottorete quando la proprieta' e' vuota o sbagliata: ultimo IP buono, poi il controller
	fallback_ips = function()
		local list = {}
		local last = C4:PersistGetValue("last_ip")
		if type(last) == "string" and last ~= "" then list[#list + 1] = last end
		local ok, controller = pcall(function() return C4:GetControllerNetworkAddress() end)
		if ok and type(controller) == "string" and controller ~= "" then list[#list + 1] = controller end
		return list
	end,
	set_ip = adopt_ip,
	on_found_list = function(results)
		local parts = {}
		for i, r in ipairs(results) do parts[i] = string.format("%s %s", tostring(r.info.name or "Twinkly"), r.ip) end
		set_property("Discovered Devices", table.concat(parts, "; "))
	end,
	now = now_ms,
})

local commands = Commands.new({ device = device, extras = extras_ui, proxy_caps = proxy_capabilities,
	healing = healing })

-- Ramp Emulation (On/Off) e Color Fallback (Off/On): impostazioni del driver, non del dispositivo
local function apply_behaviour_properties()
	device:set_ramp_enabled(Properties["Ramp Emulation"] ~= "Off")
	device:set_color_fallback(Properties["Color Fallback"] == "On")
	device:set_restore_on_state(Properties["Turn On Behavior"] ~= "Apply Control4 On Color")
	device.effects:set_show_builtin(Properties["Show Built-in Effects"] ~= "No")
	device.effects:set_turn_on_movie(Properties["Movie On Turn On"])
end

local function apply_log_properties()
	log.set_level(Properties["Log Level"])
	log.set_mode(Properties["Log Mode"])
end

-- ------------------------------------------------------------
-- Callback standard DriverWorks
-- ------------------------------------------------------------
function OnDriverInit()
	safe("OnDriverInit", function()
		apply_log_properties()
		log.info("LIFECYCLE", "OnDriverInit")
		math.randomseed(os.time())
		-- le variabili vanno create in OnDriverInit
		C4:AddVariable("ONLINE", "0", "BOOL")
		C4:AddVariable("LED_MODE", "", "STRING")
		C4:AddVariable("NUMBER_OF_LEDS", "0", "NUMBER")
		C4:AddVariable("FIRMWARE", "", "STRING")
		C4:AddVariable("CURRENT_EFFECT_NAME", "", "STRING")
		C4:AddVariable("CURRENT_EFFECT_ID", "", "STRING")
	end)
end

function OnDriverLateInit()
	safe("OnDriverLateInit", function()
		log.info("LIFECYCLE", "OnDriverLateInit")
		-- Composer conserva il valore delle proprieta' gia' presenti nel progetto: dopo un aggiornamento del driver il
		-- "default" di Driver Version non si applica piu'. La versione vera si legge dal driver in esecuzione.
		local ok, version = pcall(function() return C4:GetDriverConfigInfo("version") end)
		if ok and type(version) == "string" and version ~= "" then set_property("Driver Version", version) end
		device:set_poll_interval(Properties["Poll Interval"])
		apply_behaviour_properties()
		if Properties["Ramp Emulation"] == "Off" then light:on_ramp_setting(false) end
		-- il proxy parte "online" per compatibilita': si dichiara subito lo stato vero
		light:on_online(false)
		if base_url() then
			device:start()
		else
			set_property("Connection Status", "Set the IP Address")
			log.info("LIFECYCLE", "no IP address yet: set the IP Address property")
		end
	end)
end

function OnDriverDestroyed()
	safe("OnDriverDestroyed", function()
		healing.finder:cancel()
		device:stop()
		timer.cancel_all()
	end)
end

function OnTimerExpired(idTimer)
	safe("OnTimerExpired(idTimer=" .. tostring(idTimer) .. ")", timer.fire, idTimer)
end

function OnPropertyChanged(strProperty)
	safe("OnPropertyChanged(property=" .. tostring(strProperty) .. ")", function()
		local value = Properties[strProperty]
		log.debug("LIFECYCLE", "property changed -> " .. tostring(strProperty))

		if strProperty == "Log Level" or strProperty == "Log Mode" then
			apply_log_properties()
			log.info("LIFECYCLE", strProperty .. " -> " .. tostring(value))

		elseif strProperty == "IP Address" or strProperty == "Port" then
			log.info("LIFECYCLE", strProperty .. " changed: reconnecting")
			healing:reset_cooldown()
			device:reset()
			if base_url() then
				device:start()
			else
				set_property("Connection Status", "Set the IP Address")
			end

		elseif strProperty == "Poll Interval" then
			device:set_poll_interval(value)

		elseif strProperty == "Ramp Emulation" then
			device:set_ramp_enabled(value ~= "Off")
			light:on_ramp_setting(value ~= "Off")

		elseif strProperty == "Turn On Behavior" then
			device:set_restore_on_state(value ~= "Apply Control4 On Color")

		elseif strProperty == "Effect" then
			-- scegliere una voce della lista la suona; il driver stesso aggiorna la proprieta' con la voce corrente
			if value ~= "" and value ~= current_effect_label then device.effects:select_label(value) end

		elseif strProperty == "Movie On Turn On" then
			device.effects:set_turn_on_movie(value)
			log.info("LIFECYCLE", "Movie On Turn On -> " .. tostring(value))

		elseif strProperty == "Show Built-in Effects" then
			device.effects:set_show_builtin(value ~= "No")

		elseif strProperty == "Color Fallback" then
			device:set_color_fallback(value == "On")
			if device:is_online() then light:on_caps(device.caps, device:color_available()) end
		end
	end)
end

function ReceivedFromProxy(idBinding, strCommand, tParams)
	local response
	safe("ReceivedFromProxy(idBinding=" .. tostring(idBinding) .. ", command=" .. tostring(strCommand) .. ")",
		function()
			if idBinding ~= LIGHT_BINDING then
				log.debug(TAG, "command from unknown proxy binding " .. tostring(idBinding))
			elseif extras_ui:handles(strCommand) then
				-- Extras: i GET_EXTRAS_* ricevono anche l'XML come valore di ritorno (oltre al notify)
				response = extras_ui:handle(strCommand, tParams)
			else
				light:handle(strCommand, tParams)
			end
		end)
	return response
end

-- Risposte UDP della discovery (il Twinkly risponde in unicast: l'IP e' nel datagramma, non nel mittente)
function ReceivedFromNetwork(idBinding, nPort, strData)
	safe("ReceivedFromNetwork(idBinding=" .. tostring(idBinding) .. ")", function()
		if idBinding ~= UDP_BINDING then return end
		local dev = discovery.parse_reply(strData)
		if not dev then
			-- il binding vede anche il nostro stesso datagramma (9 byte) e quelli che altri client mandano in broadcast
			log.debug(TAG, "UDP datagram ignored (" .. tostring(strData and #strData) .. " bytes, not a Twinkly answer)")
			return
		end
		if not udp_replies then return end
		for _, d in ipairs(udp_replies) do
			if d.ip == dev.ip then return end
		end
		udp_replies[#udp_replies + 1] = dev
		log.info(TAG, string.format("UDP answer: %s at %s", dev.name, dev.ip))
	end)
end

-- Elenco dei parametri DYNAMIC_LIST dei comandi di programmazione (funzione globale cercata da Director)
function GetCommandParamList(strCommand, strParam)
	if strCommand == "Select Effect" and strParam == "Effect" then
		local items = {}
		for i, label in ipairs(gallery_labels) do items[i] = label end
		return items
	end
	return nil
end

function ExecuteCommand(strCommand, tParams)
	safe("ExecuteCommand(command=" .. tostring(strCommand) .. ")", commands.execute, strCommand, tParams)
end
