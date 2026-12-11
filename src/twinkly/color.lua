-- ============================================================
-- twinkly/color.lua - colore: xy (Control4) <-> RGB (Twinkly) (PURO: nessun C4)
--
-- Le conversioni vere sono quelle di Control4 (C4:ColorXYtoRGB / C4:ColorRGBtoXY,
-- OS >= 3.3.0, scala 255, gamut "srgb"): non si riscrivono, si INIETTANO:
--
--   local color = Color.new({
--     xy_to_rgb = function(x, y) return C4:ColorXYtoRGB(x, y, 255, "srgb") end,
--     rgb_to_xy = function(r, g, b) return C4:ColorRGBtoXY(r, g, b, 255, "srgb") end,
--   })
--
-- Il colore Control4 e' una cromaticita' xy SENZA luminanza: la luminosita' la decide
-- led/out/brightness. Quindi al Twinkly si manda sempre il colore alla massima
-- intensita' (canale piu' forte = 255) e l'unica luminosita' e' quella del filtro.
-- ============================================================

local util = require "lib.util"

local M = {}
M.__index = M

-- Porta r,g,b (qualunque scala >= 0) a interi 0..255 con il canale maggiore a 255.
-- nil se il colore e' nero/invalido (non ha una cromaticita').
function M.normalise(r, g, b)
	r, g, b = util.to_number(r), util.to_number(g), util.to_number(b)
	if not r or not g or not b then return nil end
	r, g, b = math.max(r, 0), math.max(g, 0), math.max(b, 0) -- fuori gamut: negativi a 0
	local m = math.max(r, g, b)
	if m < 1e-6 then return nil end
	local k = 255 / m
	return util.round(r * k), util.round(g * k), util.round(b * k)
end

function M.new(opts)
	return setmetatable({ xy_to_rgb_fn = opts.xy_to_rgb, rgb_to_xy_fn = opts.rgb_to_xy }, M)
end

-- xy -> r,g,b interi normalizzati; nil se la conversione fallisce.
function M:xy_to_rgb(x, y)
	x, y = util.to_number(x), util.to_number(y)
	if not x or not y or y <= 0 then return nil end
	local ok, r, g, b = pcall(self.xy_to_rgb_fn, x, y)
	if not ok then return nil end
	return M.normalise(r, g, b)
end

-- r,g,b -> x,y (numeri); nil se il colore e' nero o la conversione fallisce.
function M:rgb_to_xy(r, g, b)
	r, g, b = util.to_number(r), util.to_number(g), util.to_number(b)
	if not r or not g or not b or (r <= 0 and g <= 0 and b <= 0) then return nil end
	local ok, x, y = pcall(self.rgb_to_xy_fn, r, g, b)
	if not ok or type(x) ~= "number" or type(y) ~= "number" then return nil end
	return x, y
end

-- Colore "efficace" di un RGBW: il bianco dedicato (neutro) si somma ai canali RGB. Con solo bianco acceso
-- (r=g=b=0, white>0, come quando lo sceglie l'app) il risultato e' il bianco neutro: serve a poterlo riportare
-- a Control4, che ragiona in cromaticita' e non ha il canale bianco. E' un'approssimazione.
function M.effective(r, g, b, white)
	white = white or 0
	if white <= 0 then return r, g, b end
	return math.min(255, r + white), math.min(255, g + white), math.min(255, b + white)
end

-- Vero se due colori {r,g,b} sono uguali a meno di `tol` per canale.
function M.same(a, b, tol)
	if not a or not b then return a == b end
	tol = tol or 0
	return math.abs(a[1] - b[1]) <= tol and math.abs(a[2] - b[2]) <= tol and math.abs(a[3] - b[3]) <= tol
end

-- Un fotogramma di un solo colore per tutti i LED (fallback "single-frame movie" per fw < 2.7.1).
-- Ordine dei byte per LED: RGB = R,G,B; RGBW = W,R,G,B (xled-docs, "Frame format").
-- Per i LED RGBW il bianco dedicato resta spento (W = 0).
function M.static_frame(profile, led_count, r, g, b)
	local per_led
	if profile == "RGBW" then
		per_led = string.char(0, r, g, b)
	elseif profile == "RGB" then
		per_led = string.char(r, g, b)
	else
		return nil, "unknown LED profile"
	end
	if type(led_count) ~= "number" or led_count < 1 then return nil, "unknown LED count" end
	return string.rep(per_led, led_count)
end

return M
