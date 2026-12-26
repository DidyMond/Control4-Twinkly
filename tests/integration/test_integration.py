"""
Test d'integrazione: driver Lua vero <-> simulatore Twinkly (HTTP vero).

    python -m unittest discover -s tests/integration -v

Richiede LuaJIT. Il tempo e' virtuale: nessun test dura piu' di qualche secondo reale.
"""
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "..", "tools", "sim"))

from bridge import Bridge, find_luajit  # noqa: E402
from twinkly_sim import PROFILES, Sim  # noqa: E402


@unittest.skipUnless(find_luajit(), "LuaJIT non trovato")
class IntegrationBase(unittest.TestCase):
    profile = "ab-2.11.0-rgbw-500"

    def setUp(self):
        self.sim = Sim(self.profile).start()
        self.bridge = Bridge({"IP Address": "127.0.0.1", "Port": str(self.sim.port), "Log Level": "5 - Debug",
                              "Log Mode": "Print"})
        self.addCleanup(self.sim.stop)
        self.addCleanup(self.bridge.close)

    def boot(self):
        self.bridge.advance(0)
        self.assertEqual(self.bridge.props.get("Connection Status"), "Online", self.bridge.log_text())

    def assertNoSecrets(self):
        text = self.bridge.log_text()
        state = self.sim.state
        if state.token:
            self.assertNotIn(state.token, text)
        self.assertNotIn("challenge-response\":\"", text)


