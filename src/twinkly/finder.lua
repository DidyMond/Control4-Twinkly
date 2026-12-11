-- ============================================================
-- twinkly/finder.lua - cerca i Twinkly della rete locale
--
-- Due strade, nell'ordine:
--   1. discovery UDP (opts.udp, facoltativa e sperimentale su OS 3.x): un datagramma, pochi secondi di ascolto
--   2. scansione della /24: GET gestalt su .1-.254 con poche richieste in parallelo
-- Ogni candidato e' verificato con gestalt: l'identita' (MAC) dice se e' proprio il nostro Twinkly.
--
--   local f = Finder.new({ probe = fn(ip, cb(info|nil)), udp = fn(cb(list of {ip,name}))|nil })
--   f:search({ prefix = "192.168.1", want = "a1b2c3d4e5f6" | nil }, function(results, matched) ... end)
--
-- results = lista di { ip, info } dei Twinkly trovati; matched = la voce con identita' `want` (se c'e').
-- Una ricerca alla volta (search ritorna false se e' gia' in corso).
-- ============================================================

local log = require "lib.log"
local discovery = require "twinkly.discovery"

local TAG = "FIND"

local M = {}
M.__index = M

local POOL = 8

function M.new(opts)
	return setmetatable({
		probe = opts.probe,
		udp = opts.udp,
		pool = opts.pool or POOL,
		busy = false,
		gen = 0,
	}, M)
end

function M:is_busy()
	return self.busy
end

-- Abbandona la ricerca in corso (le risposte in volo vengono ignorate)
function M:cancel()
	self.gen = self.gen + 1
	self.busy = false
end

-- Sonda gli IP con al massimo `pool` richieste insieme. cb(matched) una volta sola.
local function probe_many(self, ips, want, gen, results, seen, cb)
	local i, active, finished = 0, 0, false
	local matched
	local function finish()
		if finished then return end
		finished = true
		cb(matched)
	end
	local function pump()
		if finished or gen ~= self.gen then return end
		while active < self.pool and i < #ips and not matched do
			i = i + 1
			local ip = ips[i]
			if not seen[ip] then
				seen[ip] = true
				active = active + 1
				self.probe(ip, function(info)
					active = active - 1
					if gen ~= self.gen then return end
					if info then
						local entry = { ip = ip, info = info }
						results[#results + 1] = entry
						log.debug(TAG, string.format("Twinkly at %s: %s id=%s", ip, tostring(info.name),
							tostring(discovery.identity(info))))
						if want and discovery.matches(info, want) then matched = entry end
					end
					pump()
				end)
			end
		end
		if matched or (active == 0 and i >= #ips) then finish() end
	end
	pump()
end

function M:search(opts, cb)
	if self.busy then return false end
	self.busy = true
	self.gen = self.gen + 1
	local gen = self.gen
	local results, seen = {}, {}
	local want = opts.want

	local function finish(matched)
		if gen ~= self.gen then return end
		self.busy = false
		cb(results, matched)
	end

	local function scan()
		if gen ~= self.gen then return end
		if not opts.prefix then
			log.info(TAG, "no subnet to scan (no known IP address)")
			return finish(nil)
		end
		log.info(TAG, "scanning " .. opts.prefix .. ".1-254 for Twinkly lights")
		probe_many(self, discovery.hosts(opts.prefix), want, gen, results, seen, finish)
	end

	if not self.udp then return scan() or true end

	self.udp(function(devices)
		if gen ~= self.gen then return end
		local ips = {}
		for _, d in ipairs(devices or {}) do ips[#ips + 1] = d.ip end
		log.info(TAG, string.format("UDP discovery: %d answer(s)", #ips))
		if #ips == 0 then return scan() end
		probe_many(self, ips, want, gen, results, seen, function(matched)
			if matched then return finish(matched) end
			-- elenco senza identita' da cercare: basta quello che ha risposto; altrimenti si continua con la scansione
			if not want and #results > 0 then return finish(nil) end
			scan()
		end)
	end)
	return true
end

return M
