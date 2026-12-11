-- ============================================================
-- tests/support/rig.lua - assembla lo stesso stack di driver.lua sopra fake_c4 + stub
--
--   local rig = require("tests.support.rig").new({ stub = {...} })
--   rig.env, rig.stub, rig.auth, rig.client, rig.device, rig.light, rig.events
--   rig.start()            -- device:start() e poi advance(0)
--   rig.online()           -- start + attende l'online (vero se riuscito)
-- ============================================================

local fake = require "tests.support.fake_c4"
local Stub = require "tests.support.twinkly_stub"

local R = {}

function R.new(opts)
	opts = opts or {}
	local env = fake.install()
	local stub = Stub.new(opts.stub)
	env.responder = stub.responder

	local Http = require "twinkly.http"
	local Auth = require "twinkly.auth"
	local Client = require "twinkly.client"
	local Device = require "twinkly.device"
	local Light = require "twinkly.light"
	local Color = require "twinkly.color"

	local rig = { env = env, stub = stub }
	rig.clock = function() return math.floor(env.now / 1000) end
	rig.events = { status = {}, online = {}, state = {}, info = {}, caps = {}, ramps = {}, gallery = {}, effect = {}, lost = {}, wake = 0 }

	local base = opts.base
	if base == nil then base = "http://192.168.1.50:80/xled/v1/" end
	rig.http = Http.new({ base = function() return base end })
	rig.auth = Auth.new({ http = rig.http, clock = rig.clock, rng = function() return 7 end })
	rig.client = Client.new({ http = rig.http, auth = rig.auth, now = function() return env.now end })

	local light
	rig.device = Device.new({
		client = rig.client, auth = rig.auth,
		persist = {
			get = function(k) return C4:PersistGetValue(k) end, -- zero valori se mancante, come il vero
			set = function(k, v) env.persist[k] = v end,
		},
		rand = function() return 0.5 end, -- jitter nullo: ritardi esatti
		now = function() return env.now end,
		handlers = {
			on_status = function(x) table.insert(rig.events.status, x) end,
			on_online = function(x)
				table.insert(rig.events.online, x)
				if light then light:on_online(x) end
			end,
			on_state = function(snap, forced)
				table.insert(rig.events.state, { snap = snap, forced = forced })
				if light then light:on_state(snap, forced) end
			end,
			on_info = function(x) rig.events.info = x end,
			on_caps = function(x, color_available)
				rig.events.caps = x
				if light then light:on_caps(x, color_available) end
			end,
			on_gallery = function(entries) table.insert(rig.events.gallery, entries) end,
			on_effect = function(entry, announce) table.insert(rig.events.effect, { entry = entry, announce = announce }) end,
			on_ramp = function(from, to, ms)
				table.insert(rig.events.ramps, { from = from, to = to, ms = ms })
				if light then light:on_ramp(from, to, ms) end
			end,
			on_lost = function(n) table.insert(rig.events.lost, n) end,
			on_wake = function() rig.events.wake = rig.events.wake + 1 end,
		},
	})
	rig.colour = Color.new({
		xy_to_rgb = function(x, y) return C4:ColorXYtoRGB(x, y, 255, "srgb") end,
		rgb_to_xy = function(r, g, b) return C4:ColorRGBtoXY(r, g, b, 255, "srgb") end,
	})
	light = Light.new({
		device = rig.device,
		color = rig.colour,
		send = function(command, params) C4:SendToProxy(5001, command, params, "NOTIFY") end,
	})
	rig.light = light

	function rig.start()
		rig.device:start()
		env.advance(0)
	end

	function rig.online()
		rig.start()
		return rig.device:is_online()
	end

	-- Ultimo valore di LIGHT_BRIGHTNESS_CURRENT notificato al proxy
	function rig.reported_level()
		local n = env.last_notify("LIGHT_BRIGHTNESS_CHANGED")
		return n and tonumber(n.params.LIGHT_BRIGHTNESS_CURRENT)
	end

	-- Percorsi chiamati dall'ultima chiamata a rig.mark()
	function rig.mark() rig.mark_at = #env.history end
	function rig.since()
		local out = {}
		for i = (rig.mark_at or 0) + 1, #env.history do
			local r = env.history[i]
			out[#out + 1] = r.method .. " " .. r.path
		end
		return out
	end

	return rig
end

return R