class TestRealDeviceProfile(IntegrationBase):
    def test_boot_probing_and_state(self):
        self.boot()
        props = self.bridge.props
        self.assertEqual(props["Model"], "TWS500SPP1")
        self.assertEqual(props["Firmware"], "2.11.0")
        self.assertEqual(props["LED Count"], "500")
        self.assertEqual(props["LED Profile"], "RGBW")
        self.assertEqual(props["Generation"], "II")
        self.assertEqual(self.bridge.last_online(), True)
        self.assertEqual(self.bridge.last_level(), 60)
        order = [p for _, p in self.bridge.http_log[:7]]
        self.assertEqual(order, ["gestalt", "fw/version", "login", "verify", "led/mode", "led/out/brightness",
                                 "summary"])
        self.assertNoSecrets()

    def test_brightness_on_off_and_restore(self):
        self.boot()
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "35", "RATE": "0"})
        self.assertEqual(self.sim.state.brightness, 35)
        self.assertEqual(self.bridge.last_level(), 35)

        self.bridge.proxy("DYNAMIC_OFF")
        self.assertEqual(self.sim.state.mode, "off")
        self.assertEqual(self.bridge.last_level(), 0)

        self.bridge.proxy("DYNAMIC_ON")
        self.assertEqual(self.sim.state.mode, "movie")
        self.assertEqual(self.bridge.last_level(), 35)

        self.bridge.proxy("TOGGLE")
        self.assertEqual(self.sim.state.mode, "off")
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "80"})
        self.assertEqual((self.sim.state.mode, self.sim.state.brightness), ("movie", 80))
        self.assertEqual(self.bridge.last_level(), 80)
        self.assertNoSecrets()

    def test_effect_mode_is_restored_with_its_id(self):
        self.sim.state.mode = "effect"
        self.sim.state.effect = 3
        self.boot()
        self.bridge.advance(1000)
        self.bridge.proxy("DYNAMIC_OFF")
        self.assertEqual(self.sim.state.mode, "off")
        self.sim.state.effect = 0   # l'app o altro ha cambiato l'effetto nel frattempo
        self.bridge.proxy("DYNAMIC_ON")
        self.assertEqual(self.sim.state.mode, "effect")
        self.assertEqual(self.sim.state.effect, 3)

    def test_external_changes_are_polled(self):
        self.boot()
        self.sim.state.brightness = 15
        self.bridge.advance(10500)
        self.assertEqual(self.bridge.last_level(), 15)
        self.sim.state.mode = "off"
        self.bridge.advance(10500)
        self.assertEqual(self.bridge.last_level(), 0)

    def test_token_taken_by_the_app_is_recovered(self):
        self.boot()
        logins = self.sim.state.logins
        self.sim.state.app_login()              # l'app Twinkly fa login: il nostro token non vale piu'
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "42"})
        self.assertEqual(self.sim.state.brightness, 42)
        self.assertEqual(self.sim.state.logins, logins + 1)
        self.assertNoSecrets()

    def test_expired_token_during_polling(self):
        self.boot()
        self.sim.state.expire_token()
        self.sim.state.brightness = 77
        self.bridge.advance(10500)
        self.assertEqual(self.bridge.last_level(), 77)
        self.assertTrue(self.bridge.last_online())

    def test_app_that_keeps_logging_in_does_not_cause_a_login_storm(self):
        self.boot()
        base = self.sim.state.logins
        for _ in range(40):                      # 40 poll: l'app scalza il token prima di ognuno
            self.sim.state.app_login()
            self.bridge.advance(10500)
        used = self.sim.state.logins - base
        # 40 cicli senza limite sarebbero ~40 login: con l'anti ping-pong sono pochi
        self.assertLess(used, 20, "troppi login: %d" % used)
        self.assertIn("Pausing logins", self.bridge.log_text())

    def test_network_outage_offline_then_back(self):
        self.boot()
        self.bridge.drop_all = True
        self.bridge.advance(35000)
        self.assertEqual(self.bridge.last_online(), False)
        self.assertEqual(self.bridge.props["Connection Status"], "Offline")
        self.bridge.drop_all = False
        self.sim.state.brightness = 55
        self.bridge.advance(300000)
        self.assertEqual(self.bridge.last_online(), True)
        self.assertEqual(self.bridge.last_level(), 55)
        self.assertEqual(self.bridge.props["Connection Status"], "Online")

    def test_simulator_restart(self):
        self.boot()
        self.sim.stop()
        self.bridge.advance(40000)
        self.assertEqual(self.bridge.last_online(), False)
        self.sim.restart()
        self.addCleanup(self.sim.stop)
        self.bridge.advance(300000)
        self.assertEqual(self.bridge.last_online(), True)

    def test_changing_the_ip_property_reconnects(self):
        self.boot()
        other = Sim(self.profile).start()
        self.addCleanup(other.stop)
        other.state.brightness = 20
        self.bridge.set_property("Port", str(other.port))
        self.bridge.advance(500)
        self.assertEqual(self.bridge.last_online(), True)
        self.assertEqual(self.bridge.last_level(), 20)
        self.assertGreaterEqual(other.state.logins, 1)

    def test_device_timer_warning(self):
        self.sim.state.timer.update(time_on=64800, time_off=84600)
        self.boot()
        self.assertEqual(self.bridge.props["Device Timer"], "18:00 -> 23:30")
        self.assertIn("device timer is active", self.bridge.log_text())

    def test_dump_state_action(self):
        self.boot()
        self.bridge.execute("LUA_ACTION", {"ACTION": "DUMP_STATE"})
        self.assertIn("online=true", self.bridge.log[-1])

    def test_destroy_stops_traffic(self):
        self.boot()
        self.bridge.destroy()
        before = len(self.bridge.http_log)
        self.bridge.advance(120000)
        self.assertEqual(len(self.bridge.http_log), before)


