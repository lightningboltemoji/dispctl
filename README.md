# dispctl

Switch individual displays on and off on macOS without unplugging them.

## Install

[Homebrew](https://brew.sh) is recommended:

```bash
brew install --cask lightningboltemoji/tap/dispctl
```

or manually from the [releases page](https://github.com/lightningboltemoji/dispctl/releases).

## Usage

```bash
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

## Setups

`dispctl` remembers your preferred state based on your "setup" -- the set of displays that are available. For example, 
external displays A and B with the lid closed are setup {A, B}. Opening the lid switches to setup {A, B, built-in}.

When the setup changes, the watchdog restores the state to how it was configured when that setup was last seen.

```bash
# dispctl remembers something like:
{A,B} = display on {B}
{A,B,C} = display on {A,B}
```

## Configuration

Setups are saved to `$XDG_CONFIG_HOME/dispctl/config.json` (default
`~/.config/dispctl/config.json`). The watchdog hot-reloads it.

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

## Watchdog

`dispctl watchdog` runs as a LaunchAgent. Every second, and on every display change:

- If no display is on, it switches displays back on.
- Otherwise, it applies the current setup's saved state, never switching off the last display on.

For example, with the built-in display kept off at your desk, unplugging the external display
switches the built-in display on within about a second. Plugging it back in switches the built-in
display off again.

## Scripts and status bars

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
