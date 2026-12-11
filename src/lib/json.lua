-- ============================================================
-- lib/json.lua - codifica/decodifica JSON pura (Lua 5.1, nessun C4)
--
-- Scritta qui invece di usare C4:JsonEncode/JsonDecode perche':
--   * C4:JsonEncode ha convenzioni proprie (nomi fabbricati, opzione per gli
--     array) e non si puo' provare fuori da Director;
--   * il codice e' identico in produzione e nei test.
--
--   json.encode(value)  -> stringa   (chiavi ordinate: output deterministico)
--   json.decode(text)   -> valore | nil, errore
--
-- Convenzioni: `null` si decodifica in nil (la chiave sparisce dall'oggetto);
-- una tabella con chiavi 1..n contigue e' un array, altrimenti un oggetto;
-- una tabella vuota e' un oggetto `{}` (json.array({}) la forza ad array).
-- ============================================================

local M = {}

local ARRAY = {}

-- Marca una tabella come array anche se vuota.
function M.array(t)
	return setmetatable(t or {}, ARRAY)
end

local ESCAPES = {
	['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
	["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function encode_string(s)
	return '"' .. s:gsub('[%c"\\]', function(c)
		return ESCAPES[c] or string.format("\\u%04x", c:byte())
	end) .. '"'
end

local function is_array(t)
	if getmetatable(t) == ARRAY then return true end
	local n = 0
	for _ in pairs(t) do n = n + 1 end
	if n == 0 then return false end
	for i = 1, n do
		if t[i] == nil then return false end
	end
	return true
end

local function encode_value(v, out)
	local tv = type(v)
	if tv == "nil" then
		out[#out + 1] = "null"
	elseif tv == "boolean" then
		out[#out + 1] = v and "true" or "false"
	elseif tv == "number" then
		if v ~= v or v == math.huge or v == -math.huge then
			error("numero non codificabile in JSON")
		end
		if v == math.floor(v) and math.abs(v) < 2 ^ 53 then
			out[#out + 1] = string.format("%d", v)
		else
			out[#out + 1] = string.format("%.14g", v)
		end
	elseif tv == "string" then
		out[#out + 1] = encode_string(v)
	elseif tv == "table" then
		if is_array(v) then
			out[#out + 1] = "["
			for i = 1, #v do
				if i > 1 then out[#out + 1] = "," end
				encode_value(v[i], out)
			end
			out[#out + 1] = "]"
		else
			local keys = {}
			for k in pairs(v) do keys[#keys + 1] = tostring(k) end
			table.sort(keys)
			out[#out + 1] = "{"
			for i, k in ipairs(keys) do
				if i > 1 then out[#out + 1] = "," end
				out[#out + 1] = encode_string(k) .. ":"
				local val = v[k]
				if val == nil then val = v[tonumber(k)] end
				encode_value(val, out)
			end
			out[#out + 1] = "}"
		end
	else
		error("tipo non codificabile in JSON: " .. tv)
	end
end

function M.encode(value)
	local out = {}
	local ok, err = pcall(encode_value, value, out)
	if not ok then return nil, tostring(err) end
	return table.concat(out)
end

-- ------------------------------------------------------------
-- Decodifica (discesa ricorsiva)
-- ------------------------------------------------------------
local function utf8_char(code)
	if code < 0x80 then
		return string.char(code)
	elseif code < 0x800 then
		return string.char(0xC0 + math.floor(code / 64), 0x80 + code % 64)
	elseif code < 0x10000 then
		return string.char(0xE0 + math.floor(code / 4096), 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
	end
	return string.char(0xF0 + math.floor(code / 262144), 0x80 + math.floor(code / 4096) % 64,
		0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
end

local function skip_ws(s, i)
	return s:find("[^ \t\r\n]", i) or (#s + 1)
end

local decode_value

local function decode_string(s, i)
	-- s:sub(i, i) == '"'
	local out = {}
	local pos = i + 1
	while true do
		local stop = s:find('["\\]', pos)
		if not stop then error("stringa non terminata") end
		out[#out + 1] = s:sub(pos, stop - 1)
		if s:sub(stop, stop) == '"' then
			return table.concat(out), stop + 1
		end
		local esc = s:sub(stop + 1, stop + 1)
		local simple = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
		if simple[esc] then
			out[#out + 1] = simple[esc]
			pos = stop + 2
		elseif esc == "u" then
			local hex = s:sub(stop + 2, stop + 5)
			if not hex:match("^%x%x%x%x$") then error("escape \\u non valido") end
			local code = tonumber(hex, 16)
			pos = stop + 6
			if code >= 0xD800 and code <= 0xDBFF and s:sub(pos, pos + 1) == "\\u" then
				local low = tonumber(s:sub(pos + 2, pos + 5), 16)
				if low and low >= 0xDC00 and low <= 0xDFFF then
					code = 0x10000 + (code - 0xD800) * 1024 + (low - 0xDC00)
					pos = pos + 6
				end
			end
			out[#out + 1] = utf8_char(code)
		else
			error("escape non valido")
		end
	end
end

decode_value = function(s, i)
	i = skip_ws(s, i)
	local c = s:sub(i, i)
	if c == "{" then
		local obj = {}
		i = skip_ws(s, i + 1)
		if s:sub(i, i) == "}" then return obj, i + 1 end
		while true do
			i = skip_ws(s, i)
			if s:sub(i, i) ~= '"' then error("attesa una chiave stringa") end
			local key
			key, i = decode_string(s, i)
			i = skip_ws(s, i)
			if s:sub(i, i) ~= ":" then error("atteso ':'") end
			local val
			val, i = decode_value(s, i + 1)
			obj[key] = val
			i = skip_ws(s, i)
			local sep = s:sub(i, i)
			if sep == "}" then return obj, i + 1 end
			if sep ~= "," then error("atteso ',' o '}'") end
			i = i + 1
		end
	elseif c == "[" then
		local arr = {}
		local n = 0
		i = skip_ws(s, i + 1)
		if s:sub(i, i) == "]" then return M.array(arr), i + 1 end
		while true do
			local val
			val, i = decode_value(s, i)
			n = n + 1
			arr[n] = val
			i = skip_ws(s, i)
			local sep = s:sub(i, i)
			if sep == "]" then return arr, i + 1 end
			if sep ~= "," then error("atteso ',' o ']'") end
			i = i + 1
		end
	elseif c == '"' then
		return decode_string(s, i)
	elseif s:sub(i, i + 3) == "true" then
		return true, i + 4
	elseif s:sub(i, i + 4) == "false" then
		return false, i + 5
	elseif s:sub(i, i + 3) == "null" then
		return nil, i + 4
	end
	local num = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
	if num and num ~= "" and tonumber(num) then
		return tonumber(num), i + #num
	end
	error("valore JSON non valido")
end

function M.decode(text)
	if type(text) ~= "string" then return nil, "non e' una stringa" end
	local ok, value, pos = pcall(decode_value, text, 1)
	if not ok then return nil, (tostring(value):gsub("^.-:%d+: ", "")) end
	if skip_ws(text, pos) <= #text then return nil, "dati dopo il valore JSON" end
	return value
end

return M
