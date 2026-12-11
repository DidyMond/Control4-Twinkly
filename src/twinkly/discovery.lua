-- ============================================================
-- twinkly/discovery.lua - parti pure della ricerca del Twinkly in rete
--
-- Nessun C4 qui. Contiene:
--   * il datagramma di discovery UDP (porta 5555) e il parser della risposta
--   * l'identita' stabile di un Twinkly (MAC da gestalt; l'IP puo' cambiare, il MAC no)
--   * gli indirizzi di una sottorete /24 da sondare
-- ============================================================

local M = {}

M.PORT = 5555
-- come xled: 0x01 + "discover"
M.REQUEST = "\1discover"

-- Risposta: byte 1-4 = IP in ordine inverso, byte 5-6 = "OK", poi il nome "Twinkly_XXXXXX" e uno 0.
-- Tollerante: qualunque altra cosa si scarta (null).
function M.parse_reply(data)
	if type(data) ~= "string" or #data < 7 then return nil end
	if data:sub(5, 6) ~= "OK" then return nil end
	local b1, b2, b3, b4 = data:byte(1, 4)
	if b4 == 0 and b3 == 0 and b2 == 0 and b1 == 0 then return nil end
	local name = data:sub(7):match("^([^%z]*)") or ""
	return { ip = string.format("%d.%d.%d.%d", b4, b3, b2, b1), name = name }
end

-- "192.168.1.50" -> 192, 168, 1, 50 (null se non e' un IPv4)
function M.parse_ip(text)
	if type(text) ~= "string" then return nil end
	local a, b, c, d = text:match("^%s*(%d+)%.(%d+)%.(%d+)%.(%d+)%s*$")
	if not a then return nil end
	a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
	if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
	return a, b, c, d
end

-- "192.168.1.50" -> "192.168.1" (la /24 e' l'ipotesi: e' la rete domestica tipica)
function M.prefix_of(ip)
	local a, b, c = M.parse_ip(ip)
	if not a then return nil end
	return string.format("%d.%d.%d", a, b, c)
end

-- Tutti gli host .1 - .254 della /24, in ordine
function M.hosts(prefix)
	local list = {}
	if type(prefix) ~= "string" or prefix == "" then return list end
	for i = 1, 254 do list[#list + 1] = prefix .. "." .. i end
	return list
end

-- Identita' stabile dalle informazioni di gestalt: il MAC (senza separatori, minuscolo), altrimenti hw_id
function M.identity(info)
	if type(info) ~= "table" then return nil end
	local raw = info.mac
	if type(raw) ~= "string" or raw == "" then raw = info.hw_id end
	if type(raw) ~= "string" or raw == "" then return nil end
	local id = raw:lower():gsub("[^%w]", "")
	if id == "" then return nil end
	return id
end

-- `info` e' il Twinkly con identita' `want`?
function M.matches(info, want)
	local id = M.identity(info)
	return id ~= nil and want ~= nil and id == want
end

return M
