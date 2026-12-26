# Architecture

How the driver is put together and which behaviours are deliberate. The README says what it does; this says how and why.

## Overview

One driver instance controls one Twinkly through its local, unofficial REST API (`http://<ip>/xled/v1/`). The Control4 side is a
`light_v2` proxy on binding 5001. `driver.lua` only wires Director callbacks; the logic lives in `lib/` and `twinkly/`.

```
src/
  driver.lua            entry point: Director callbacks, wiring, properties, events, UDP binding
  driver.xml            properties, actions, commands, events, capabilities
  lib/                  log, timer, json, util, queue          (no Control4 specifics except timer/log)
  twinkly/
    protocol.lua        pure: request bodies and response parsing, result classification
    http.lua            one HTTP request (C4:url) with a watchdog
    auth.lua            login + verify, token lifetime, contention guard
    client.lua          serialised requests: queue + token + one retry on 401
    device.lua          state, probing, polling, reconnection, commands (on/off, brightness, colour, ramp)
    light.lua           Light V2 mapping: proxy commands <-> device, notifications to the proxy
    color.lua           xy <-> RGB(W), single-frame colour
    ramp.lua            pure: brightness ramp plan
    effects.lua         gallery state, selection, modes, saved-movie rotation
    gallery.lua         pure: movies + effects -> entries with unique labels
    extras.lua          pure: Light V2 Extras XML builder
    extras_ui.lua       Navigator "Extras" tab (Mode, Effects, Connection)
    commands.lua        ExecuteCommand: Composer actions and programming commands
    discovery.lua       pure: UDP datagram and reply parser, identity, /24 hosts
    finder.lua          UDP discovery + subnet scan with a bounded pool
    healing.lua         policy: when to look for the Twinkly again and what to do with the result
tests/                  Lua unit tests (LuaJIT + fake Control4), Python integration tests against a simulator
tools/                  build.ps1, run_tests.ps1, sim/twinkly_sim.py (a simulated Twinkly: HTTP + UDP)
```

Pure modules (`util`, `json`, `queue`, `protocol`, `color`, `ramp`, `gallery`, `extras`, `discovery`) are plain Lua 5.1 with no
`C4`; the lint in `tools/run_tests.ps1` enforces it.

## Twinkly API used

| Purpose | Endpoint |
|---|---|
| Identity (no token) | `GET gestalt` (model, LED count/profile, firmware family, `mac`, `hw_id`), `GET fw/version` |
| Authentication | `POST login`, `POST verify` (the challenge response is checked only to be present) |
| State | `GET summary` (mode, brightness, colour, timer in one call), else `GET led/mode` + `GET led/out/brightness` |
| On/off, modes | `POST led/mode` (`off`, `color`, `movie`, `playlist`, `effect`, `demo`) |
| Brightness | `GET/POST led/out/brightness`. Writing it while the light is off turns it on (observed on fw 2.11.0) |
| Colour | `POST led/color` then `led/mode color`. RGBW devices keep the previous white channel unless `white = 0` is sent |
| Movies / effects | `GET movies`, `POST movies/current`, `GET led/effects`, `POST led/effects/current` |
| Device timer | `GET/POST timer` |

Capabilities are **probed** (a 404 lowers a capability), never deduced from the firmware family.

## Authentication and contention

The token is held by one client at a time: logging in from the Twinkly app invalidates the driver's token and vice versa.
`auth.lua` renews the token reactively (401) and proactively, and detects a "ping-pong" with the app: the status becomes
*Contention* and the driver pauses its logins instead of fighting. The token is never written to a log.

## Requests, polling, reconnection

- **One request in flight**, in a queue with three priorities (user command > post-command confirmation > polling) and key
  coalescing (the newest value for a key replaces a queued one). Commands expire after 10 s.
- **Polling** every 3–300 s through `summary`; the gallery is re-read every few polls. Polling pauses during an emulated ramp.
- **Offline**: 3 consecutive network failures; reconnection with exponential backoff (5 s … 5 min, ±20 % jitter).
- **Dormant**: after 2 hours of failures with no answer at all from the network (not authentication errors: the device is
  there), the device stops reconnecting and arms no timer, so a tree put away for weeks produces no traffic. It does **not** wake on light
  commands: a voice "turn on all the lights", a scene or a routine would otherwise restart the reconnection every time. It wakes
  only on explicit requests: *Find Twinkly* (the action or the **Extras** button; it wakes when the search finds the Twinkly),
  `Refresh Status`, `Reconnect`/`reset` (an `IP Address` change). It then retries from scratch (and goes dormant again after
  another 2 hours). The clock is injected (`opts.now`); without one the
  device never goes dormant.

## Light V2 mapping

- Brightness uses the Brightness Target API (`SET_BRIGHTNESS_TARGET`, `LIGHT_BRIGHTNESS_CHANGED`); `supports_target` is true.
  Programming's `On`/`Off` arrive as `ON`/`OFF` (capability `on_off`).
