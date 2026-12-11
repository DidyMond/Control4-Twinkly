-- ============================================================
-- tests/support/fake_c4.lua - ambiente DriverWorks finto per i test
--
--   local fake = require "tests.support.fake_c4"
--   local env = fake.install()
--   env.advance(2500)          -- fa scorrere il tempo simulato (ms), eseguendo i timer
--   env.requests               -- richieste C4:url() in attesa di risposta
--   env.respond(req, 200, body)  -- risposta HTTP a una richiesta
--   env.fail(req, 28, "timeout") -- errore di trasporto
--   env.responder = function(req) return 200, body end -- risposta automatica
--   env.settle()               -- consegna le risposte automatiche finche' non resta nulla
--   env.notifies               -- SendToProxy catturati: { binding, command, params, kind }
--
-- Il tempo e' virtuale: nessuno sleep, i test sono deterministici.
-- install() scarica anche i moduli del driver da package.loaded: ogni test riparte pulito.
-- ============================================================

local F = {}

local OUR_MODULES = {
	"lib.log", "lib.timer", "lib.util", "lib.json", "lib.queue",
	"twinkly.protocol", "twinkly.http", "twinkly.auth", "twinkly.client",
	"twinkly.color", "twinkly.ramp", "twinkly.gallery", "twinkly.effects", "twinkly.extras", "twinkly.extras_ui",
		"twinkly.discovery", "twinkly.finder", "twinkly.healing",
		"twinkly.device", "twinkly.light",
	"twinkly.commands",
}

