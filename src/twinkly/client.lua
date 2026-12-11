-- ============================================================
-- twinkly/client.lua - richieste serializzate, con token e retry su 401
--
-- Unisce coda (lib/queue), trasporto (http) e autenticazione (auth): ogni
-- richiesta e' UN job della coda, quindi login, verify, richiesta ed eventuale
-- retry avvengono tutti dentro la stessa "finestra" a una richiesta alla volta.
--
--   client:request({
--     method = "GET", path = "led/mode",
--     authed = true,        -- default true; false per gestalt/fw/version/status/login
--     priority = 2,         -- 1 comando utente | 2 conferma | 3 polling
--     key = "poll",         -- un job in attesa con la stessa chiave e' sostituito
--     body = { ... },       -- tabella, codificata in JSON
--   }, function(res) ... end)
--
-- res: come http (protocol.classify), piu'
--   { kind = "auth_failed", err = "contention"|"login"|"verify"|"transport" }
--   { kind = "dropped", reason = "superseded"|"expired"|"overflow"|"cleared" }
-- La callback e' chiamata UNA volta per richiesta, sempre.
-- ============================================================

local log = require "lib.log"
local queue = require "lib.queue"

local TAG = "HTTP"

local M = {}
M.__index = M

local COMMAND_EXPIRES_MS = 10000

-- opts: http, auth, now (function -> ms)
function M.new(opts)
	local self = setmetatable({
		http = opts.http,
		auth = opts.auth,
	}, M)
	self.queue = queue.new({
		max = 20,
		now = opts.now,
		on_error = function(err) log.unhandled(TAG, "error in request job: " .. tostring(err)) end,
	})
	return self
end

function M:request(req, cb)
	local authed = req.authed ~= false
	local priority = req.priority or 2
	local called = false
	local function reply(res)
		if called then return end
		called = true
		local ok, err = pcall(cb, res)
		if not ok then log.unhandled(TAG, "error in request callback: " .. tostring(err)) end
	end

	self.queue:push({
		priority = priority,
		key = req.key,
		expires = req.expires or ((priority == 1) and COMMAND_EXPIRES_MS or nil),
		on_drop = function(reason) reply({ kind = "dropped", reason = reason }) end,
		fn = function(done)
			local function finish(res)
				reply(res)
				done()
			end

			local function send(retried)
				local token = authed and self.auth:token() or nil
				self.http:send({ method = req.method, path = req.path, body = req.body, raw = req.raw,
					content_type = req.content_type, token = token }, function(res)
					if authed and res.kind == "unauthorized" and not retried then
						-- token scaduto o scalzato da un altro client: un solo retry con login nuovo
						self.auth:invalidate("401")
						self.auth:ensure(function(ok, err)
							if not ok then
								finish({ kind = "auth_failed", err = err })
							else
								send(true)
							end
						end)
						return
					end
					finish(res)
				end)
			end

			if authed then
				self.auth:ensure(function(ok, err)
					if not ok then
						finish({ kind = "auth_failed", err = err })
					else
						send(false)
					end
				end)
			else
				send(true)
			end
		end,
	})
end

-- Svuota le richieste in attesa (offline, cambio IP, spegnimento del driver).
function M:clear(reason)
	self.queue:clear(reason)
end

function M:pending()
	return self.queue:length()
end

return M