class TestColourAndRamp(IntegrationBase):
    # xy sRGB di riferimento: rosso (0.64, 0.33), verde (0.30, 0.60), blu (0.15, 0.06)
    RED = {"LIGHT_COLOR_TARGET_X": "0.6400", "LIGHT_COLOR_TARGET_Y": "0.3300", "LIGHT_COLOR_TARGET_MODE": "0"}
    BLUE = {"LIGHT_COLOR_TARGET_X": "0.1500", "LIGHT_COLOR_TARGET_Y": "0.0600", "LIGHT_COLOR_TARGET_MODE": "0"}

    def test_colour_command_sets_colour_mode_and_reports_xy(self):
        self.boot()
        self.bridge.proxy("SET_COLOR_TARGET", self.RED)
        st = self.sim.state
        self.assertEqual(st.mode, "color")
        self.assertEqual(st.color["red"], 255)
        self.assertLess(st.color["green"], 10)
        self.assertEqual(st.brightness, 60)          # la luminosita' non si tocca
        changed = self.bridge.notifies_of("LIGHT_COLOR_CHANGED")
        self.assertTrue(changed)
        self.assertAlmostEqual(float(changed[-1]["params"]["LIGHT_COLOR_CURRENT_X"]), 0.64, delta=0.03)

    def test_rgbw_white_channel_is_cleared(self):
        # come sul dispositivo reale: senza `white` il dispositivo conserva il bianco di prima
        self.sim.state.color.update(red=0, green=0, blue=0, white=255)
        self.boot()
        self.bridge.proxy("SET_COLOR_TARGET", self.RED)
        self.assertEqual(self.sim.state.color["white"], 0)
        self.assertEqual(self.sim.state.color["red"], 255)

    def test_colour_while_off_is_applied_on_turn_on(self):
        self.sim.state.mode = "off"
        self.boot()
        before = len(self.bridge.http_log)
        self.bridge.proxy("SET_COLOR_TARGET", self.BLUE)
        self.assertEqual(self.sim.state.mode, "off")
        self.assertEqual([p for m, p in self.bridge.http_log[before:] if m == "POST"], [])
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "50", "RATE": "750"})
        st = self.sim.state
        self.assertEqual((st.mode, st.brightness), ("color", 50))
        self.assertEqual(st.color["blue"], 255)

    def test_polling_follows_a_colour_set_with_the_app(self):
        self.boot()
        self.sim.state.mode = "color"
        self.sim.state.color.update(red=255, green=0, blue=0)
        self.bridge.advance(10500)
        found = self.bridge.notifies_of("LIGHT_COLOR_CHANGED")
        self.assertTrue(found)
        self.assertGreater(float(found[-1]["params"]["LIGHT_COLOR_CURRENT_X"]), 0.55)

    def test_long_rate_ramps_in_steps(self):
        self.boot()
        before = len([1 for m, p in self.bridge.http_log if (m, p) == ("POST", "led/out/brightness")])
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "100", "RATE": "6000"})
        self.assertEqual(self.bridge.notifies_of("LIGHT_BRIGHTNESS_CHANGING")[-1]["params"]["LIGHT_BRIGHTNESS_TARGET"], 100)
        self.bridge.advance(3500)
        self.assertTrue(60 < self.sim.state.brightness < 100)
        self.bridge.advance(3500)
        self.assertEqual(self.sim.state.brightness, 100)
        self.assertEqual(self.bridge.last_level(), 100)
        steps = len([1 for m, p in self.bridge.http_log if (m, p) == ("POST", "led/out/brightness")]) - before
        self.assertGreaterEqual(steps, 8)

    def test_ramp_emulation_off_is_instant(self):
        self.boot()
        self.bridge.set_property("Ramp Emulation", "Off")
        self.assertEqual(self.bridge.last_capability("brightness_rate_max"), "0")
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "100", "RATE": "6000"})
        self.assertEqual(self.sim.state.brightness, 100)
        self.assertEqual(self.bridge.notifies_of("LIGHT_BRIGHTNESS_CHANGING"), [])


