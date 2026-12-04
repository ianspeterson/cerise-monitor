# Cerise Monitor

A grandMA3 Lua plugin. It finds FTSLED **Cerise** CRMX transmitters on the show
network and lets you set each output's universe, merge mode, radio, TX power
and CRMX linking key from the console.

An unofficial tool, not affiliated with FTSLED, LumenRadio or MA Lighting.

## Status

Written for grandMA3 **2.5** and tested with a **Cerise 4U USB Pro Wired** on
firmware **1.8.11**.

- Every edit has been checked through the offline harness in `tests/` against
  a fake Cerise built from a real unit's data.
- A real Cerise has been read through the same harness: all outputs, radio
  settings and linking keys showed correctly. No writes have been sent to a
  real unit yet.
- The plugin has not been loaded on a console yet.

## Install

1. Copy the `cerise_monitor` folder into `gma3_library/datapools/plugins`, so
   you end up with `plugins/cerise_monitor/CeriseMonitor.xml` and
   `CeriseMonitor.lua`.
2. In the plugin pool, import `CeriseMonitor.xml`. The "Cerise Monitor"
   appearance (a pair of cherries) comes in with it.

## Use

Run the plugin. The device list on the left is kept between runs. If the list
is empty, Discover starts on its own.

- **Discover** finds Cerise units on the network. Tap it again to stop.
- **+** adds a unit by IP address. **−** removes the selected unit from the
  list; the unit itself is not changed.
- The table has one row per output:

| Column | Tap to |
|---|---|
| Universe | Type an sACN universe (1-63999). Art-Net is set to universe − 1, as the Cerise web page does. |
| Art-Net | Read only. |
| Merge | Pick HTP, LTP or Prio. |
| Radio | Turn the CRMX radio on or off now. Turning it off asks first. |
| On Boot | Turn "Enable radio on boot-up" on or off. Does not change the radio now. |
| Power | Pick the TX power: 100, 40, 13 or 3 mW. |
| Link Key | Edit the CRMX linking key. The box opens with the current key. |
| Link | Start linking receivers. |
| Unlink | Unlink all receivers. Asks first. |

Radio, On Boot, Power, Link Key, Link and Unlink apply to CRMX outputs only.

- **Fill Universes...** numbers every output in a row from a start universe.
- **Rename** and **Change IP...** change only the plugin's list, not the unit.
- **Refresh** reads everything from the unit again.

### Outputs receiving data

An output counts as live when the Cerise has received data for it in the last
3 seconds. Changing a live output asks first. Fill skips live outputs and says
which ones it skipped.

### Linking keys

The plugin follows the Cerise web page's rules: exactly 8 digits, no `0000`,
and not a key another output already uses. Easy-to-guess keys such as
`55555555` or `12345678` are allowed, but the plugin asks first.

### The unit has the final say

After you change something, the cell turns orange. It shows the new value only
once the Cerise reports it back. If the unit does not confirm within about
eight seconds, you get a warning.

## How it works

Discover sweeps port 80 across the /24 range of each console interface and of
each unit already in the list. A host counts as a Cerise when
`/overview/get.json` returns a `productName` containing "Cerise".

The plugin uses the Cerise's own web API, the same calls its web page makes:

| Request | Does |
|---|---|
| `GET /overview/get.json` | Reads everything: name, outputs, radios, keys, signal |
| `GET /config/set.json?...Slot<i>=...` | Sets universe and merge mode of output i |
| `GET /timotwo/txpower/set.json?slot=i&power=P&radioEnabled=0\|1&radioEnabledPersistent=0\|1` | Radio, radio on boot-up and TX power |
| `GET /timotwo/writeLinkingKey.json?slot=i&key=NNNNNNNN` | Sets the linking key |
| `GET /timotwo/link.json?slot=i` | Starts linking |
| `GET /timotwo/unlink.json?slot=i` | Unlinks all receivers |

Outputs are numbered from 0 (A = 0). Every network call is non-blocking, so the
console never waits on a unit that has gone away.

## Known limits

- Universe colours, the unit's own IP and other device settings are left as
  they are; use the Cerise web page for those.
- The device list is saved in MA's resource folder as `cerise_devices.lua`.

## Tests

`tests/run_offline.py` runs the plugin outside MA3, with a mocked console UI
and real network sockets. It needs Python 3 and `lupa` (`pip install lupa`),
which bundles Lua 5.4.

```bash
python tests/run_offline.py cerise_monitor/CeriseMonitor.lua edit
```

`edit` starts `tests/fake_cerise.py`, a stand-in Cerise on 127.0.0.1:8089, and
goes through every edit: a declined change to a live output, universe, merge,
radio, on boot-up, TX power, Fill, Link, Unlink and linking keys. It prints PASS
or FAIL.

```bash
python tests/run_offline.py cerise_monitor/CeriseMonitor.lua scan
python tests/run_offline.py cerise_monitor/CeriseMonitor.lua view <ip>
```

`scan` runs Discover on your real network; `view` shows one real unit. Both are
read-only: the harness refuses every request to a real device except
`GET /overview/get.json`.
