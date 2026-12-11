-- ============================================================
-- twinkly/http.lua - trasporto HTTP verso un Twinkly (usa C4:url)
--
-- UNA richiesta, nessuna coda e nessuna autenticazione: la coda e il token
-- stanno in client.lua / auth.lua. Un oggetto C4:url non e' riutilizzabile
-- (documentato), quindi se ne crea uno per ogni richiesta.
--
--   local http = Http.new({ base = function() return "http://192.168.1.50:80/xled/v1/" end })
--   http:send({ method = "GET", path = "gestalt" }, function(res) ... end)
--
-- res = risultato di protocol.classify() oppure
--       { kind = "transport", err = "..." } (rete giu', timeout, rifiuto di connessione).
-- La callback e' chiamata UNA sola volta, anche se Director non richiama mai
-- OnDone: un watchdog chiude la richiesta (altrimenti la coda si bloccherebbe).
-- ============================================================

local log = require "lib.log"
local json = require "lib.json"
local timer = require "lib.timer"
local protocol = require "twinkly.protocol"

local TAG = "HTTP"

local M = {}
M.__index = M

local DEFAULT_TIMEOUT_S = 8
local CONNECT_TIMEOUT_S = 4

function M.new(opts)
	return setmetatable({
		base = opts.base,                          -- function() -> "http://host:port/xled/v1/"
		timeout = opts.timeout or DEFAULT_TIMEOUT_S,
		connect_timeout = opts.connect_timeout or CONNECT_TIMEOUT_S,
		seq = 0,
	}, M)
end

-- req = { method, path, body (tabella, codificata in JSON), raw (stringa gia' pronta),
--         token, content_type }
function M:send(req, cb)
	self.seq = self.seq + 1
	local id = self.seq
	local method = req.method or "GET"
	local base = self.base()
	if not base then
		cb({ kind = "transport", err = "no IP address configured" })
		return
	end
	local url = base .. req.path

	local payload = req.raw
	if payload == nil and req.body ~= nil then
		local encoded, err = json.encode(req.body)
		if not encoded then
			cb({ kind = "transport", err = "cannot encode body: " .. tostring(err) })
			return
		end
		payload = encoded
	end

	local headers = {}
	if payload ~= nil then
		headers["Content-Type"] = req.content_type or "application/json"
	end
	if req.token then headers["X-Auth-Token"] = req.token end

	local finished = false
	local watchdog
	local function finish(res)
		if finished then return end
		finished = true
		if watchdog then watchdog:cancel() end
		log.trace(TAG, string.format("#%d %s %s -> %s", id, method, req.path, protocol.describe(res)))
		cb(res)
	end

	-- se OnDone non arriva mai, dopo timeout + margine la richiesta fallisce da sola
	watchdog = timer.after((self.timeout + self.connect_timeout) * 1000, function()
		finish({ kind = "transport", err = "no answer from the driver runtime (watchdog)" })
	end)

	log.trace(TAG, string.format("#%d %s %s%s", id, method, req.path, req.token and " (auth)" or ""))

	local transfer = C4:url()
	transfer:OnDone(function(_, responses, errCode, errMsg)
		if finished then return end
		if errCode ~= 0 then
			finish({ kind = "transport", err = tostring(errMsg or ("error " .. tostring(errCode))) })
			return
		end
		local last = responses and responses[#responses]
		if not last then
			finish({ kind = "transport", err = "empty response list" })
			return
		end
		finish(protocol.classify(last.code, last.body))
	end)
	transfer:SetOptions({
		fail_on_error = false,
		timeout = self.timeout,
		connect_timeout = self.connect_timeout,
	})

	if method == "GET" then
		transfer:Get(url, headers)
	elseif method == "POST" then
		transfer:Post(url, payload or "", headers)
	else
		transfer:Custom(url, method, payload or "", headers)
	end
end

return M