class TestOlderProfiles(IntegrationBase):
    def run_profile(self, name):
        self.sim.stop()
        self.sim = Sim(name).start()
        self.bridge.close()
        self.bridge = Bridge({"IP Address": "127.0.0.1", "Port": str(self.sim.port), "Log Level": "5 - Debug",
                              "Log Mode": "Print"})
        self.addCleanup(self.sim.stop)
        self.addCleanup(self.bridge.close)
        self.boot()

    def test_gen1_without_brightness_is_on_off_only(self):
        self.run_profile("d-1.99.24")
        self.assertEqual(self.bridge.props["Generation"], "I")
        self.assertEqual(self.bridge.last_capability("dimmer"), "false")
        self.bridge.proxy("DYNAMIC_OFF")
        self.assertEqual(self.sim.state.mode, "off")
        self.bridge.proxy("SET_BRIGHTNESS_TARGET", {"LIGHT_BRIGHTNESS_TARGET": "50"})
        self.assertNotEqual(self.sim.state.mode, "off")
        self.assertNotIn("led/out/brightness", [p for m, p in self.bridge.http_log if m == "POST"])

    def test_brightness_without_summary_polls_the_two_endpoints(self):
        self.run_profile("f-2.4.30")
        self.sim.state.brightness = 31
        self.bridge.http_log.clear()
        self.bridge.advance(10500)
        self.assertEqual(self.bridge.http_log, [("GET", "led/mode"), ("GET", "led/out/brightness")])
        self.assertEqual(self.bridge.last_level(), 31)

    def test_gen1_colour_fallback_uploads_a_one_frame_movie(self):
        self.run_profile("d-2.3.8")                   # luminosita', ma nessun led/color
        self.assertEqual(self.bridge.last_capability("supports_color"), "false")
        red = {"LIGHT_COLOR_TARGET_X": "0.6400", "LIGHT_COLOR_TARGET_Y": "0.3300", "LIGHT_COLOR_TARGET_MODE": "0"}
        self.bridge.proxy("SET_COLOR_TARGET", red)
        self.assertIsNone(self.sim.state.legacy_movie)           # fallback spento di default
        self.bridge.set_property("Color Fallback", "On")
        self.assertEqual(self.bridge.last_capability("supports_color"), "true")
        self.bridge.proxy("SET_COLOR_TARGET", red)
        frame = self.sim.state.legacy_movie
        self.assertEqual(len(frame), 105 * 3)                    # RGB: R,G,B per LED
        self.assertEqual(frame[0], 255)
        self.assertEqual(self.sim.state.legacy_config, {"frame_delay": 1, "frames_number": 1, "leds_number": 105})
        self.assertEqual(self.sim.state.mode, "movie")

    def test_every_profile_boots_online(self):
        for name in PROFILES:
            with self.subTest(profile=name):
                self.run_profile(name)
                self.assertEqual(self.bridge.last_online(), True)


class TestGallery(IntegrationBase):
    def test_gallery_is_listed_with_the_real_names_and_effect_numbers(self):
        self.boot()
        self.assertEqual(self.bridge.lists["Effect"], ",Rotor,Snow,Peachy,Christmas Spiri,Effect 1,Effect 2,Effect 3,"
                                                      "Effect 4,Effect 5")
        self.assertEqual(self.bridge.vars["CURRENT_EFFECT_NAME"], "Rotor")
        self.assertEqual(self.bridge.fired, ["Device Online"])

    def test_select_a_movie_and_an_effect_through_the_commands(self):
        self.boot()
        self.bridge.execute("Select Effect", {"Effect": "Peachy"})
        self.assertEqual((self.sim.state.mode, self.sim.state.movie_id), ("movie", 2))
        self.assertEqual(self.bridge.vars["CURRENT_EFFECT_NAME"], "Peachy")
        self.bridge.execute("Select Effect", {"Effect": "Effect 4"})
        self.assertEqual((self.sim.state.mode, self.sim.state.effect), ("effect", 3))
        self.assertEqual(self.bridge.vars["CURRENT_EFFECT_NAME"], "Effect 4")
        self.assertEqual(self.bridge.fired.count("Effect Changed"), 2)
        self.assertNoSecrets()

    def test_next_and_previous_wrap_around(self):
        self.boot()
        self.bridge.execute("Previous Effect")
        self.assertEqual(self.bridge.vars["CURRENT_EFFECT_NAME"], "Effect 5")
        self.bridge.execute("Next Effect")
        self.assertEqual(self.bridge.vars["CURRENT_EFFECT_NAME"], "Rotor")

    def test_extras_mode_list_switches_between_movie_and_playlist(self):
        self.boot()
        self.bridge.proxy("EXTRAS_MODE", {"id": "mode", "value": "playlist"})
        self.assertEqual(self.sim.state.mode, "playlist")
        self.bridge.proxy("EXTRAS_MODE", {"id": "mode", "value": "movie"})
        self.assertEqual(self.sim.state.mode, "movie")
        self.assertNoSecrets()

    def test_on_while_already_on_does_not_change_the_movie(self):
        self.boot()
        self.bridge.set_property("Movie On Turn On", "Next Saved Movie")
        for command in ("ON", "DYNAMIC_ON"):
            self.bridge.proxy(command)
            self.assertEqual((self.sim.state.mode, self.sim.state.movie_id), ("movie", 0))
        self.sim.state.mode = "off"   # spenta dall'app: il driver non lo sa ancora, l'On deve accendere
        self.bridge.proxy("ON")
        self.assertEqual((self.sim.state.mode, self.sim.state.movie_id), ("movie", 1))

    def test_choosing_in_the_effect_property_plays_it(self):
        self.boot()
        self.bridge.set_property("Effect", "Snow")
        self.assertEqual((self.sim.state.mode, self.sim.state.movie_id), ("movie", 1))

    def test_change_made_with_the_app_is_followed(self):
        self.boot()
        self.sim.state.movie_id = 3
        self.bridge.advance(10500)
        self.assertEqual(self.bridge.vars["CURRENT_EFFECT_NAME"], "Christmas Spiri")
        self.assertEqual(self.bridge.fired.count("Effect Changed"), 1)

    def test_device_timer_is_disabled_on_request(self):
        self.sim.state.timer.update({"time_on": 64800, "time_off": 84600, "time_now": 40000})
        self.boot()
        self.assertEqual(self.bridge.props["Device Timer"], "18:00 -> 23:30")
        self.bridge.execute("Disable Device Timer")
        self.assertEqual((self.sim.state.timer["time_on"], self.sim.state.timer["time_off"]), (-1, -1))
        self.assertEqual(self.sim.state.timer["time_now"], 40000)
        self.assertEqual(self.bridge.props["Device Timer"], "Disabled")

    def test_old_firmware_without_movies_lists_only_effects(self):
        self.sim.stop()
        self.sim = Sim("f-2.4.30").start()
        self.bridge.close()
        self.bridge = Bridge({"IP Address": "127.0.0.1", "Port": str(self.sim.port), "Log Level": "5 - Debug",
                              "Log Mode": "Print"})
        self.addCleanup(self.sim.stop)
        self.addCleanup(self.bridge.close)
        self.boot()
        self.assertEqual(self.bridge.lists["Effect"], ",Effect 1,Effect 2,Effect 3,Effect 4,Effect 5")
        self.bridge.execute("Select Effect", {"Effect": "Effect 2"})
        self.assertEqual((self.sim.state.mode, self.sim.state.effect), ("effect", 1))


