-- Test dei moduli puri twinkly/color e twinkly/ramp
local t = require "tests.support.harness"
local fake = require "tests.support.fake_c4"

fake.install()
local Color = require "twinkly.color"
local ramp = require "twinkly.ramp"

local conv = Color.new({
	xy_to_rgb = function(x, y) return C4:ColorXYtoRGB(x, y, 255, "srgb") end,
	rgb_to_xy = function(r, g, b) return C4:ColorRGBtoXY(r, g, b, 255, "srgb") end,
})

local function near(a, b, tol, msg) t.truthy(math.abs(a - b) <= tol, (msg or "") .. " atteso " .. b .. " +/- " .. tol .. ", ottenuto " .. a) end

t.test("normalise: canale maggiore a 255, negativi a 0, nero = nil", function()
	t.same({ Color.normalise(30, 60, 90) }, { 85, 170, 255 })
	t.same({ Color.normalise(-10, 255, 0) }, { 0, 255, 0 })
	t.same({ Color.normalise(0.3, 0.15, 0) }, { 255, 128, 0 })
	t.eq(Color.normalise(0, 0, 0), nil)
	t.eq(Color.normalise("x", 1, 1), nil)
	t.same({ Color.normalise("30", "60", "90") }, { 85, 170, 255 })
end)

t.test("xy -> RGB: punto bianco D65 = bianco; primari sRGB; la luminanza non conta", function()
	local r, g, b = conv:xy_to_rgb(0.3127, 0.3290)
	near(r, 255, 2) near(g, 255, 2) near(b, 255, 2)
	r, g, b = conv:xy_to_rgb(0.64, 0.33)
	near(r, 255, 1) near(g, 0, 8) near(b, 0, 8)
	r, g, b = conv:xy_to_rgb(0.15, 0.06)
	near(b, 255, 1) near(r, 0, 12)
	t.eq(math.max(conv:xy_to_rgb(0.4, 0.4)), 255)
end)

t.test("RGB -> xy -> RGB: andata e ritorno entro 3 livelli", function()
	for _, c in ipairs({ { 255, 0, 0 }, { 255, 128, 0 }, { 255, 255, 0 }, { 0, 255, 128 }, { 255, 255, 255 },
		{ 40, 0, 255 }, { 255, 80, 200 }, { 128, 255, 200 } }) do
		local x, y = conv:rgb_to_xy(c[1], c[2], c[3])
		t.truthy(x and y, "xy per " .. table.concat(c, ","))
		local r, g, b = conv:xy_to_rgb(x, y)
		near(r, c[1], 3, "R di " .. table.concat(c, ","))
		near(g, c[2], 3, "G di " .. table.concat(c, ","))
		near(b, c[3], 3, "B di " .. table.concat(c, ","))
	end
end)

t.test("conversioni robuste: y <= 0, nero, funzione iniettata che lancia", function()
	t.eq(conv:xy_to_rgb(0.3, 0), nil)
	t.eq(conv:xy_to_rgb(nil, 0.3), nil)
	t.eq(conv:rgb_to_xy(0, 0, 0), nil)
	local broken = Color.new({ xy_to_rgb = function() error("boom") end, rgb_to_xy = function() error("boom") end })
	t.eq(broken:xy_to_rgb(0.3, 0.3), nil)
	t.eq(broken:rgb_to_xy(10, 20, 30), nil)
end)

t.test("same con tolleranza", function()
	t.truthy(Color.same({ 1, 2, 3 }, { 1, 2, 3 }))
	t.falsy(Color.same({ 1, 2, 3 }, { 1, 2, 4 }))
	t.truthy(Color.same({ 1, 2, 3 }, { 2, 2, 4 }, 1))
	t.truthy(Color.same(nil, nil))
	t.falsy(Color.same(nil, { 1, 2, 3 }))
end)

t.test("static_frame: RGB = R,G,B per LED; RGBW = W,R,G,B con W = 0", function()
	local f = Color.static_frame("RGB", 3, 10, 20, 30)
	t.eq(f, string.char(10, 20, 30, 10, 20, 30, 10, 20, 30))
	local w = Color.static_frame("RGBW", 2, 10, 20, 30)
	t.eq(w, string.char(0, 10, 20, 30, 0, 10, 20, 30))
	t.eq(#Color.static_frame("RGBW", 500, 1, 2, 3), 2000)
	t.eq((Color.static_frame("???", 3, 1, 2, 3)), nil)
	t.eq((Color.static_frame("RGB", nil, 1, 2, 3)), nil)
end)

t.test("ramp.plan: passi regolari, valore finale esatto, durata totale rispettata", function()
	local steps = ramp.plan(0, 100, 5000)
	t.eq(#steps, 10)
	t.eq(steps[#steps].value, 100)
	local total, prev = 0, 0
	for _, s in ipairs(steps) do
		total = total + s.dt
		t.truthy(s.value > prev, "valori crescenti")
		prev = s.value
	end
	t.eq(total, 5000)
	t.eq(steps[1].dt, 500)
end)

t.test("ramp.plan: discesa, durata corta, escursione piccola, tetto ai passi", function()
	local down = ramp.plan(80, 20, 3000)
	t.eq(down[#down].value, 20)
	t.truthy(down[1].value < 80)
	t.same(ramp.plan(10, 90, 300), { { dt = 0, value = 90 } })
	t.same(ramp.plan(50, 50, 5000), { { dt = 0, value = 50 } })
	local small = ramp.plan(50, 52, 10000)
	t.eq(small[#small].value, 52)
	local total = 0
	for _, s in ipairs(small) do total = total + s.dt end
	t.eq(total, 10000)
	t.truthy(#ramp.plan(0, 100, 600000) <= ramp.MAX_STEPS)
end)

t.finish()
