-- Test di twinkly/protocol (modulo puro)
local t = require "tests.support.harness"
local protocol = require "twinkly.protocol"

t.test("classify: ok, app_error, empty, 401, 404 (entrambi i testi), bad_json, http_error", function()
	t.eq(protocol.classify(200, '{"code":1000,"mode":"off"}').kind, "ok")
	t.eq(protocol.classify(200, '{"mode":"off"}').kind, "ok") -- senza code: ok
	local e = protocol.classify(200, '{"code":1104}')
	t.eq(e.kind, "app_error")
	t.eq(e.app_code, 1104)
	t.eq(protocol.classify(204, "").kind, "empty")
	t.eq(protocol.classify(200, "  ").kind, "empty")
	t.eq(protocol.classify(401, "Invalid Token").kind, "unauthorized")
	t.eq(protocol.classify(404, "Resource not found.").kind, "not_found")
	t.eq(protocol.classify(404, "This URI does not exist").kind, "not_found")
	t.eq(protocol.classify(200, "<html>").kind, "bad_json")
	t.eq(protocol.classify(500, "boom").kind, "http_error")
	t.eq(protocol.classify(nil, nil).kind, "http_error")
end)

t.test("is_success e describe non espongono il corpo", function()
	t.truthy(protocol.is_success(protocol.classify(204, "")))
	t.falsy(protocol.is_success(protocol.classify(404, "x")))
	local d = protocol.describe(protocol.classify(401, "token=SEGRETO"))
	t.falsy(d:find("SEGRETO", 1, true))
	t.contains(protocol.describe({ kind = "transport", err = "timeout" }), "timeout")
end)

t.test("parse_gestalt: dispositivo reale AB 2.11.0 RGBW e Gen I senza famiglia", function()
	local info = protocol.parse_gestalt({ device_name = "Twinkly_X", product_code = "TWS500SPP1",
		number_of_led = 500, led_profile = "RGBW", fw_family = "AB", max_movies = 55 })
	t.eq(info.led_count, 500)
	t.eq(info.led_profile, "RGBW")
	t.eq(info.generation, "II") -- famiglia sconosciuta = Gen II, poi si sonda
	t.eq(info.model, "TWS500SPP1")
	local gen1 = protocol.parse_gestalt({ number_of_led = 105, led_profile = "rgb" })
	t.eq(gen1.generation, "I")
	t.eq(gen1.led_profile, "RGB")
	t.eq(protocol.parse_gestalt(nil).generation, "I")
end)

t.test("parse_mode e mode_body", function()
	local m = protocol.parse_mode({ mode = "movie", id = 2, unique_id = "u", name = "Rotor", code = 1000 })
	t.eq(m.mode, "movie")
	t.eq(m.id, 2)
	t.eq(m.name, "Rotor")
	t.eq(protocol.parse_mode({}), nil)
	t.same(protocol.mode_body("effect", { effect_id = 3 }), { mode = "effect", effect_id = 3 })
end)

t.test("parse_brightness: enabled, disabled = 100, limiti", function()
	t.eq(protocol.parse_brightness({ mode = "enabled", value = 40 }), 40)
	t.eq(protocol.parse_brightness({ mode = "disabled", value = 10 }), 100)
	t.eq(protocol.parse_brightness({ mode = "enabled", value = 150 }), 100)
	t.eq(protocol.parse_brightness({ mode = "enabled", value = 0 }), 0)
	t.eq(protocol.parse_brightness({ mode = "enabled" }), nil)
	t.eq(protocol.parse_brightness(nil), nil)
	t.same(protocol.brightness_body(41.6), { mode = "enabled", type = "A", value = 42 })
	t.same(protocol.brightness_body(-5), { mode = "enabled", type = "A", value = 0 })
end)

t.test("parse_timer: attivo e disattivo", function()
	local on = protocol.parse_timer({ time_on = 64800, time_off = 84600, time_now = 100, tz = "CET" })
	t.eq(on.enabled, true)
	t.eq(on.text, "18:00 -> 23:30")
	local off = protocol.parse_timer({ time_on = -1, time_off = -1, time_now = 100 })
	t.eq(off.enabled, false)
	t.eq(off.text, "Disabled")
	t.eq(protocol.parse_timer({}), nil)
end)

t.test("parse_summary: modo, luminosita' dal filtro, timer", function()
	local s = protocol.parse_summary({
		led_mode = { mode = "movie", id = 0, name = "Rotor" },
		timer = { time_on = -1, time_off = -1, time_now = 5 },
		filters = {
			{ filter = "hue", config = { value = 0, mode = "disabled" } },
			{ filter = "brightness", config = { value = 35, mode = "enabled" } },
		},
	})
	t.eq(s.mode.mode, "movie")
	t.eq(s.brightness, 35)
	t.eq(s.timer.enabled, false)
	local no_filters = protocol.parse_summary({ led_mode = { mode = "off" } })
	t.eq(no_filters.brightness, nil)
	t.eq(protocol.parse_summary("x"), nil)
end)

t.test("parse_color e color_body: RGB, bianco letto ma non scritto, limiti", function()
	local c = protocol.parse_color({ red = 255, green = 0, blue = 12, white = 255, hue = 1, code = 1000 })
	t.same({ c.r, c.g, c.b, c.white }, { 255, 0, 12, 255 })
	t.eq(protocol.parse_color({ red = 1 }), nil)
	t.eq(protocol.parse_color("x"), nil)
	t.same(protocol.color_body(255, 0.4, 300), { red = 255, green = 0, blue = 255 })
	t.same(protocol.color_body(1, 2, 3, 0), { red = 1, green = 2, blue = 3, white = 0 })
	t.same(protocol.movie_config_body(500), { frame_delay = 1, frames_number = 1, leds_number = 500 })
	local s = protocol.parse_summary({ led_mode = { mode = "color" }, color = { red = 1, green = 2, blue = 3 } })
	t.eq(s.color.b, 3)
end)

t.finish()