class TestFaults(IntegrationBase):
    def test_dropped_connections_are_survived(self):
        self.boot()
        self.sim.state.drop_next = 1        # una richiesta cade nel vuoto
        self.sim.state.brightness = 12
        self.bridge.advance(30000)
        self.assertTrue(self.bridge.last_online())
        self.assertEqual(self.bridge.last_level(), 12)


class TestIpRecovery(IntegrationBase):
    """IP: l'IP della proprieta' e' sbagliato (come dopo un cambio di indirizzo): il driver ritrova il Twinkly
    per identita' scansionando la /24, con HTTP vero verso il simulatore."""

    def test_wrong_ip_is_healed_by_scanning(self):
        self.boot()
        self.assertEqual(self.bridge.props.get("IP Address"), "127.0.0.1")
        self.bridge.set_property("IP Address", "127.0.0.9")     # nel vuoto: il simulatore e' solo su 127.0.0.1
        self.bridge.advance(90000, step=500)
        self.assertEqual(self.bridge.props.get("IP Address"), "127.0.0.1", self.bridge.log_text()[-3000:])
        self.assertEqual(self.bridge.props.get("Connection Status"), "Online")
        self.assertTrue(self.bridge.last_online())
        self.assertIn("updating IP Address", self.bridge.log_text())

    def test_find_twinkly_action_with_empty_ip(self):
        self.boot()
        self.bridge.set_property("IP Address", "")
        self.assertEqual(self.bridge.props.get("Connection Status"), "Set the IP Address")
        # l'UDP e' muto (il bridge non risponde): la sottorete viene dall'ultimo IP buono ricordato (127.0.0.x)
        self.bridge.execute("LUA_ACTION", {"ACTION": "FIND_TWINKLY"})
        self.bridge.advance(10000, step=500)
        self.assertEqual(self.bridge.props.get("IP Address"), "127.0.0.1")
        self.assertEqual(self.bridge.props.get("Connection Status"), "Online")


if __name__ == "__main__":
    unittest.main()