- **Colour** (`SET_COLOR_TARGET`, xy → RGB with the Control4 conversions). No colour temperature. A colour received while
  the light is off is kept and applied on the next turn on; it never turns the light on.
- **Turn On Behavior**: a Navigator tap sends brightness, the default On colour, again colour, brightness. With *Restore Last
  State* the colour of that sequence (a 2 s window) is ignored so the Twinkly resumes its movie/effect.
- **On while already on** ("turn on all the lights"): the driver reads the real state before acting, because the known one can
  be up to one poll old. If the light is on, nothing is written (only a light at brightness 0 gets a visible level back); if it
  was switched off elsewhere, the normal turn on runs. The opposite case is not checked: a light switched on elsewhere since
  the last poll is still off for the driver, so On runs the turn-on sequence.
- **Colour page Cancel**: the app re-sends the colour it had when the page opened. A target equal (xy within 0.002) to the
  colour already shown, while the Twinkly is not in Colour mode, is ignored.
- **Turn-off sequence**: a scene with brightness 0 and colour enabled sends `SET_BRIGHTNESS_TARGET 0` immediately followed by
  `SET_COLOR_TARGET`. For 2 s after a turn off (plus the ramp time) colours are ignored, so the light stays off and the colour
  does not replace the movie at the next turn on.
- **Ramp**: the Twinkly has no ramp. With *Ramp Emulation* on, `RATE` ≥ 1 s becomes steps of at least 500 ms (at most 40).
  Ramping to 0 goes down to 1 %, switches off, and remembers the level to restore at the next turn on (writing brightness
  while off would switch the light on).
- **Scenes**: `reduced_als_support`. The proxy sends `PUSH_SCENE` (logged and ignored) and, on activation,
  `SET_BRIGHTNESS_TARGET` / `SET_COLOR_TARGET`; `RAMP_SCENE_UP/DOWN` + `STOP_SCENE_RAMP` ramp up to 100 % or down to 1 % over
  about 5 s for the whole range.

## Effects, movies, Extras

`gallery.lua` builds one list: the **saved movies** (with their names) and the **built-in effects** ("Effect N": the API gives
only a count and unique ids). The `Effect` property is a `DYNAMIC_LIST` updated from it; the current entry follows changes made
elsewhere (the app, programming). *Next/Previous/Random Movie* and *Movie On Turn On* use only the movie entries.

The Navigator **Extras** tab has a *Connection* section (button **Find Twinkly**, command `EXTRAS_FIND`) that is always
published, so with the tree offline since before the driver started (empty gallery) the tab shows only that button; *Mode* and
*Effects* appear once the gallery has been read. It is the way to resume a dormant driver from the app. It uses the Light V2 Extras model: `has_extras` capability (static and dynamic), XML in the `XML`
parameter of `EXTRAS_SETUP_CHANGED` / `EXTRAS_STATE_CHANGED`, objects `list` and `button`. The UI reverts a value after 10 s without
a state reply, so every command is answered at once with the requested value and again after 3 s with the real one.
In the OS 3 app the tab opens with a long press on the light bulb icon. Writes whose key is not documented are tried in turn
(`movies/current`, `led/movies/current`; `effect_id`, `preset_id`).

## Finding the Twinkly again

The identity (MAC from `gestalt`, else `hw_id`) is stored in persistence. After 3 connection attempts without any answer
(`on_lost`), if *Auto Find IP* is on and an identity is known, `healing.lua` starts a search: first a **UDP discovery** (a
dynamic network binding 6001 to `255.255.255.255:5555`, `MIRROR_UDP_PORT` so the unicast reply comes back on the same
socket; the reply carries the IP in its first four bytes, reversed), then a **scan of the /24** with `GET gestalt` (8 at a
time). Every candidate is verified against the stored identity. On success `IP Address` is updated. Searches run at once and then
after 5, 15, 30 and 60 minutes; after the fifth fruitless one the automatic search is paused (a tree put away for the season must not make the
driver scan the network for months). It restarts when the Twinkly is back online, with *Find Twinkly*, or when `IP Address` changes (waking the device from dormancy also restarts it). Nothing is written to any device. The subnet comes from the configured address, else the last
working address, else the controller's address (`C4:GetControllerNetworkAddress`).

## Tests

- `tests/test_*.lua`: LuaJIT with a fake Control4 environment (virtual time, `C4:url` requests answered by a Lua Twinkly stub).
- `tests/integration`: the real `driver.lua` in LuaJIT, bridged to Python; HTTP requests go to `tools/sim/twinkly_sim.py`.
- `tools/run_tests.ps1` runs syntax checks, the pure-module lint, both suites; CI runs it on every push.

## What is not verified

Real-hardware validation was done on one RGBW 500-LED Twinkly (fw 2.11.0, family `AB`) and one Control4 OS 3.4.3 controller.
Not verified on hardware: the colour fallback for firmware < 2.7.1 (single-frame movie), Generation I devices, the
subnet-scan path of IP recovery (the UDP path answered every time), writing the device timer.