function F.install()
	for _, name in ipairs(OUR_MODULES) do package.loaded[name] = nil end

	local env = {
		now = 0,
		timers = {},       -- id -> { at = ms }
		next_timer = 1,
		persist = {},
		updates = {},      -- { name, value }
		notifies = {},     -- { binding, command, params, kind }
		sent_log = {},
		errorlog = {},
		printed = {},
		variables = {},
		added = {},
		requests = {},     -- richieste C4:url in attesa
		history = {},      -- tutte le richieste fatte, in ordine
		next_request = 1,
		responder = nil,
		fired = {},        -- eventi lanciati con C4:FireEvent, in ordine
		lists = {},        -- proprieta' -> ultimo elenco di C4:UpdatePropertyList (stringa)
		net = {},          -- chiamate di rete UDP: { passo, ... }
		net_fail = {},     -- passo -> true: la chiamata solleva un errore
		controller_ip = nil, -- C4:GetControllerNetworkAddress()
	}

	Properties = {
		["IP Address"] = "192.168.1.50",
		["Port"] = "80",
		["Poll Interval"] = "10",
		["Log Level"] = "5 - Debug",
		["Log Mode"] = "Print",
	}

	C4 = {}
	function C4:AddTimer(ms, units)
		local id = env.next_timer
		env.next_timer = id + 1
		env.timers[id] = { at = env.now + ms }
		return id
	end
	function C4:KillTimer(id) env.timers[id] = nil end
	-- come il vero: una chiave mai scritta restituisce ZERO valori (non nil)
	function C4:PersistGetValue(key)
		if env.persist[key] == nil then return end
		return env.persist[key]
	end
	function C4:PersistSetValue(key, value) env.persist[key] = value end
	function C4:GetDriverConfigInfo(key)
		if key == "version" then return env.driver_version end
	end
	function C4:UpdateProperty(name, value)
		Properties[name] = value
		env.updates[#env.updates + 1] = { name, value }
	end
	function C4:SendToProxy(binding, command, params, kind)
		env.notifies[#env.notifies + 1] = { binding = binding, command = command, params = params, kind = kind }
	end
	function C4:ErrorLog(line) env.errorlog[#env.errorlog + 1] = line end
	function C4:AddVariable(name, value, varType)
		env.added[#env.added + 1] = name
		env.variables[name] = value
	end
	function C4:SetVariable(name, value) env.variables[name] = value end
	function C4:GetDeviceID() return 100 end
	function C4:GetProxyDevicesById(id) return 101 end
	function C4:GetDeviceVariable(id, var)
		if id == 101 and var == 6661 then return env.proxy_caps end
	end
	function C4:FireEvent(name) env.fired[#env.fired + 1] = name end
	function C4:UpdatePropertyList(name, items) env.lists[name] = items end

	-- Rete dinamica UDP (discovery): le chiamate si registrano in env.net; env.net_fail[passo] = true le fa fallire
	local function net_call(step, ...)
		env.net[#env.net + 1] = { step, ... }
		if env.net_fail[step] then error("simulated failure of " .. step) end
	end
	function C4:CreateNetworkConnection(id, address, kind) net_call("CreateNetworkConnection", id, address, kind) end
	function C4:NetPortOptions(id, port, kind, options) net_call("NetPortOptions", id, port, kind, options) end
	function C4:NetConnect(id, port, kind) net_call("NetConnect", id, port, kind) end
	function C4:SendToNetwork(id, port, data) net_call("SendToNetwork", id, port, data) end
	function C4:NetDisconnect(id, port) net_call("NetDisconnect", id, port) end
	function C4:GetControllerNetworkAddress() return env.controller_ip end

	-- Conversioni colore di RIFERIMENTO (sRGB D65, con gamma) SOLO per i test: il driver usa sempre
	-- C4:ColorXYtoRGB / C4:ColorRGBtoXY veri. Servono a rendere coerente il ciclo xy -> RGB -> xy.
	local function encode(v)
		if v <= 0.0031308 then return 12.92 * v end
		return 1.055 * v ^ (1 / 2.4) - 0.055
	end
	local function decode(v)
		if v <= 0.04045 then return v / 12.92 end
		return ((v + 0.055) / 1.055) ^ 2.4
	end
	function C4:ColorXYtoRGB(x, y, scale, gamut)
		assert(y > 0, "y deve essere > 0")
		scale = scale or 255
		local X, Z = x / y, (1 - x - y) / y
		local r = 3.2406 * X - 1.5372 - 0.4986 * Z
		local g = -0.9689 * X + 1.8758 + 0.0415 * Z
		local b = 0.0557 * X - 0.2040 + 1.0570 * Z
		local m = math.max(r, g, b)
		if m <= 0 then return 0, 0, 0 end
		r, g, b = math.max(r / m, 0), math.max(g / m, 0), math.max(b / m, 0)
		return encode(r) * scale, encode(g) * scale, encode(b) * scale
	end
	function C4:ColorRGBtoXY(r, g, b, scale, gamut)
		scale = scale or 255
		r, g, b = decode(r / scale), decode(g / scale), decode(b / scale)
		local X = 0.4124 * r + 0.3576 * g + 0.1805 * b
		local Y = 0.2126 * r + 0.7152 * g + 0.0722 * b
		local Z = 0.0193 * r + 0.1192 * g + 0.9505 * b
		local sum = X + Y + Z
		return X / sum, Y / sum
	end

	-- C4:url(): oggetto concatenabile come quello vero (OnDone / SetOptions / Get|Post|Custom)
	function C4:url()
		local req = { options = {} }
		local obj = {}
		function obj:OnDone(fn) req.on_done = fn return obj end
		function obj:SetOptions(t) for k, v in pairs(t) do req.options[k] = v end return obj end
		function obj:SetOption(k, v) req.options[k] = v return obj end
		function obj:Get(url, headers)
			req.method, req.url, req.headers = "GET", url, headers or {}
			return obj:_start()
		end
		function obj:Post(url, data, headers)
			req.method, req.url, req.body, req.headers = "POST", url, data, headers or {}
			return obj:_start()
		end
		function obj:Custom(url, method, data, headers)
			req.method, req.url, req.body, req.headers = method, url, data, headers or {}
			return obj:_start()
		end
		function obj:_start()
			req.id = env.next_request
			env.next_request = env.next_request + 1
			req.path = (req.url:gsub("^https?://[^/]+/xled/v1/", ""))
			req.at = env.now
			env.requests[#env.requests + 1] = req
			env.history[#env.history + 1] = req
			return obj
		end
		function obj:TicketId() return req.id end
		return obj
	end

	-- ---- helper per i test ----
	local function remove_request(req)
		for i, r in ipairs(env.requests) do
			if r == req then table.remove(env.requests, i) return end
		end
	end

	function env.respond(req, code, body)
		remove_request(req)
		req.on_done(nil, { { code = code, body = body or "", headers = {} } }, 0, "")
	end

	function env.fail(req, errCode, errMsg)
		remove_request(req)
		req.on_done(nil, {}, errCode or 28, errMsg or "Operation timed out")
	end

	-- Consegna le risposte del responder finche' non ci sono piu' richieste in attesa.
	-- Il responder restituisce code, body oppure nil, errCode, errMsg (errore di trasporto)
	-- oppure "hang" (nessuna risposta: la richiesta resta in attesa).
	function env.settle()
		local guard = 0
		while env.responder do
			guard = guard + 1
			if guard > 500 then error("settle(): troppe richieste, ciclo infinito?") end
			local target
			for _, r in ipairs(env.requests) do
				if not r.hung then target = r break end
			end
			if not target then return end
			local a, b, c = env.responder(target)
			if a == "hang" then
				target.hung = true
			elseif a == nil then
				env.fail(target, b, c)
			else
				env.respond(target, a, b)
			end
		end
	end

	-- Fa scorrere il tempo simulato eseguendo i timer in ordine di scadenza; dopo ogni timer
	-- consegna le risposte automatiche (la rete e' istantanea nel tempo simulato).
	function env.advance(ms)
		local target = env.now + ms
		env.settle()
		while true do
			local best_id, best_at
			for id, t in pairs(env.timers) do
				if t.at <= target and (not best_at or t.at < best_at or (t.at == best_at and id < best_id)) then
					best_id, best_at = id, t.at
				end
			end
			if not best_id then break end
			env.now = best_at
			env.timers[best_id] = nil
			require("lib.timer").fire(best_id)
			env.settle()
		end
		env.now = target
	end

	function env.pending_timers()
		local n = 0
		for _ in pairs(env.timers) do n = n + 1 end
		return n
	end

	-- Richieste fatte (storia) filtrate per metodo e/o percorso.
	function env.calls(method, path)
		local out = {}
		for _, r in ipairs(env.history) do
			if (not method or r.method == method) and (not path or r.path == path) then out[#out + 1] = r end
		end
		return out
	end

	function env.notifies_of(command)
		local out = {}
		for _, n in ipairs(env.notifies) do
			if n.command == command then out[#out + 1] = n end
		end
		return out
	end

	function env.last_notify(command)
		local list = env.notifies_of(command)
		return list[#list]
	end

	function env.clear_notifies() env.notifies = {} end
	function env.clear_history() env.history = {} end

	-- Cattura print() in env.printed
	local real_print = print
	function env.capture_print()
		print = function(line) env.printed[#env.printed + 1] = tostring(line) end
	end
	function env.restore_print() print = real_print end

	-- Log pulito e silenzioso di default (i test accendono cio' che serve)
	local log = require "lib.log"
	log.set_sinks({
		print = function(line) env.printed[#env.printed + 1] = line end,
		log = function(line) env.errorlog[#env.errorlog + 1] = line end,
	})
	log.set_mode("Print")
	log.set_level(5)

	return env
end

return F
