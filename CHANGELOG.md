# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Releases are tagged
`v<build>`, where `<build>` is the build number `YYMMDDNNN`: it is the `<version>` of the driver, so a
release, its `.c4z` file and the *Driver Version* shown in Composer carry the same number.

## [261226001] - 2026-12-26

### Fixed
- An On command sent while the light is already on (for example "Alexa, turn on all the lights") no longer changes what is
  playing: movie, playlist, effect and colour stay as they are. Before, *Movie On Turn On* started another movie
  ([#2](https://github.com/DidyMond/Control4-Twinkly/issues/2)).

## [261211002] - 2026-12-11

First release. Local (LAN-only, no cloud) control of Twinkly lights as a Control4 `light_v2` light. Tested on an RGBW
500-LED Twinkly (firmware 2.11.0) with Control4 OS 3.4.3.

### Light
- On/off and brightness from Navigators, Programming, Scenes and **Advanced Lighting** (reduced scene support: brightness and
  colour, plus ramp up/down). Turning on resumes what the Twinkly was doing (movie, playlist, effect or colour).
- **Full colour** (firmware ≥ 2.7.1). A colour chosen while the light is off is applied at the next turn on and never turns it
  on. Cancelling the colour page does not change what is playing; a scene that turns the light off ignores its own colour.
- **Emulated brightness ramp** (the Twinkly has none): transitions of 1 s or more run in steps; *RAMP_BRIGHTNESS* command.
- *Turn On Behavior*: resume the last state or apply the Control4 On colour.

### Movies, effects, Extras
- *Effect* property: the movies saved on the Twinkly (with their names) and the built-in effects (*Effect N*).
- Commands *Select Effect*, *Select Effect By ID*, *Set Mode*, *Next/Previous Effect* and, for saved movies only, *Next Movie*,
  *Previous Movie*, *Random Movie*. Property *Movie On Turn On* plays the next (or a random) saved movie at every turn on.
- Navigator **Extras** tab (long-press the light bulb icon): *Mode* (Movie / Playlist / Color), *Effects* (list, Previous,
  Next, Refresh) and *Connection* (**Find Twinkly** button, available even when the Twinkly is offline).
- Events *Effect Changed*, *Device Online*, *Device Offline*; variables `ONLINE`, `LED_MODE`, `NUMBER_OF_LEDS`, `FIRMWARE`,
  `CURRENT_EFFECT_NAME`, `CURRENT_EFFECT_ID`.

### Connection
- Finds the Twinkly again when its address changes (**Auto Find IP**, action **Find Twinkly**): identity by MAC, UDP discovery
  then a read-only scan of the /24 network, at growing intervals and paused after five fruitless searches. No DHCP reservation
  needed.
- **Quiet when the tree is put away**: after 2 hours without any answer the driver stops reconnecting too, so a Twinkly stored
  for weeks causes no network traffic, and light commands (scenes, voice, routines) do not restart it. It resumes only with
  **Find Twinkly** (action or Extras button), *Reconnect*, *Refresh Status*, or when *IP Address* changes.
- Managed authentication (token renewal, protection against the "ping-pong" with the Twinkly app: *Contention* status), polling
  that mirrors changes made with the Twinkly app, automatic reconnection with backoff. The token is never logged.
- Capabilities are probed, not inferred from the firmware.
- Warning (and *Disable Device Timer* command) for the Twinkly's own on/off timer.

### Known limits
- Unofficial local API: new firmware may need updates. Built-in effects have no names in the API.
- No colour temperature and no saturation slider. Scenes: no multi-element scenes or flash.
- Colour fallback for firmware < 2.7.1 and Generation I devices: implemented, not verified on hardware.
- Network discovery covers /24 networks only.
