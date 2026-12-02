# dispctl

Switch individual displays on and off on macOS without unplugging them. A watchdog switches
displays back on if none are left on.

Requires Apple silicon and macOS 13+. Uses private SkyLight APIs, so a macOS update could break it.

## Install

[Homebrew](https://brew.sh) is recommended:

```bash
brew install --cask lightningboltemoji/tap/dispctl
```

or manually from the [releases page](https://github.com/lightningboltemoji/dispctl/releases).

## Usage

```
dispctl                  # list displays in the current setup
dispctl off studio       # switch a display off in the current setup
dispctl on studio        # switch it back on in the current setup
dispctl toggle external
dispctl off internal     # built-in display off (requires the watchdog; --force skips the check)
dispctl setups           # list setups with displays kept off
dispctl forget           # reset the current setup to all on
dispctl reset            # reset every setup to all on, re-enable lid sleep
dispctl check            # show what the watchdog sees and would change
dispctl install          # install and start the watchdog
dispctl uninstall        # remove the watchdog, switch the built-in display back on
dispctl list --json      # the current setup as JSON
dispctl watch            # that JSON as a line, then another whenever it changes
```

`<display>` is `internal`, `external`, an ID from `dispctl`, or part of the display's name.

### Setups

A setup is the set of plugged-in external displays, plus the built-in display while the lid is
open. `on` and `off` save state for the current setup, and the watchdog restores it each time you
return to that setup. A setup with no saved state has every display on.

For example, external displays A and B with the lid closed are setup {A, B}. Opening the lid
switches to setup {A, B, built-in}.

### Scripts and status bars

`dispctl list --json` prints the current setup. `dispctl watch` prints the same thing as one line
of JSON, then another line each time a display changes, a setup is saved, or the watchdog starts
or stops. Each line is complete, and every key is always present, with `null` when it has no
value. It exits when its reader closes the pipe. It never switches anything itself.

```json
{
  "config-error" : null,
  "displays" : [
    { "builtin" : true, "id" : 1, "kept-off" : false, "key" : "3f9c0e1a52b7", "locked" : false,
      "main" : false, "name" : "Built-in Display", "on" : true, "state" : "on" },
    { "builtin" : false, "id" : 2, "kept-off" : false, "key" : "a41d6c08e9f2", "locked" : false,
      "main" : true, "name" : "Studio Display XDR", "on" : true, "state" : "on" }
  ],
  "lid-closed" : false,
  "setup" : "Built-in Display + Studio Display XDR",
  "switchable" : true,
  "watchdog" : true
}
```

- `displays` lists the current setup, built-in first, then by name.
- `id` is what `on`, `off` and `toggle` take. It identifies the display only for now: it can change
  when the display is replugged or the Mac restarts. `key` is stable, as in the config file.
- `on` is whether the display is switched on right now, and `state` says the same as `"on"` or
  `"off"`. `kept-off` is whether this setup keeps it off. Both are true for the moment before the
  watchdog switches it off, or for as long as it's the only display on.
- `locked` is true when `dispctl toggle` would refuse it: switching it off would leave no display
  on, or it's the built-in display and the watchdog isn't running.
- `switchable` is true when the setup has more than one display.
- `config-error` says why the config file can't be read, while it can't.

For example, as a [bario](https://github.com/lightningboltemoji/bario) source that writes each
line into bario's state store:

```kdl
source "dispctl" module="exec" interval="watch" max-backoff="5s" {
  command "dispctl" "watch"
}
```

## Configuration

Setups are saved to `$XDG_CONFIG_HOME/dispctl/config.json` (default
`~/.config/dispctl/config.json`). The watchdog re-reads it every second, so edits apply
immediately.

```json
{
  "setups" : [
    {
      "displays" : [
        { "key" : "3f9c0e1a52b7", "name" : "Built-in Display", "on" : true },
        { "key" : "a41d6c08e9f2", "name" : "Studio Display XDR", "on" : false }
      ]
    }
  ]
}
```

- `key` is the first 12 hex digits of SHA-256(`vendor:model:serial`). A display has the same key on
  every Mac, so one config works across machines. Serial numbers can be recovered from keys by
  brute force.
- `name` is a label. Displays are matched by `key`.
- Setups and displays are written in a fixed order, and writes follow symlinks, for use in a
  dotfiles repo.
- If the file doesn't parse, the CLI won't write to it and the watchdog treats every setup as all
  on.

## Watchdog

`dispctl watchdog` runs as a LaunchAgent. Every second, and on every display change:

- If no display is on, it switches displays back on.
- Otherwise, it applies the current setup's saved state, never switching off the last display on.

For example, with the built-in display kept off at your desk, unplugging the external display
switches the built-in display on within about a second. Plugging it back in switches the built-in
display off again.

### Lid sleep

macOS sleeps and locks when the lid closes unless an external display is on. When an external
display is plugged in but off and the Mac is on AC power, the watchdog disables lid sleep. Closing
the lid then switches the external display on.

Lid sleep is turned back on:

- once the lid is open and an external display is on, or no external display is plugged in
- when the watchdog stops or crashes
- by `dispctl reset` and `dispctl uninstall`
- on reboot

Idle sleep is not affected.

## Files

| Path                                                        | Contents                            |
| ----------------------------------------------------------- | ----------------------------------- |
| `~/.config/dispctl/config.json`                             | Setups                              |
| `~/Library/Application Support/dispctl/known-displays.json` | Display IDs (per-machine)           |
| `~/Library/LaunchAgents/zip.tanner.dispctl.plist`           | Watchdog LaunchAgent                |
| `~/Library/Logs/dispctl.log`                                | Watchdog log                        |

## Limitations

- Switched-off displays come back on at logout. The login window always has every display on.
- After sleep, macOS may briefly switch kept-off displays back on before the watchdog corrects it.
