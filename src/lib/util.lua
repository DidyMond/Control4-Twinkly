-- ============================================================
-- lib/util.lua - utility pure (Lua 5.1, nessun riferimento a C4)
-- ============================================================

local M = {}

-- Nasconde dal testo da loggare tutto cio' che e' un segreto di sessione del
-- Twinkly: il token (header X-Auth-Token e campo JSON authentication_token),
-- la challenge e la challenge-response. I log finiscono nelle issue pubbliche.
function M.redact(text)
	text = tostring(text)
	text = text:gsub("([Xx]%-[Aa]uth%-[Tt]oken%s*[:=]%s*)[^%s,;\"']+", "%1***")
	local keys = { "authentication_token", "challenge%-response", "challenge_response", "challenge" }
	for _, key in ipairs(keys) do
		text = text:gsub('("' .. key .. '"%s*:%s*)"[^"]*"', '%1"***"')
	end
	return text
end

-- Vero se `value` non e' una stringa o e' vuota (dopo il trim).
function M.is_blank(value)
	return type(value) ~= "string" or value:match("^%s*$") ~= nil
end

function M.trim(value)
	return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.clamp(n, lo, hi)
	if n < lo then return lo end
	if n > hi then return hi end
	return n
end

function M.round(n)
	return math.floor(n + 0.5)
end

-- Numero da un valore qualunque (i parametri dei proxy arrivano come stringhe).
function M.to_number(value)
	if type(value) == "number" then return value end
	if type(value) == "string" then return tonumber((value:gsub("^%s+", ""):gsub("%s+$", ""))) end
	return nil
end

-- Booleano da true/false, "true"/"false", "1"/"0", 1/0.
function M.to_bool(value)
	if type(value) == "boolean" then return value end
	if type(value) == "number" then return value ~= 0 end
	if type(value) == "string" then
		local v = value:lower()
		return v == "true" or v == "1" or v == "yes" or v == "on"
	end
	return false
end

-- Primo parametro presente fra gli alias: i nomi reali delle chiavi dei proxy
-- non sono tutti documentati (con spazi o con underscore), quindi si provano tutti.
function M.param(params, names)
	if type(params) ~= "table" then return nil end
	for _, name in ipairs(names) do
		if params[name] ~= nil then return params[name], name end
	end
	return nil
end

-- Confronto di versioni "2.11.0" vs "2.7.1": -1, 0, 1. Parti non numeriche valgono 0.
function M.semver_cmp(a, b)
	local function parts(v)
		local out = {}
		for n in tostring(v or ""):gmatch("%d+") do out[#out + 1] = tonumber(n) end
		return out
	end
	local pa, pb = parts(a), parts(b)
	for i = 1, math.max(#pa, #pb) do
		local x, y = pa[i] or 0, pb[i] or 0
		if x < y then return -1 end
		if x > y then return 1 end
	end
	return 0
end

-- Ritardo con jitter +/- pct (es. 0.2) attorno a ms. `rnd` restituisce [0,1).
function M.jitter(ms, pct, rnd)
	rnd = rnd or math.random
	return math.floor(ms * (1 + (rnd() * 2 - 1) * pct))
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- Base64 senza operatori bit a bit (non esistono in Lua 5.1).
function M.base64_encode(data)
	local out = {}
	for i = 1, #data, 3 do
		local a, b, c = data:byte(i, i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local d1 = math.floor(n / 262144) % 64
		local d2 = math.floor(n / 4096) % 64
		local d3 = math.floor(n / 64) % 64
		local d4 = n % 64
		out[#out + 1] = B64:sub(d1 + 1, d1 + 1) .. B64:sub(d2 + 1, d2 + 1)
			.. (b and B64:sub(d3 + 1, d3 + 1) or "=") .. (c and B64:sub(d4 + 1, d4 + 1) or "=")
	end
	return table.concat(out)
end

-- n byte "casuali" (stringa binaria). Non serve forza crittografica: la challenge
-- del login Twinkly non e' un segreto.
function M.random_bytes(n, rnd)
	rnd = rnd or function() return math.random(0, 255) end
	local t = {}
	for i = 1, n do t[i] = string.char(rnd()) end
	return table.concat(t)
end

-- Copia superficiale di una tabella.
function M.copy(t)
	local out = {}
	for k, v in pairs(t or {}) do out[k] = v end
	return out
end

-- "HH:MM" da secondi dalla mezzanotte.
function M.hhmm(seconds)
	local s = math.floor(seconds) % 86400
	return string.format("%02d:%02d", math.floor(s / 3600), math.floor((s % 3600) / 60))
end

return M
