-- ============================================================
-- tests/support/twinkly_stub.lua - mini Twinkly in Lua per gli unit test
--
-- Si usa come env.responder di fake_c4: risponde alle richieste C4:url con le
-- stesse forme del dispositivo reale (fw 2.11.0, famiglia "AB", RGBW, 500 LED;
-- identificativi anonimizzati). Il simulatore Python (tools/sim) e' la versione
-- completa per i test d'integrazione; questo basta a pilotare device/auth/light.
--
--   local stub = Stub.new()
--   env.responder = stub.responder
--   stub.brightness = 30; stub.mode = "off"
--   stub.disabled["summary"] = true     -- 404 "This URI does not exist"
--   stub.rejects["playlist"] = true     -- POST led/mode playlist -> code 1104
--   stub.transport_failures = 3         -- le prossime 3 richieste falliscono (rete)
--   stub.log                            -- lista di "METHOD path"
-- ============================================================

local json = require "lib.json"

local S = {}

function S.new(opts)
	opts = opts or {}
	local stub = {
		mode = "movie",
		brightness = 60,
		brightness_mode = "enabled",
		movie = { id = 0, unique_id = "00000000-0000-0000-0000-000000000001", name = "Rotor" },
		movies = {
			{ id = 0, unique_id = "00000000-0000-0000-0000-000000000001", name = "Rotor" },
			{ id = 1, unique_id = "00000000-0000-0000-0000-000000000002", name = "Snow" },
			{ id = 2, unique_id = "00000000-0000-0000-0000-000000000003", name = "Peachy" },
		},
		effects = 3,                -- effetti di fabbrica (unique_id 10000000-...-00000000000N, N 0-based)
		effect_preset = 1,
		effect_key = "effect_id",   -- chiave accettata da POST led/effects/current ("preset_id" = altra variante)
		movie_post_path = "movies/current",  -- percorso di selezione accettato ("led/movies/current" = xled-docs)
		effect_mode_needs_id = true,         -- POST led/mode effect senza effect_id -> code 1104
		timer = { time_on = -1, time_off = -1, time_now = 3600, tz = "CET-1CEST,M3.5.0,M10.5.0/3" },
		token = nil,
		logins = 0,
		valid_token_counter = 0,
		disabled = {},        -- path -> true : 404
		rejects = {},         -- modo -> true : POST led/mode risponde code 1104
		transport_failures = 0,
		color = { red = 255, green = 255, blue = 255 },
		white = 0,            -- canale bianco dei RGBW (si legge, non si scrive in v1)
		white_stays = true,   -- POST led/color senza `white`: il dispositivo conserva il bianco di prima
		raw_posts = {},       -- path -> ultimo corpo grezzo (POST binari, es. led/movie/full)
		raw_types = {},       -- path -> Content-Type
		no_filters = false,   -- summary senza filtro di luminosita'
		gestalt = {
			device_name = "Twinkly_TEST01", product_code = "TWS500SPP1", number_of_led = 500,
			led_profile = "RGBW", fw_family = "AB", bytes_per_led = 4, hw_id = "00000000",
			max_movies = 55, frame_rate = 25, code = 1000,
		},
		fw = "2.11.0",
		log = {},
		posts = {},           -- corpi dei POST (tabelle) in ordine
	}

	local function ok(t)
		t = t or {}
		t.code = 1000
		return 200, json.encode(t)
	end

	function stub.effect_uid(i) return string.format("10000000-0000-0000-0000-%012d", i) end

	function stub.invalidate_token() stub.token = nil end

	-- Simula l'app Twinkly che fa login: il nostro token smette di valere.
	function stub.app_login()
		stub.valid_token_counter = stub.valid_token_counter + 1
		stub.token = "APPTOKEN" .. stub.valid_token_counter
	end

	function stub.responder(req)
		if stub.transport_failures > 0 then
			stub.transport_failures = stub.transport_failures - 1
			return nil, 7, "Couldn't connect to server"
		end
		local method, path = req.method, req.path
		stub.log[#stub.log + 1] = method .. " " .. path
		if stub.hang_path and stub.hang_path == path then return "hang" end
		local body = req.body and json.decode(req.body) or nil
		if method == "POST" then stub.posts[#stub.posts + 1] = { path = path, body = body } end

		if stub.disabled[path] then return 404, "This URI does not exist" end

		-- senza token
		if path == "gestalt" then
			local g = {}
			for k, v in pairs(stub.gestalt) do g[k] = v end
			return 200, json.encode(g)
		elseif path == "fw/version" then
			return ok({ version = stub.fw })
		elseif path == "status" then
			return ok({})
		elseif path == "login" then
			stub.logins = stub.logins + 1
			stub.token = "TOKEN" .. stub.logins
			return ok({ authentication_token = stub.token, authentication_token_expires_in = 14400,
				["challenge-response"] = "0123456789abcdef0123456789abcdef01234567" })
		end

		local given = req.headers and req.headers["X-Auth-Token"]
		if not stub.token or given ~= stub.token then
			return 401, "Invalid Token"
		end

		if path == "verify" then
			local key = stub.verify_underscore_only and "challenge_response" or "challenge-response"
			if body and body[key] then return ok({}) end
			return 200, json.encode({ code = 1104 })
		elseif path == "led/mode" then
			if method == "GET" then
				local t = { mode = stub.mode }
				if stub.mode == "movie" then
					t.id, t.unique_id, t.name = stub.movie.id, stub.movie.unique_id, stub.movie.name
				end
				return ok(t)
			end
			local mode = body and body.mode
			if not mode or stub.rejects[mode] then return 200, json.encode({ code = 1104 }) end
			if mode == "effect" and body.effect_id == nil and stub.effect_mode_needs_id then
				return 200, json.encode({ code = 1104 })
			end
			if mode == "effect" and body.effect_id ~= nil then stub.effect_preset = body.effect_id end
			stub.mode = mode
			if mode ~= "off" then stub.last_mode = mode end
			return ok({})
		elseif path == "led/out/brightness" then
			if method == "GET" then return ok({ mode = stub.brightness_mode, value = stub.brightness }) end
			stub.brightness_mode = body.mode or stub.brightness_mode
			stub.brightness = body.value
			-- osservato su un Twinkly reale (fw 2.11.0): scrivere la luminosita' a luce spenta la riaccende
			if stub.mode == "off" and stub.brightness_turns_on ~= false then stub.mode = stub.last_mode or "movie" end
			return ok({})
		elseif path == "summary" then
			local mode = { mode = stub.mode, code = nil }
			if stub.mode == "movie" then
				mode.id, mode.unique_id, mode.name = stub.movie.id, stub.movie.unique_id, stub.movie.name
			end
			local t = { led_mode = mode, timer = stub.timer }
			if not stub.disabled["led/color"] then
				t.color = { red = stub.color.red, green = stub.color.green, blue = stub.color.blue,
					white = (stub.gestalt.led_profile == "RGBW") and stub.white or nil, hue = 0, saturation = 0, value = 255 }
			end
			if not stub.no_filters then
				t.filters = {
					{ filter = "hue", config = { value = 0, mode = "disabled" } },
					{ filter = "brightness", config = { value = stub.brightness, mode = stub.brightness_mode } },
				}
			end
			return ok(t)
		elseif path == "led/color" then
			if method == "GET" then
				return ok({ red = stub.color.red, green = stub.color.green, blue = stub.color.blue,
					white = (stub.gestalt.led_profile == "RGBW") and stub.white or nil, hue = 0, saturation = 0, value = 255 })
			end
			if not body or body.red == nil or body.green == nil or body.blue == nil then
				return 200, json.encode({ code = 1104 })
			end
			stub.color = { red = body.red, green = body.green, blue = body.blue }
			if body.white ~= nil then
				if stub.gestalt.led_profile ~= "RGBW" then return 200, json.encode({ code = 1105 }) end -- chiave non valida
				stub.white = body.white
			elseif not stub.white_stays then stub.white = 0 end
			return ok({})
		elseif path == "led/reset" then
			return ok({})
		elseif path == "led/movie/full" then
			stub.raw_posts[path] = req.body
			stub.raw_types[path] = req.headers and req.headers["Content-Type"]
			return ok({ frames_number = 1 })
		elseif path == "led/movie/config" then
			return ok({})
		elseif path == "led/effects" then
			local uids = {}
			for i = 0, stub.effects - 1 do uids[#uids + 1] = stub.effect_uid(i) end
			return ok({ effects_number = stub.effects, unique_ids = uids })
		elseif path == "led/effects/current" then
			if method == "GET" then
				return ok({ preset_id = stub.effect_preset, unique_id = stub.effect_uid(stub.effect_preset) })
			end
			local id = body and body[stub.effect_key]
			if id == nil then return 200, json.encode({ code = 1105 }) end   -- chiave non valida
			if id < 0 or id >= stub.effects then return 200, json.encode({ code = 1101 }) end
			stub.effect_preset = id
			return ok({})
		elseif path == "movies" then
			return ok({ movies = stub.movies, max_movies = 55 })
		elseif path == "movies/current" or path == "led/movies/current" then
			if path ~= stub.movie_post_path and method == "POST" then return 404, "This URI does not exist" end
			if method == "GET" then
				if path ~= "movies/current" then return 404, "This URI does not exist" end
				return ok({ id = stub.movie.id, unique_id = stub.movie.unique_id, name = stub.movie.name })
			end
			for _, m in ipairs(stub.movies) do
				if body and m.id == body.id then
					stub.movie = m
					return ok({})
				end
			end
			return 200, json.encode({ code = 1101 })
		elseif path == "timer" then
			if method == "GET" then
				return ok({ time_on = stub.timer.time_on, time_off = stub.timer.time_off, time_now = stub.timer.time_now })
			end
			stub.timer.time_on, stub.timer.time_off = body.time_on, body.time_off
			if body.time_now then stub.timer.time_now = body.time_now end
			return ok({})
		end
		return 404, "Resource not found."
	end

	for k, v in pairs(opts) do stub[k] = v end -- sovrascrive i valori di default
	return stub
end

return S
